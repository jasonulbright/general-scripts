<#
.SYNOPSIS
    Creates an MECM CI + Baseline that disables legacy TLS / SSL protocols and forces .NET strong crypto.

.DESCRIPTION
    24 native registry-value compliance settings on a single CI:

      SCHANNEL\Protocols (20 settings)
        SSL 2.0, SSL 3.0, TLS 1.0, TLS 1.1 - Server + Client - Enabled=0, DisabledByDefault=1
        TLS 1.2                            - Server + Client - Enabled=1, DisabledByDefault=0

      .NET Framework v4.0.30319 (4 settings)
        SchUseStrongCrypto      = 1   (HKLM + WOW6432Node)
        SystemDefaultTlsVersions = 1   (HKLM + WOW6432Node)

    No embedded scripts. MECM handles discovery, comparison, and remediation natively.

    Reboot required for SCHANNEL to reload protocol configuration.

    TLS 1.3 is intentionally out of scope (not supported on Server 2019 and earlier).

.PARAMETER SiteCode
    MECM site code.

.PARAMETER SiteServer
    MECM site server FQDN.

.PARAMETER CollectionName
    If specified, deploys the baseline to this collection daily with remediation enabled.

.PARAMETER DetectOnly
    Create the CI without remediation.

.EXAMPLE
    .\New-TLSLegacyDisableBaseline.ps1 -SiteServer CM01.contoso.local -SiteCode MCM -CollectionName "All Desktop and Server Clients"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('\A[A-Za-z0-9]{3}\z')][string]$SiteCode,

    [Parameter(Mandatory)]
    [string]$SiteServer,

    [string]$CollectionName,

    [switch]$DetectOnly
)

$ErrorActionPreference = 'Stop'

# ============================================================================
# Desired-state table
# ============================================================================

$KeyPathSchannel = 'SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL\Protocols'
$KeyPathNet64    = 'SOFTWARE\Microsoft\.NETFramework\v4.0.30319'
$KeyPathNet32    = 'SOFTWARE\WOW6432Node\Microsoft\.NETFramework\v4.0.30319'

$Settings = @(
    # === Legacy protocols disabled ===
    @{ SettingName = 'SSL2_0-Server-Enabled';            KeyPath = "$KeyPathSchannel\SSL 2.0\Server"; ValueName = 'Enabled';           Value = '0' }
    @{ SettingName = 'SSL2_0-Server-DisabledByDefault';  KeyPath = "$KeyPathSchannel\SSL 2.0\Server"; ValueName = 'DisabledByDefault'; Value = '1' }
    @{ SettingName = 'SSL2_0-Client-Enabled';            KeyPath = "$KeyPathSchannel\SSL 2.0\Client"; ValueName = 'Enabled';           Value = '0' }
    @{ SettingName = 'SSL2_0-Client-DisabledByDefault';  KeyPath = "$KeyPathSchannel\SSL 2.0\Client"; ValueName = 'DisabledByDefault'; Value = '1' }

    @{ SettingName = 'SSL3_0-Server-Enabled';            KeyPath = "$KeyPathSchannel\SSL 3.0\Server"; ValueName = 'Enabled';           Value = '0' }
    @{ SettingName = 'SSL3_0-Server-DisabledByDefault';  KeyPath = "$KeyPathSchannel\SSL 3.0\Server"; ValueName = 'DisabledByDefault'; Value = '1' }
    @{ SettingName = 'SSL3_0-Client-Enabled';            KeyPath = "$KeyPathSchannel\SSL 3.0\Client"; ValueName = 'Enabled';           Value = '0' }
    @{ SettingName = 'SSL3_0-Client-DisabledByDefault';  KeyPath = "$KeyPathSchannel\SSL 3.0\Client"; ValueName = 'DisabledByDefault'; Value = '1' }

    @{ SettingName = 'TLS1_0-Server-Enabled';            KeyPath = "$KeyPathSchannel\TLS 1.0\Server"; ValueName = 'Enabled';           Value = '0' }
    @{ SettingName = 'TLS1_0-Server-DisabledByDefault';  KeyPath = "$KeyPathSchannel\TLS 1.0\Server"; ValueName = 'DisabledByDefault'; Value = '1' }
    @{ SettingName = 'TLS1_0-Client-Enabled';            KeyPath = "$KeyPathSchannel\TLS 1.0\Client"; ValueName = 'Enabled';           Value = '0' }
    @{ SettingName = 'TLS1_0-Client-DisabledByDefault';  KeyPath = "$KeyPathSchannel\TLS 1.0\Client"; ValueName = 'DisabledByDefault'; Value = '1' }

    @{ SettingName = 'TLS1_1-Server-Enabled';            KeyPath = "$KeyPathSchannel\TLS 1.1\Server"; ValueName = 'Enabled';           Value = '0' }
    @{ SettingName = 'TLS1_1-Server-DisabledByDefault';  KeyPath = "$KeyPathSchannel\TLS 1.1\Server"; ValueName = 'DisabledByDefault'; Value = '1' }
    @{ SettingName = 'TLS1_1-Client-Enabled';            KeyPath = "$KeyPathSchannel\TLS 1.1\Client"; ValueName = 'Enabled';           Value = '0' }
    @{ SettingName = 'TLS1_1-Client-DisabledByDefault';  KeyPath = "$KeyPathSchannel\TLS 1.1\Client"; ValueName = 'DisabledByDefault'; Value = '1' }

    # === TLS 1.2 enabled ===
    @{ SettingName = 'TLS1_2-Server-Enabled';            KeyPath = "$KeyPathSchannel\TLS 1.2\Server"; ValueName = 'Enabled';           Value = '1' }
    @{ SettingName = 'TLS1_2-Server-DisabledByDefault';  KeyPath = "$KeyPathSchannel\TLS 1.2\Server"; ValueName = 'DisabledByDefault'; Value = '0' }
    @{ SettingName = 'TLS1_2-Client-Enabled';            KeyPath = "$KeyPathSchannel\TLS 1.2\Client"; ValueName = 'Enabled';           Value = '1' }
    @{ SettingName = 'TLS1_2-Client-DisabledByDefault';  KeyPath = "$KeyPathSchannel\TLS 1.2\Client"; ValueName = 'DisabledByDefault'; Value = '0' }

    # === .NET Framework 4.x strong crypto ===
    @{ SettingName = 'NET64-SchUseStrongCrypto';         KeyPath = $KeyPathNet64;                      ValueName = 'SchUseStrongCrypto';      Value = '1' }
    @{ SettingName = 'NET64-SystemDefaultTlsVersions';   KeyPath = $KeyPathNet64;                      ValueName = 'SystemDefaultTlsVersions'; Value = '1' }
    @{ SettingName = 'NET32-SchUseStrongCrypto';         KeyPath = $KeyPathNet32;                      ValueName = 'SchUseStrongCrypto';      Value = '1' }
    @{ SettingName = 'NET32-SystemDefaultTlsVersions';   KeyPath = $KeyPathNet32;                      ValueName = 'SystemDefaultTlsVersions'; Value = '1' }
)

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
    $CIName = "Compliance: TLS Legacy Disable"
    $CBName = "Compliance TLS Legacy Disable"

    Write-Host "Creating Configuration Item: $CIName"

    $ci = New-CMConfigurationItem `
        -Name $CIName `
        -Description "Disables SSL 2.0, SSL 3.0, TLS 1.0, TLS 1.1 in SCHANNEL (server + client). Enables TLS 1.2. Forces .NET Framework 4.x to SystemDefaultTlsVersions and SchUseStrongCrypto in both 64-bit and WOW6432Node paths. 24 native reg-value settings." `
        -CreationType WindowsOS

    Write-Host "  Adding 24 native reg-value settings..."

    foreach ($s in $Settings) {
        $params = @{
            InputObject           = $ci
            Name                  = $s.SettingName
            Description           = "$($s.KeyPath)\$($s.ValueName) = $($s.Value)"
            Hive                  = 'LocalMachine'
            KeyName               = $s.KeyPath
            ValueName             = $s.ValueName
            DataType              = 'Integer'
            Is64Bit               = $true
            ValueRule             = $true
            RuleName              = "$($s.SettingName) equals $($s.Value)"
            ExpressionOperator    = 'IsEquals'
            ExpectedValue         = $s.Value
            NoncomplianceSeverity = 'Critical'
            ReportNoncompliance   = $true
            RemediateDword        = $true
        }
        if (-not $DetectOnly) { $params.Remediate = $true }
        Add-CMComplianceSettingRegistryKeyValue @params
    }

    Write-Host "  CI created with 24 settings." -ForegroundColor Green

    $ci = Get-CMConfigurationItem -Name $CIName -Fast

    Write-Host "Creating Configuration Baseline: $CBName"

    New-CMBaseline `
        -Name $CBName `
        -Description "Enforces SCHANNEL legacy protocol disable + TLS 1.2 enable + .NET strong crypto. CIS / DISA STIG mapped."

    Set-CMBaseline -Name $CBName -AddOSConfigurationItem $ci.CI_ID

    Write-Host "  Baseline created." -ForegroundColor Green

    if ($CollectionName) {
        Write-Host "Deploying baseline to: $CollectionName"

        $schedule = New-CMSchedule -RecurInterval Days -RecurCount 1

        New-CMBaselineDeployment `
            -Name $CBName `
            -CollectionName $CollectionName `
            -EnableEnforcement (-not $DetectOnly) `
            -OverrideServiceWindow $false `
            -GenerateAlert $false `
            -MonitoredByScom $false `
            -Schedule $schedule

        $mode = if ($DetectOnly) { "DETECT ONLY" } else { "DETECT + REMEDIATE" }
        Write-Host "  Deployed daily, mode: $mode" -ForegroundColor Green
    }
    else {
        Write-Host ""
        Write-Host "Baseline created but NOT deployed. Re-run with -CollectionName." -ForegroundColor Yellow
    }

    Write-Host ""
    Write-Host "=== Summary ===" -ForegroundColor Cyan
    Write-Host "Control:   TLS Legacy Disable (SCHANNEL + .NET 4.x)"
    Write-Host "CI:        $CIName"
    Write-Host "Baseline:  $CBName"
    Write-Host "Mode:      $(if ($DetectOnly) { 'Detect only' } else { 'Detect + remediate' })"
    Write-Host "Settings:  $($Settings.Count) reg DWORDs"
    Write-Host "Reboot:    Required for SCHANNEL to reload protocol config"
}
finally {
    Exit-CMSiteDrive -Location $OriginalLocation
}
