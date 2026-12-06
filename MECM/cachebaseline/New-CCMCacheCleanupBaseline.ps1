<#
.SYNOPSIS
    Creates an MECM Configuration Item and Baseline for automated CCM cache cleanup.

.DESCRIPTION
    Creates a CI with a PowerShell discovery script that reports non-persistent cache
    size in MB, and a remediation script that clears non-persistent cache elements.
    Content flagged "Persist in client cache" (0x200) is never touched.

    The CI is added to a new Configuration Baseline. The baseline is NOT deployed
    automatically -- deploy it manually or pass -CollectionName to auto-deploy.

.PARAMETER SiteCode
    MECM site code. Defaults to reading from PSDrive if already connected.

.PARAMETER SiteServer
    MECM site server FQDN. Required if ConfigurationManager module is not already loaded.

.PARAMETER ThresholdGB
    Non-persistent cache size threshold in GB. Discovery reports non-compliant when
    exceeded. Default: 20.

.PARAMETER CollectionName
    If specified, deploys the baseline to this collection with weekly schedule and
    remediation enabled. If omitted, the baseline is created but not deployed.

.EXAMPLE
    .\New-CCMCacheCleanupBaseline.ps1 -SiteServer sccm01.contoso.com -SiteCode MCM

.EXAMPLE
    .\New-CCMCacheCleanupBaseline.ps1 -SiteServer sccm01.contoso.com -SiteCode MCM -CollectionName "All Workstations"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('\A[A-Za-z0-9]{3}\z')][string]$SiteCode,

    [Parameter(Mandatory)]
    [string]$SiteServer,

    [int]$ThresholdGB = 20,

    [string]$CollectionName
)

$ErrorActionPreference = 'Stop'

# ============================================================================
# Scripts (embedded as strings for the CI)
# ============================================================================

$DiscoveryScript = @'
$CMObject = New-Object -ComObject UIResource.UIResourceMgr
$Cache = $CMObject.GetCacheInfo()
$NonPersistent = $Cache.GetCacheElements() | Where-Object { -not ($_.ContentFlags -band 0x200) }
$SizeMB = ($NonPersistent | Measure-Object -Property ContentSize -Sum).Sum
if ($null -eq $SizeMB) { $SizeMB = 0 }
[math]::Round($SizeMB / 1024)
'@

$RemediationScript = @'
$CMObject = New-Object -ComObject UIResource.UIResourceMgr
$Cache = $CMObject.GetCacheInfo()
$Cache.GetCacheElements() | Where-Object { -not ($_.ContentFlags -band 0x200) } | ForEach-Object {
    $Cache.DeleteCacheElement($_.CacheElementID)
}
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
    $ThresholdMB = $ThresholdGB * 1024
    $CIName = "CCM Cache Cleanup - Non-Persistent Content"
    $CBName = "CCM Cache Cleanup"
    $SettingName = "NonPersistentCacheSizeMB"
    $RuleName = "Cache size within ${ThresholdGB}GB limit"

    # ========================================================================
    # Create Configuration Item
    # ========================================================================

    Write-Host "Creating Configuration Item: $CIName"

    $ci = New-CMConfigurationItem `
        -Name $CIName `
        -Description "Reports non-persistent CCM cache size in MB. Remediates by clearing non-persistent cache elements. Content marked 'Persist in client cache' is never removed." `
        -CreationType WindowsOS

    Write-Host "  Adding script compliance setting..."

    Add-CMComplianceSettingScript `
        -InputObject $ci `
        -Name $SettingName `
        -Description "Returns non-persistent cache size in MB" `
        -DataType Integer `
        -DiscoveryScriptLanguage PowerShell `
        -DiscoveryScriptText $DiscoveryScript `
        -RemediationScriptLanguage PowerShell `
        -RemediationScriptText $RemediationScript `
        -Is64Bit `
        -NoRule

    Write-Host "  Adding compliance rule..."

    # Get the setting object from the CI to pass to New-CMComplianceRuleValue
    $ci = Get-CMConfigurationItem -Name $CIName -Fast
    $setting = $ci | Get-CMComplianceSetting -SettingName $SettingName

    $setting | New-CMComplianceRuleValue `
        -RuleName $RuleName `
        -ExpressionOperator LessEquals `
        -ExpectedValue $ThresholdMB `
        -NoncomplianceSeverity Warning `
        -Remediate `
        -ReportNoncompliance

    Write-Host "  CI created successfully." -ForegroundColor Green

    # ========================================================================
    # Create Configuration Baseline
    # ========================================================================

    Write-Host "Creating Configuration Baseline: $CBName"

    New-CMBaseline `
        -Name $CBName `
        -Description "Weekly cleanup of non-persistent CCM cache content exceeding ${ThresholdGB}GB. VPN/ZPA and other persistent content is preserved."

    Set-CMBaseline -Name $CBName -AddOSConfigurationItem $ci.CI_ID

    Write-Host "  Baseline created successfully." -ForegroundColor Green

    # ========================================================================
    # Deploy (optional)
    # ========================================================================

    if ($CollectionName) {
        Write-Host "Deploying baseline to collection: $CollectionName"

        $schedule = New-CMSchedule -RecurInterval Days -RecurCount 7

        New-CMBaselineDeployment `
            -Name $CBName `
            -CollectionName $CollectionName `
            -EnableEnforcement $true `
            -OverrideServiceWindow $false `
            -GenerateAlert $false `
            -MonitoredByScom $false `
            -Schedule $schedule

        Write-Host "  Baseline deployed with weekly schedule, remediation enabled." -ForegroundColor Green
    }
    else {
        Write-Host ""
        Write-Host "Baseline created but NOT deployed. To deploy:" -ForegroundColor Yellow
        Write-Host "  1. Open MECM Console > Assets and Compliance > Compliance Settings > Configuration Baselines"
        Write-Host "  2. Right-click '$CBName' > Deploy"
        Write-Host "  3. Check 'Remediate noncompliant rules when supported'"
        Write-Host "  4. Target your workstation collection"
        Write-Host "  5. Set schedule to Simple (every 7 days)"
    }

    Write-Host ""
    Write-Host "=== Summary ===" -ForegroundColor Cyan
    Write-Host "CI:        $CIName"
    Write-Host "Baseline:  $CBName"
    Write-Host "Threshold: ${ThresholdGB}GB (${ThresholdMB}MB)"
    Write-Host "Preserves: Content with 'Persist in client cache' flag (0x200)"
    Write-Host "Cleans:    DeleteCacheElement (skips in-use content)"
}
finally {
    Exit-CMSiteDrive -Location $OriginalLocation
}
