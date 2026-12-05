<#
.SYNOPSIS
    Creates two MECM device collections that segment the fleet by Intel Hyper-Threading state.

.DESCRIPTION
    Creates query-based collections:

      "Devices: Hyperthreading Enabled"  - any processor where NumberOfLogicalProcessors > NumberOfCores
      "Devices: Hyperthreading Disabled" - all processors where NumberOfLogicalProcessors = NumberOfCores
                                           AND the system is NOT in the HT-Enabled set (subquery filter)

    Primary use: targeting the bundled Intel Speculative Execution Mitigations CIs, which
    require different FeatureSettingsOverride DWORDs depending on HT state.

    Secondary use: audit visibility. HT-disabled workstations are unusual and worth investigating
    (deliberate hardening? misconfigured BIOS? hardware fault?). HT-enabled servers in regulated
    contexts may be a finding (MDS/L1TF exposure).

    Membership refresh: incremental enabled (so newly inventoried hosts populate fast),
    plus a daily full evaluation.

.PARAMETER SiteCode
    MECM site code.

.PARAMETER SiteServer
    MECM site server FQDN.

.PARAMETER LimitingCollectionName
    Parent / limiting collection for both new collections. Default: "All Systems".
    Use a tighter limit (e.g. "All Workstations" or "All Windows Devices") if you
    don't want unmanaged or non-Windows endpoints scanned.

.PARAMETER HtEnabledCollectionName
    Name for the HT-enabled collection. Default: "Devices: Hyperthreading Enabled".

.PARAMETER HtDisabledCollectionName
    Name for the HT-disabled collection. Default: "Devices: Hyperthreading Disabled".

.EXAMPLE
    .\New-HTBasedCollections.ps1 -SiteCode MCM -SiteServer CM01.contoso.local

.EXAMPLE
    .\New-HTBasedCollections.ps1 -SiteCode MCM -SiteServer CM01.contoso.local -LimitingCollectionName "All Windows Devices"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('\A[A-Za-z0-9]{3}\z')][string]$SiteCode,

    [Parameter(Mandatory)]
    [string]$SiteServer,

    [string]$LimitingCollectionName = 'All Systems',

    [string]$HtEnabledCollectionName  = 'Devices: Hyperthreading Enabled',

    [string]$HtDisabledCollectionName = 'Devices: Hyperthreading Disabled'
)

$ErrorActionPreference = 'Stop'

# ============================================================================
# WQL queries
# ============================================================================

$HtEnabledQuery = @'
SELECT DISTINCT SMS_R_SYSTEM.ResourceID, SMS_R_SYSTEM.ResourceType, SMS_R_SYSTEM.Name, SMS_R_SYSTEM.SMSUniqueIdentifier, SMS_R_SYSTEM.ResourceDomainORWorkgroup, SMS_R_SYSTEM.Client
FROM SMS_R_System
INNER JOIN SMS_G_System_PROCESSOR ON SMS_G_System_PROCESSOR.ResourceID = SMS_R_System.ResourceId
WHERE SMS_G_System_PROCESSOR.NumberOfLogicalProcessors > SMS_G_System_PROCESSOR.NumberOfCores
'@

$HtDisabledQuery = @'
SELECT DISTINCT SMS_R_SYSTEM.ResourceID, SMS_R_SYSTEM.ResourceType, SMS_R_SYSTEM.Name, SMS_R_SYSTEM.SMSUniqueIdentifier, SMS_R_SYSTEM.ResourceDomainORWorkgroup, SMS_R_SYSTEM.Client
FROM SMS_R_System
INNER JOIN SMS_G_System_PROCESSOR ON SMS_G_System_PROCESSOR.ResourceID = SMS_R_System.ResourceId
WHERE SMS_G_System_PROCESSOR.NumberOfLogicalProcessors = SMS_G_System_PROCESSOR.NumberOfCores
AND SMS_R_System.ResourceId NOT IN (
    SELECT SMS_R_SYSTEM.ResourceID FROM SMS_R_System
    INNER JOIN SMS_G_System_PROCESSOR ON SMS_G_System_PROCESSOR.ResourceID = SMS_R_System.ResourceId
    WHERE SMS_G_System_PROCESSOR.NumberOfLogicalProcessors > SMS_G_System_PROCESSOR.NumberOfCores
)
'@

# ============================================================================
# Connect to MECM
# ============================================================================

$modulePath = Join-Path (Split-Path $ENV:SMS_ADMIN_UI_PATH -Parent) "ConfigurationManager.psd1"
if (-not (Get-Module ConfigurationManager -ErrorAction SilentlyContinue)) {
    if (Test-Path $modulePath) {
        # The module makes a site drive for each saved connection of the console while it loads. Two saved
        # connections of one site give "A drive with the name '<code>' already exists". That error must not
        # stop the work. The cmdlets decide.
        Import-Module $modulePath -ErrorAction SilentlyContinue -ErrorVariable importErrors
        if (-not (Get-Command -Name Get-CMSite -ErrorAction SilentlyContinue)) {
            throw ('The ConfigurationManager module did not load from {0}. {1}' -f $modulePath, (@($importErrors) -join '; '))
        }
    }
    else {
        throw "ConfigurationManager module not found. Run this from a machine with the MECM admin console installed."
    }
}

$OriginalLocation = Get-Location

function Resolve-CMSiteHostName {
    # The full DNS name of a computer name, or nothing when the lookup fails.
    param([Parameter(Mandatory)][string]$Name)
    try { ([string][System.Net.Dns]::GetHostEntry($Name).HostName).TrimEnd('.') }
    catch { Write-Verbose "DNS gives no answer for $Name. $($_.Exception.Message)" }
}

function Enter-CMSiteDrive {
    # The console can save one site code for two servers, so the drive that exists can name the other one. The caller
    # changes nothing unless this function returns: the drive names the server that was asked for, its connection is to
    # the site that was asked for, and the site answers. The caller runs Exit-CMSiteDrive at its end, which removes a
    # drive that was made here and puts back a drive that was replaced here.
    param(
        [Parameter(Mandatory)][ValidatePattern('\A[A-Za-z0-9]{3}\z')][string]$SiteCode,
        [Parameter(Mandatory)][string]$Server
    )
    $wanted = $Server.Trim().TrimEnd('\', '.')
    $previous = Get-Location
    $script:ReplacedSiteDrive = $null
    $script:CreatedSiteDrive = $null
    try {
        $drive = Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction SilentlyContinue
        $expected = $wanted
        if ($drive) {
            $named = ([string]$drive.Root).Trim().TrimEnd('\', '.')
            # The drive also stays when it names the server in the other form: DNS completes the short name to the full
            # name, and the connection of the drive is to that computer. DNS alone does not show where an open drive goes.
            if ($named -ne $wanted -and $named.Contains('.') -ne $wanted.Contains('.')) {
                if ($named.Contains('.')) { $full = $named; $short = $wanted } else { $full = $wanted; $short = $named }
                if (($full -split '\.')[0] -eq $short -and (Resolve-CMSiteHostName -Name $short) -eq $full) {
                    $connectedTo = ''
                    try { $connectedTo = ([string]$drive.Connection.NamedValueDictionary['ProviderMachineName']).TrimEnd('.') }
                    catch { Write-Verbose "The drive ${SiteCode}: does not show its server. $($_.Exception.Message)" }
                    if ($connectedTo -eq $full) { $expected = $named }
                }
            }
        }
        if ($drive -and ([string]$drive.Root).Trim().TrimEnd('\', '.') -ne $expected) {
            $old = [string]$drive.Root
            if ($previous.Drive.Name -eq $SiteCode) { Set-Location -LiteralPath $env:SystemRoot }
            Remove-PSDrive -LiteralName $SiteCode -PSProvider CMSite -Force -WhatIf:$false -Confirm:$false -ErrorAction Stop
            $script:ReplacedSiteDrive = [pscustomobject]@{ Name = $SiteCode; Root = $old; Description = [string]$drive.Description; Credential = $drive.Credential; Server = $wanted }
            Write-Warning "The drive ${SiteCode}: names $old. It names $wanted until this script ends."
            $drive = $null
        }
        if (-not $drive) {
            New-PSDrive -Name $SiteCode -PSProvider CMSite -Root $wanted -Scope Global -WhatIf:$false -Confirm:$false -ErrorAction Stop | Out-Null
            $script:CreatedSiteDrive = $SiteCode
        }
        Set-Location -LiteralPath "${SiteCode}:\" -ErrorAction Stop
        $root = ([string](Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction Stop).Root).Trim().TrimEnd('\', '.')
        if ($root -ne $expected) { throw "The drive ${SiteCode}: names the server '$root'." }
        # The name of a drive does not choose the site: the connection is to the site of the SMS Provider. A server of
        # a central administration site also returns the record of a child site, so the record alone proves nothing.
        $site = @(Invoke-CMWmiQuery -Query 'SELECT * FROM SMS_Identification' -WhatIf:$false -Confirm:$false -ErrorAction Stop)
        $connected = if ($site.Count -gt 0) { [string]$site[0].ThisSiteCode } else { '' }
        if ($connected -ne $SiteCode) { throw "The site code asked for is $SiteCode, but the connection to $wanted is to site '$connected'." }
        if (-not (Get-CMSite -SiteCode $SiteCode -ErrorAction Stop)) { throw "The server returns no site $SiteCode." }
    }
    catch {
        $reason = $_.Exception.Message
        $replaced = $script:ReplacedSiteDrive
        Exit-CMSiteDrive -Location $previous
        $unchanged = 'Nothing was changed.'
        if ($replaced -and $script:ReplacedSiteDrive) { $unchanged = "Nothing was changed in the site. The drive ${SiteCode}: for $($replaced.Root) is not restored in this PowerShell session." }
        throw "Cannot use site $SiteCode on $wanted. $unchanged $reason"
    }
    Write-Host "Site $SiteCode on $wanted."
}

function Exit-CMSiteDrive {
    # Removes the drive that Enter-CMSiteDrive made and puts back the drive that it replaced, so the PowerShell session
    # of the caller keeps the drives that it had. Then goes back to Location, but not onto a replaced drive that is not
    # restored: the same path is then on the other server.
    param($Location)
    $replaced = $script:ReplacedSiteDrive
    $code = if ($replaced) { $replaced.Name } else { $script:CreatedSiteDrive }
    if ($code) {
        try {
            if ((Get-Location).Drive.Name -eq $code) { Set-Location -LiteralPath $env:SystemRoot }
            if (Get-PSDrive -Name $code -PSProvider CMSite -ErrorAction SilentlyContinue) {
                Remove-PSDrive -LiteralName $code -PSProvider CMSite -Force -WhatIf:$false -Confirm:$false -ErrorAction Stop
            }
            $script:CreatedSiteDrive = $null
            if ($replaced) {
                $parameters = @{ Name = $code; PSProvider = 'CMSite'; Root = $replaced.Root; Description = $replaced.Description; Scope = 'Global' }
                if ($replaced.Credential -and $replaced.Credential.UserName) { $parameters.Credential = $replaced.Credential }
                New-PSDrive @parameters -WhatIf:$false -Confirm:$false -ErrorAction Stop | Out-Null
                # The record goes only now: until the drive is back, it is the only note of what the session had.
                $script:ReplacedSiteDrive = $null
                Write-Host "The drive ${code}: names $($replaced.Root) again."
            }
        }
        catch {
            if ($replaced) {
                $command = "New-PSDrive -Name $code -PSProvider CMSite -Root '$($replaced.Root)' -Scope Global"
                if ($replaced.Credential -and $replaced.Credential.UserName) { $command += ' -Credential (Get-Credential)' }
                Write-Warning "The drive ${code}: named $($replaced.Root) before this script used $($replaced.Server). It was not restored. $($_.Exception.Message) To get it back, run this command, not the script: $command (first run Remove-PSDrive -Name $code if the drive is there)."
            }
            else { Write-Warning "This script made the drive ${code}: and did not remove it. $($_.Exception.Message) To remove it, run: Remove-PSDrive -Name $code -PSProvider CMSite" }
        }
    }
    if ($Location -and -not ($script:ReplacedSiteDrive -and $Location.Drive.Name -eq $code) -and (Test-Path -LiteralPath $Location.Path)) {
        Set-Location -LiteralPath $Location.Path
    }
}

Enter-CMSiteDrive -SiteCode $SiteCode -Server $SiteServer

try {
    # ========================================================================
    # Refresh schedule: daily full evaluation
    # ========================================================================

    $dailySchedule = New-CMSchedule -RecurInterval Days -RecurCount 1

    # ========================================================================
    # HT Enabled collection
    # ========================================================================

    Write-Host "Creating collection: $HtEnabledCollectionName"

    New-CMDeviceCollection `
        -Name $HtEnabledCollectionName `
        -LimitingCollectionName $LimitingCollectionName `
        -RefreshType Both `
        -RefreshSchedule $dailySchedule `
        -Comment "Devices where any processor reports NumberOfLogicalProcessors > NumberOfCores (Hyper-Threading enabled). Auto-populated via WQL against SMS_G_System_PROCESSOR." | Out-Null

    Add-CMDeviceCollectionQueryMembershipRule `
        -CollectionName $HtEnabledCollectionName `
        -QueryExpression $HtEnabledQuery `
        -RuleName 'HT-Enabled (LogicalProcessors > Cores)'

    Write-Host "  Created and query rule attached." -ForegroundColor Green

    # ========================================================================
    # HT Disabled collection
    # ========================================================================

    Write-Host "Creating collection: $HtDisabledCollectionName"

    New-CMDeviceCollection `
        -Name $HtDisabledCollectionName `
        -LimitingCollectionName $LimitingCollectionName `
        -RefreshType Both `
        -RefreshSchedule $dailySchedule `
        -Comment "Devices where all processors report NumberOfLogicalProcessors = NumberOfCores AND the device is not in HT-Enabled. Hyper-Threading disabled or unsupported. Auto-populated via WQL against SMS_G_System_PROCESSOR." | Out-Null

    Add-CMDeviceCollectionQueryMembershipRule `
        -CollectionName $HtDisabledCollectionName `
        -QueryExpression $HtDisabledQuery `
        -RuleName 'HT-Disabled (LogicalProcessors = Cores AND not in HT-Enabled)'

    Write-Host "  Created and query rule attached." -ForegroundColor Green

    # ========================================================================
    # Trigger initial population
    # ========================================================================

    Write-Host ""
    Write-Host "Triggering initial collection evaluation..."

    Invoke-CMCollectionUpdate -Name $HtEnabledCollectionName
    Invoke-CMCollectionUpdate -Name $HtDisabledCollectionName

    Write-Host "  Evaluation queued. Membership populates within a few minutes." -ForegroundColor Green

    Write-Host ""
    Write-Host "=== Summary ===" -ForegroundColor Cyan
    Write-Host "Limiting collection: $LimitingCollectionName"
    Write-Host "HT Enabled:          $HtEnabledCollectionName"
    Write-Host "HT Disabled:         $HtDisabledCollectionName"
    Write-Host "Refresh:             Incremental + Daily full"
    Write-Host ""
    Write-Host "Next:" -ForegroundColor Yellow
    Write-Host "  1. Wait a few minutes, then verify membership counts in the console."
    Write-Host "  2. Deploy the bundled Intel Speculative Execution Mitigations CBs to these collections."
}
finally {
    Exit-CMSiteDrive -Location $OriginalLocation
}
