<#
.SYNOPSIS
    Creates MECM CIs + Baselines that enforce the Delivery Optimization download
    mode, with a different expected value for clients vs. servers.

.DESCRIPTION
    Single native registry-value compliance setting per OS class:

        HKLM\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization
            DODownloadMode = 0   (DWORD)  -- Windows 10 / 11 clients
            DODownloadMode = 99  (DWORD)  -- Windows Server

    No embedded scripts. MECM handles discovery, comparison, and remediation natively.

    Why two artifacts:
        A single registry value rule can only assert one expected value. Clients and
        servers need different values, so this builds two CIs (one per value) wrapped
        in two baselines, each deployed to its own collection. Deploying a single
        combined baseline would mark every server non-compliant against the client
        rule (and vice versa). This mirrors the Intel SpecExec control, which also
        splits by OS class across separate collections.

    Download mode meanings (per the DeliveryOptimization Policy CSP):
        0  = HTTP only, no peering. Uses DO cloud metadata for a peerless but
             reliable/efficient download. Standard "no P2P" posture for clients.
        99 = HTTP only, no peering, AND no use of the DO cloud service. Plain HTTP
             from the original source / Microsoft. Appropriate for servers, which
             have no business peering and often sit where DO cloud reachability is
             undesirable.
        (Do NOT use 100 / Bypass -- deprecated in Windows 11 and causes some content
         to fail with 0x80d03002.)

    GP-backed value, so it survives gpupdate cycles. No reboot required; takes effect
    on the next DO download.

.PARAMETER SiteCode
    MECM site code.

.PARAMETER SiteServer
    MECM site server FQDN.

.PARAMETER ClientCollectionName
    If specified, deploys the client baseline (DODownloadMode = ClientDownloadMode)
    to this collection daily with remediation enabled. Target a client-only
    collection (e.g. "All Workstations").

.PARAMETER ServerCollectionName
    If specified, deploys the server baseline (DODownloadMode = ServerDownloadMode)
    to this collection daily with remediation enabled. Target a server-only
    collection (e.g. "All Windows Servers").

.PARAMETER ClientDownloadMode
    Expected DODownloadMode value for clients. Default: 0.

.PARAMETER ServerDownloadMode
    Expected DODownloadMode value for servers. Default: 99.

.PARAMETER DetectOnly
    Create the CIs / deploy without remediation (audit mode).

.EXAMPLE
    .\New-DODownloadModeBaseline.ps1 -SiteCode MCM -SiteServer CM01.contoso.local `
        -ClientCollectionName "All Workstations" -ServerCollectionName "All Windows Servers"

.EXAMPLE
    # Audit only, no deployment yet:
    .\New-DODownloadModeBaseline.ps1 -SiteCode MCM -SiteServer CM01.contoso.local -DetectOnly
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('\A[A-Za-z0-9]{3}\z')][string]$SiteCode,

    [Parameter(Mandatory)]
    [string]$SiteServer,

    [string]$ClientCollectionName,

    [string]$ServerCollectionName,

    [ValidateSet('0', '1', '2', '3', '99')]
    [string]$ClientDownloadMode = '0',

    [ValidateSet('0', '1', '2', '3', '99')]
    [string]$ServerDownloadMode = '99',

    [switch]$DetectOnly
)

$ErrorActionPreference = 'Stop'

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

# ============================================================================
# Helper: build one CI + one Baseline for a given OS class / expected value,
#         and optionally deploy it to a collection.
# ============================================================================

function New-DODownloadModeControl {
    param(
        [string]$OsClass,          # 'Client' or 'Server' -- naming + description only
        [string]$ExpectedValue,    # DODownloadMode value to enforce
        [string]$CollectionName,   # deploy target, or empty to skip deployment
        [bool]  $Detect            # detect-only?
    )

    $KeyPath = 'SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization'
    $CIName  = "Delivery Optimization: DODownloadMode ($OsClass)"
    $CBName  = "Delivery Optimization DODownloadMode ($OsClass)"

    Write-Host "Creating Configuration Item: $CIName"

    $ci = New-CMConfigurationItem `
        -Name $CIName `
        -Description "Enforces HKLM\$KeyPath\DODownloadMode = $ExpectedValue on $OsClass hosts. Controls Delivery Optimization peering / source behavior." `
        -CreationType WindowsOS

    Write-Host "  Adding setting: DODownloadMode = $ExpectedValue"

    $settingParams = @{
        InputObject           = $ci
        Name                  = 'DODownloadMode'
        Description           = "Delivery Optimization download mode. $ExpectedValue enforced for $OsClass."
        Hive                  = 'LocalMachine'
        KeyName               = $KeyPath
        ValueName             = 'DODownloadMode'
        DataType              = 'Integer'
        Is64Bit               = $true
        ValueRule             = $true
        RuleName              = "DODownloadMode equals $ExpectedValue"
        ExpressionOperator    = 'IsEquals'
        ExpectedValue         = $ExpectedValue
        NoncomplianceSeverity = 'Warning'
        ReportNoncompliance   = $true
        RemediateDword        = $true
    }
    if (-not $Detect) { $settingParams.Remediate = $true }

    Add-CMComplianceSettingRegistryKeyValue @settingParams

    Write-Host "  CI created." -ForegroundColor Green

    $ci = Get-CMConfigurationItem -Name $CIName -Fast

    Write-Host "Creating Configuration Baseline: $CBName"

    New-CMBaseline `
        -Name $CBName `
        -Description "Enforces Delivery Optimization DODownloadMode = $ExpectedValue on targeted $OsClass hosts."

    Set-CMBaseline -Name $CBName -AddOSConfigurationItem $ci.CI_ID

    Write-Host "  Baseline created." -ForegroundColor Green

    if ($CollectionName) {
        Write-Host "Deploying baseline to: $CollectionName"

        $schedule = New-CMSchedule -RecurInterval Days -RecurCount 1

        New-CMBaselineDeployment `
            -Name $CBName `
            -CollectionName $CollectionName `
            -EnableEnforcement (-not $Detect) `
            -OverrideServiceWindow $false `
            -GenerateAlert $false `
            -MonitoredByScom $false `
            -Schedule $schedule

        $mode = if ($Detect) { "DETECT ONLY" } else { "DETECT + REMEDIATE" }
        Write-Host "  Deployed daily to '$CollectionName', mode: $mode" -ForegroundColor Green
    }
    else {
        Write-Host "  Baseline created but NOT deployed (no collection supplied for $OsClass)." -ForegroundColor Yellow
    }

    [pscustomobject]@{
        OsClass    = $OsClass
        CI         = $CIName
        Baseline   = $CBName
        Value      = $ExpectedValue
        Collection = if ($CollectionName) { $CollectionName } else { '(not deployed)' }
    }
}

try {
    $results = @(
        New-DODownloadModeControl -OsClass 'Client' -ExpectedValue $ClientDownloadMode `
            -CollectionName $ClientCollectionName -Detect $DetectOnly.IsPresent

        New-DODownloadModeControl -OsClass 'Server' -ExpectedValue $ServerDownloadMode `
            -CollectionName $ServerCollectionName -Detect $DetectOnly.IsPresent
    )

    Write-Host ""
    Write-Host "=== Summary ===" -ForegroundColor Cyan
    Write-Host "Control:  Delivery Optimization Download Mode"
    Write-Host "Reg path: HKLM\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization\DODownloadMode"
    Write-Host "Mode:     $(if ($DetectOnly) { 'Detect only' } else { 'Detect + remediate' })"
    Write-Host ""
    $results | Format-Table OsClass, Value, CI, Baseline, Collection -AutoSize
}
finally {
    Exit-CMSiteDrive -Location $OriginalLocation
}
