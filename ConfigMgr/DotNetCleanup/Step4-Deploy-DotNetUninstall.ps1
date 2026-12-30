#Requires -Version 5.1
<#
.SYNOPSIS
    Step 4: deploys Microsoft Windows Desktop Runtime applications as Uninstall deployments to their matching collections.

.DESCRIPTION
    Reads a removal JSON file that says which runtime versions and bitnesses to remove.
    For each selected ConfigMgr application named
    "Microsoft Windows Desktop Runtime - <version> (<bitness>)",
    creates a Required Uninstall deployment to the device collection named
    "<CollectionNamePrefix><application name>".

    Step 1 names each collection exactly like the ARP display name and the application.
    The default prefix is empty.

    Optional "keep latest" protection: the newest version of each protected major
    (default 10 and 11) for each bitness is never deployed for uninstall.
    Use -KeepLatest, -DoNotKeepLatest, or -AskKeepLatest for the question
    "Keep latest version?".

    Existing deployments of the application to that collection are skipped and not changed.
    Nothing is deleted.

.PARAMETER SiteCode
    ConfigMgr site code. Default: MCM

.PARAMETER SqlServer
    Optional SMS Provider used only to create the site PSDrive when it does not exist, as in step 1.

.PARAMETER DestinationRoot
    Folder that holds the removal JSON when -RemovalJsonPath is not given.
    Default: C:\temp\dotnet

.PARAMETER RemovalJsonPath
    Removal JSON file. Default: <DestinationRoot>\dotnet-removal.json

.PARAMETER CollectionNamePrefix
    Text placed before the application name to form the collection name.
    Default: ''

.PARAMETER KeepLatest
    Protect the newest version of each protected major for each bitness.

.PARAMETER DoNotKeepLatest
    Do not protect the newest versions, and do not ask.

.PARAMETER AskKeepLatest
    Ask "Keep latest version?" when neither -KeepLatest nor -DoNotKeepLatest is given.

.PARAMETER ProtectedMajorVersions
    Major versions whose newest release per bitness is protected when keep latest is on.
    Default: 10, 11

.EXAMPLE
    .\Step4-Deploy-DotNetUninstall.ps1 -SiteCode MCM -DestinationRoot '\\server\share\dotnet' -WhatIf

.EXAMPLE
    .\Step4-Deploy-DotNetUninstall.ps1 -SiteCode MCM -RemovalJsonPath '\\server\share\dotnet\dotnet-removal.json' -AskKeepLatest
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [ValidatePattern('^[A-Za-z0-9]{3}$')]
    [string]$SiteCode,

    [string]$SqlServer,

    [string]$ProviderMachineName,

    [ValidateNotNullOrEmpty()]
    [string]$DestinationRoot = 'C:\temp\dotnet',

    [string]$RemovalJsonPath,

    [AllowEmptyString()]
    [string]$CollectionNamePrefix = '',

    [switch]$KeepLatest,

    [switch]$DoNotKeepLatest,

    [switch]$AskKeepLatest,

    [ValidateNotNullOrEmpty()]
    [int[]]$ProtectedMajorVersions = @(10, 11)
)

Set-StrictMode -Version Latest

function Get-FileSystemPath {
    param([Parameter(Mandatory)][string]$Path)
    if ($Path -like 'Microsoft.PowerShell.Core\FileSystem::*') { return $Path }
    return ('Microsoft.PowerShell.Core\FileSystem::' + $Path)
}

function ConvertTo-DeviceCollectionFolderPath {
    param([AllowEmptyString()][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    $normalized = $Path.Trim().Replace('/', '\')
    $normalized = [regex]::Replace($normalized, '^[A-Za-z0-9]{3}:\\', '')
    $parts = @($normalized -split '\\' | Where-Object { $_ -ne '' })
    if ($parts.Count -eq 0) { return '' }
    if ($parts[0] -in @('Device Collections', 'DeviceCollections', 'Device Collection')) {
        $parts[0] = 'DeviceCollection'
    }
    elseif ($parts[0] -ne 'DeviceCollection') {
        $parts = @('DeviceCollection') + $parts
    }
    return ($parts -join '\')
}

function Get-CmSiteDrives {
    return @(Get-PSDrive -PSProvider CMSite -ErrorAction SilentlyContinue | Where-Object { $null -ne $_ })
}

function Write-ProviderDiscovery {
    param(
        [Parameter(Mandatory)][string]$Message
    )
    if ($Message -like 'No SMS Provider was found.*' -or $Message -like 'Configuration Manager module was not loaded*') {
        Write-Warning $Message
    }
    else {
        Write-Host $Message
    }
}

function Get-DiscoveryDrive {
    $location = Get-Location
    if ($location -and $location.PSObject.Properties['Drive'] -and $location.Drive) {
        $drive = $location.Drive
        if ($drive.PSObject.Properties['Provider'] -and $drive.Provider -and [string]$drive.Provider.Name -eq 'CMSite' -and [string]$drive.Name -match '^[A-Za-z0-9]{3}$') {
            return $drive
        }
    }
    $drives = @(Get-CmSiteDrives | Where-Object { [string]$_.Name -match '^[A-Za-z0-9]{3}$' })
    if ($drives.Count -eq 1) { return $drives[0] }
    return $null
}

function Get-DiscoveryProperty {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return '' }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return '' }
    return ([string]$property.Value).Trim()
}

function Get-DriveRoot {
    param($Drive)
    return (Get-DiscoveryProperty -Object $Drive -Name 'Root').TrimEnd('\')
}

function Get-RegistryDiscoveryValue {
    param([Parameter(Mandatory)][string]$Path)
    try {
        return (Get-ItemProperty -LiteralPath $Path -ErrorAction Stop)
    }
    catch {
        Write-Verbose ("Registry key was not read: {0}: {1}" -f $Path, $_.Exception.Message)
        return $null
    }
}

function Get-SavedConsoleConnection {
    $mruPaths = @(
        'Registry::HKEY_CURRENT_USER\Software\Microsoft\ConfigMgr10\AdminUI\MRU',
        'Registry::HKEY_CURRENT_USER\Software\Microsoft\ConfigMgr10\Admin UI\MRU'
    )
    foreach ($mru in $mruPaths) {
        $keys = @()
        try {
            $keys = @(Get-ChildItem -LiteralPath $mru -ErrorAction Stop)
        }
        catch {
            Write-Verbose ("Registry key was not read: {0}: {1}" -f $mru, $_.Exception.Message)
        }
        $ordered = @($keys | Where-Object { $null -ne $_ } | Sort-Object -Property @{
                Expression = {
                    $child = Get-DiscoveryProperty -Object $_ -Name 'PSChildName'
                    if ($child -match '^\d{1,8}$') { [int]$child } else { [int]::MaxValue }
                }
            })
        foreach ($key in $ordered) {
            $child = Get-DiscoveryProperty -Object $key -Name 'PSChildName'
            if (-not $child) { continue }
            $path = $mru + '\' + $child
            $entry = Get-RegistryDiscoveryValue -Path $path
            $server = Get-DiscoveryProperty -Object $entry -Name 'ServerName'
            if ($server) {
                $site = Get-DiscoveryProperty -Object $entry -Name 'SiteCode'
                if ($site -notmatch '^[A-Za-z0-9]{3}$') { $site = '' }
                return [pscustomobject]@{ Provider = $server.TrimEnd('\'); SiteCode = $site.ToUpperInvariant(); Source = $path }
            }
        }
    }

    $machinePaths = @(
        'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\WOW6432Node\Microsoft\ConfigMgr10\AdminUI\Connection',
        'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\ConfigMgr10\AdminUI\Connection'
    )
    foreach ($path in $machinePaths) {
        $entry = Get-RegistryDiscoveryValue -Path $path
        $server = Get-DiscoveryProperty -Object $entry -Name 'Server'
        if ($server) {
            return [pscustomobject]@{ Provider = $server.TrimEnd('\'); SiteCode = ''; Source = $path }
        }
    }
    return $null
}

function Import-DiscoveryCmModule {
    if (Get-Module -Name ConfigurationManager) { return }
    if (-not $env:SMS_ADMIN_UI_PATH) {
        Write-Verbose 'SMS_ADMIN_UI_PATH is not set; skipping the Configuration Manager module during provider discovery.'
        return
    }
    $psd1Path = (Split-Path $env:SMS_ADMIN_UI_PATH -Parent).TrimEnd('\') + '\ConfigurationManager.psd1'
    Write-ProviderDiscovery -Message ('Importing Configuration Manager module from {0}.' -f $psd1Path)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    Import-Module $psd1Path -ErrorAction Stop
    Write-ProviderDiscovery ('Configuration Manager module imported in {0:N1} s.' -f $watch.Elapsed.TotalSeconds)
}

function Get-DiscoveredProvider {
    param(
        [AllowEmptyString()][string]$ProviderMachineName,
        [AllowEmptyString()][string]$SqlServer,
        [AllowEmptyString()][string]$SessionProvider,
        [switch]$SkipModuleImport
    )
    if (-not [string]::IsNullOrWhiteSpace($ProviderMachineName)) { return $ProviderMachineName.Trim() }
    foreach ($name in @('APP_PACKAGER_CM_PROVIDER', 'SUITE_CM_PROVIDER')) {
        $value = [Environment]::GetEnvironmentVariable($name)
        if (-not [string]::IsNullOrWhiteSpace($value)) {
            Write-ProviderDiscovery ('SMS Provider from {0}: {1}' -f $name, $value.Trim())
            return $value.Trim()
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($SessionProvider)) {
        Write-ProviderDiscovery ('SMS Provider from the main session site drive: {0}' -f $SessionProvider.Trim())
        return $SessionProvider.Trim()
    }
    $root = Get-DriveRoot -Drive (Get-DiscoveryDrive)
    if ($root) {
        Write-ProviderDiscovery ('SMS Provider from the ConfigMgr site drive: {0}' -f $root)
        return $root
    }

    if (-not $SkipModuleImport) {
        try {
            Import-DiscoveryCmModule
        }
        catch {
            Write-ProviderDiscovery ('Configuration Manager module was not loaded during provider discovery: {0}' -f $_.Exception.Message)
        }
    }
    $root = Get-DriveRoot -Drive (Get-DiscoveryDrive)
    if ($root) {
        Write-ProviderDiscovery ('SMS Provider from the ConfigMgr site drive: {0}' -f $root)
        return $root
    }

    $saved = Get-SavedConsoleConnection
    if ($null -ne $saved -and $saved.Provider) {
        Write-ProviderDiscovery ('SMS Provider from the saved ConfigMgr console connection ({0}): {1}' -f $saved.Source, $saved.Provider)
        return [string]$saved.Provider
    }

    if (-not [string]::IsNullOrWhiteSpace($SqlServer)) {
        Write-ProviderDiscovery ('No SMS Provider was found. Using the SQL Server you entered: {0}' -f $SqlServer.Trim())
        return $SqlServer.Trim()
    }
    Write-ProviderDiscovery 'No SMS Provider was found. Specify the SMS Provider with -ProviderMachineName. WMI discovery will be skipped until a provider is available.'
    return ''
}

function Get-DiscoveredSiteCode {
    param(
        [AllowEmptyString()][string]$SiteCode,
        [AllowEmptyString()][string]$ProviderMachineName
    )
    if (-not [string]::IsNullOrWhiteSpace($SiteCode)) { return $SiteCode.Trim().ToUpperInvariant() }

    $location = Get-Location
    if ($location.Drive -and $location.Drive.Provider -and $location.Drive.Provider.Name -eq 'CMSite' -and $location.Drive.Name -match '^[A-Za-z0-9]{3}$') {
        return $location.Drive.Name.ToUpperInvariant()
    }
    $drives = @(Get-CmSiteDrives | Where-Object { $_.Name -match '^[A-Za-z0-9]{3}$' })
    if ($drives.Count -eq 1) { return $drives[0].Name.ToUpperInvariant() }

    foreach ($name in @('SUITE_CM_SITECODE', 'APP_PACKAGER_SITE')) {
        $value = [Environment]::GetEnvironmentVariable($name)
        if ($value -and $value.Trim() -match '^[A-Za-z0-9]{3}$') { return $value.Trim().ToUpperInvariant() }
    }

    if (-not [string]::IsNullOrWhiteSpace($ProviderMachineName)) {
        $saved = Get-SavedConsoleConnection
        if ($null -ne $saved -and $saved.SiteCode -and $saved.Provider -eq $ProviderMachineName.Trim().TrimEnd('\')) {
            Write-ProviderDiscovery ('Site code from the saved ConfigMgr console connection: {0}' -f $saved.SiteCode)
            return [string]$saved.SiteCode
        }
        try {
            $locations = @(Get-CimInstance -ComputerName $ProviderMachineName -Namespace 'root\sms' -ClassName 'SMS_ProviderLocation' -OperationTimeoutSec 30 -ErrorAction Stop)
            $local = @($locations | Where-Object { $_.ProviderForLocalSite -eq $true })
            if ($local.Count -eq 0) { $local = $locations }
            $codes = @($local | ForEach-Object { [string]$_.SiteCode } | Where-Object { $_ -match '^[A-Za-z0-9]{3}$' } | Select-Object -Unique)
            if ($codes.Count -ge 1) { return $codes[0].ToUpperInvariant() }
        }
        catch {
            Write-Warning ("Site code lookup on {0} failed: {1}" -f $ProviderMachineName, $_.Exception.Message)
        }
    }
    throw 'The site code could not be discovered. Pass -SiteCode, or run from the ConfigMgr console PowerShell session, or pass -ProviderMachineName so the site code can be read from the SMS Provider.'
}

function Get-DiscoveredSqlSettings {
    param(
        [AllowEmptyString()][string]$SqlServer,
        [AllowEmptyString()][string]$DatabaseName,
        [bool]$DatabaseSpecified,
        [AllowEmptyString()][string]$SiteCode,
        [AllowEmptyString()][string]$ProviderMachineName
    )
    $sql = $SqlServer
    $database = $DatabaseName

    $needSql = [string]::IsNullOrWhiteSpace($sql)
    $needDatabase = -not $DatabaseSpecified -or [string]::IsNullOrWhiteSpace($database)
    if (-not $needSql -and -not $needDatabase) {
        return [pscustomobject]@{ SqlServer = $sql.Trim(); DatabaseName = $database.Trim() }
    }

    if (-not [string]::IsNullOrWhiteSpace($SiteCode) -and (Get-Command -Name Get-CMSiteRole -ErrorAction SilentlyContinue)) {
        $previous = Get-Location
        try {
            if (Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction SilentlyContinue) {
                Set-Location -Path "$($SiteCode):\" -ErrorAction Stop
                if ($needSql) {
                    $roles = @(Get-CMSiteRole -RoleName 'SMS SQL Server' -SiteCode $SiteCode -ErrorAction Stop | Where-Object { $null -ne $_ })
                    foreach ($role in $roles) {
                        foreach ($property in @('NetworkOSPath', 'ServerName', 'Name')) {
                            if ($role.PSObject.Properties[$property] -and -not [string]::IsNullOrWhiteSpace([string]$role.$property)) {
                                $candidate = ([string]$role.$property).Trim().TrimStart('\')
                                if ($candidate) { $sql = $candidate; $needSql = $false; break }
                            }
                        }
                        if (-not $needSql) { break }
                    }
                }
            }
        }
        catch {
            Write-Warning ("Get-CMSiteRole did not return the SQL Server: {0}" -f $_.Exception.Message)
        }
        finally {
            Set-Location -LiteralPath $previous.Path -ErrorAction SilentlyContinue
        }
    }

    if (($needSql -or $needDatabase) -and -not [string]::IsNullOrWhiteSpace($ProviderMachineName) -and -not [string]::IsNullOrWhiteSpace($SiteCode)) {
        try {
            $definitions = @(Get-CimInstance -ComputerName $ProviderMachineName -Namespace ('root\sms\site_' + $SiteCode) -ClassName 'SMS_SCI_SiteDefinition' -OperationTimeoutSec 30 -ErrorAction Stop)
            foreach ($definition in $definitions) {
                if ($needSql -and $definition.PSObject.Properties['SQLServerName'] -and -not [string]::IsNullOrWhiteSpace([string]$definition.SQLServerName)) {
                    $sql = ([string]$definition.SQLServerName).Trim()
                    $needSql = $false
                }
                if ($needDatabase -and $definition.PSObject.Properties['SQLDatabaseName'] -and -not [string]::IsNullOrWhiteSpace([string]$definition.SQLDatabaseName)) {
                    $database = ([string]$definition.SQLDatabaseName).Trim()
                    $needDatabase = $false
                }
            }
        }
        catch {
            Write-Warning ("Site definition lookup failed: {0}" -f $_.Exception.Message)
        }
    }

    if ($needSql -or [string]::IsNullOrWhiteSpace($sql)) {
        throw 'The SQL Server could not be discovered. Pass -SqlServer, or pass -ProviderMachineName so the SQL Server can be read from the site.'
    }
    if ([string]::IsNullOrWhiteSpace($database)) {
        $database = 'CM_' + $SiteCode
    }
    return [pscustomobject]@{ SqlServer = $sql.Trim(); DatabaseName = $database.Trim() }
}

$ErrorActionPreference = 'Stop'

$results = New-Object 'System.Collections.Generic.List[object]'
$startLocation = Get-Location
$fatal = $false

function Add-StepResult {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Status,
        [AllowEmptyString()][string]$Detail = ''
    )
    $results.Add([pscustomobject]@{ Name = $Name; Status = $Status; Detail = $Detail })
}

function Join-WindowsPath {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Child)
    if ($Root -match '^(\\\\|[A-Za-z]:[\\/])') {
        return ($Root.TrimEnd([char[]]@('\', '/')) + '\' + $Child)
    }
    return [System.IO.Path]::Combine($Root, $Child)
}

function Get-ProviderPath {
    param([Parameter(Mandatory)][string]$Path)
    return ('Microsoft.PowerShell.Core\FileSystem::' + $Path)
}

function Get-JsonValue {
    param([AllowNull()]$Item, [Parameter(Mandatory)][string]$Name)
    if ($null -eq $Item) { return $null }
    $property = $Item.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function ConvertTo-RuleList {
    param([AllowNull()]$Value, [Parameter(Mandatory)][string]$Label)

    $rules = New-Object 'System.Collections.Generic.List[object]'
    if ($null -eq $Value) { return , $rules }
    foreach ($entry in @($Value)) {
        if ($null -eq $entry) { continue }
        if ($entry -isnot [System.Management.Automation.PSCustomObject]) {
            throw "$Label contains an entry that is not an object."
        }
        $major = Get-JsonValue -Item $entry -Name 'major'
        $version = Get-JsonValue -Item $entry -Name 'version'
        $bitness = Get-JsonValue -Item $entry -Name 'bitness'
        if ($null -eq $major -and [string]::IsNullOrWhiteSpace([string]$version) -and [string]::IsNullOrWhiteSpace([string]$bitness)) {
            throw "$Label contains an entry with none of major, version, or bitness."
        }
        $parsedMajor = $null
        if ($null -ne $major) {
            $parsedMajor = 0
            if (-not [int]::TryParse([string]$major, [ref]$parsedMajor)) {
                throw "$Label contains a major that is not a number: '$major'."
            }
        }
        $parsedVersion = $null
        if (-not [string]::IsNullOrWhiteSpace([string]$version)) {
            if ([string]$version -notmatch '\A[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?\z' -or -not [version]::TryParse([string]$version, [ref]$parsedVersion)) {
                throw "$Label contains an invalid version: '$version'."
            }
        }
        $arch = $null
        if (-not [string]::IsNullOrWhiteSpace([string]$bitness)) {
            $arch = ([string]$bitness).ToLowerInvariant()
            if ($arch -notin @('x64', 'x86')) {
                throw "$Label contains an unsupported bitness: '$bitness'. Use x64 or x86."
            }
        }
        $rules.Add([pscustomobject]@{ Major = $parsedMajor; Version = $parsedVersion; Bitness = $arch })
    }
    return , $rules
}

function Test-RuleMatch {
    param([Parameter(Mandatory)]$Rule, [Parameter(Mandatory)]$App)
    if ($null -ne $Rule.Major -and $Rule.Major -ne $App.ParsedVersion.Major) { return $false }
    if ($null -ne $Rule.Version -and $Rule.Version -ne $App.ParsedVersion) { return $false }
    if ($null -ne $Rule.Bitness -and $Rule.Bitness -ne $App.Bitness) { return $false }
    return $true
}

function Connect-CMSite {
    param([Parameter(Mandatory)][string]$SiteCode, [string]$SMSProvider)

    if (-not (Get-Module -Name ConfigurationManager)) {
        $candidates = New-Object 'System.Collections.Generic.List[string]'
        if ($env:SMS_ADMIN_UI_PATH) {
            $candidates.Add((Join-WindowsPath -Root (Split-Path -Parent $env:SMS_ADMIN_UI_PATH) -Child 'ConfigurationManager.psd1'))
        }
        foreach ($candidate in @(
            'C:\Program Files (x86)\Microsoft Configuration Manager\AdminConsole\bin\ConfigurationManager.psd1',
            'C:\Program Files\Microsoft Configuration Manager\AdminConsole\bin\ConfigurationManager.psd1',
            'C:\Program Files (x86)\Microsoft Endpoint Manager\AdminConsole\bin\ConfigurationManager.psd1',
            'C:\Program Files\Microsoft Endpoint Manager\AdminConsole\bin\ConfigurationManager.psd1'
        )) { $candidates.Add($candidate) }

        $modulePath = $null
        foreach ($candidate in $candidates) {
            if (Test-Path -LiteralPath (Get-ProviderPath -Path $candidate)) { $modulePath = $candidate; break }
        }
        if ($modulePath) {
            Import-Module -Name $modulePath -Global -DisableNameChecking -ErrorAction Stop
        }
        elseif (Get-Module -ListAvailable -Name ConfigurationManager) {
            Import-Module -Name ConfigurationManager -Global -DisableNameChecking -ErrorAction Stop
        }
        else {
            throw 'Configuration Manager module not found. Run from a system with the ConfigMgr console installed.'
        }
    }

    if (-not (Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction SilentlyContinue)) {
        if ([string]::IsNullOrWhiteSpace($SMSProvider)) { $SMSProvider = $env:APP_PACKAGER_CM_PROVIDER }
        if ([string]::IsNullOrWhiteSpace($SMSProvider)) {
            throw "ConfigMgr PSDrive '$SiteCode' is not available. Open the ConfigMgr console PowerShell session or specify -SqlServer."
        }
        New-PSDrive -Name $SiteCode -PSProvider CMSite -Root $SMSProvider -Scope Global -WhatIf:$false -ErrorAction Stop | Out-Null
    }
    Set-Location -Path "$($SiteCode):\" -ErrorAction Stop
}

function Get-DeploymentActionText {
    param([Parameter(Mandatory)]$Deployment)
    foreach ($name in @('DeploymentAction', 'Action')) {
        $property = $Deployment.PSObject.Properties[$name]
        if ($null -ne $property -and $null -ne $property.Value) {
            $value = [string]$property.Value
            if ($value -eq '2' -or $value -match 'Uninstall') { return 'Uninstall' }
            if ($value -eq '1' -or $value -match 'Install') { return 'Install' }
            return $value
        }
    }
    return 'unknown'
}

try {
if (-not (Get-Module -Name ConfigurationManager)) {
    if ($env:SMS_ADMIN_UI_PATH) {
        $psd1Path = (Split-Path $env:SMS_ADMIN_UI_PATH -Parent).TrimEnd('\') + '\ConfigurationManager.psd1'
        Import-Module $psd1Path -ErrorAction SilentlyContinue
    }
}
$provider = Get-DiscoveredProvider -ProviderMachineName $ProviderMachineName -SqlServer $SqlServer
$SiteCode = Get-DiscoveredSiteCode -SiteCode $SiteCode -ProviderMachineName $provider

    if ($KeepLatest -and $DoNotKeepLatest) {
        throw '-KeepLatest and -DoNotKeepLatest cannot be used together.'
    }
    if ([string]::IsNullOrWhiteSpace($RemovalJsonPath)) {
        $RemovalJsonPath = Join-WindowsPath -Root $DestinationRoot -Child 'dotnet-removal.json'
    }

    Write-Host ('Step 4: uninstall deployments for Microsoft Windows Desktop Runtime')
    Write-Host ('SiteCode               : {0}' -f $SiteCode)
    Write-Host ('RemovalJsonPath        : {0}' -f $RemovalJsonPath)
    Write-Host ('CollectionNamePrefix   : "{0}"' -f $CollectionNamePrefix)

    if (-not (Test-Path -LiteralPath (Get-ProviderPath -Path $RemovalJsonPath) -PathType Leaf)) {
        throw "Removal JSON not found: $RemovalJsonPath"
    }
    $raw = Get-Content -LiteralPath (Get-ProviderPath -Path $RemovalJsonPath) -Raw -Encoding UTF8
    try { $definition = ConvertFrom-Json -InputObject $raw -ErrorAction Stop }
    catch { throw "Could not read removal JSON '$RemovalJsonPath': $($_.Exception.Message)" }
    if ($null -eq $definition -or $definition -isnot [System.Management.Automation.PSCustomObject]) {
        throw "Removal JSON '$RemovalJsonPath' must be an object with include and exclude arrays."
    }

    $include = ConvertTo-RuleList -Value (Get-JsonValue -Item $definition -Name 'include') -Label 'include'
    $exclude = ConvertTo-RuleList -Value (Get-JsonValue -Item $definition -Name 'exclude') -Label 'exclude'
    if ($include.Count -eq 0) {
        throw "Removal JSON '$RemovalJsonPath' has no include entries. Add at least one rule with major, version, or bitness."
    }

    $keep = $false
    if ($KeepLatest) { $keep = $true }
    elseif (-not $DoNotKeepLatest -and $AskKeepLatest) {
        $answer = Read-Host 'Keep latest version? (Y/N)'
        $keep = $answer -match '^(y|yes)$'
    }
    Write-Host ('Keep latest version    : {0}' -f $keep)
    if ($keep) {
        Write-Host ('Protected majors       : {0}' -f ($ProtectedMajorVersions -join ', '))
    }

    Connect-CMSite -SiteCode $SiteCode -SMSProvider $provider

    $pattern = '\AMicrosoft Windows Desktop Runtime - (?<version>[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?)\s+\((?<arch>x64|x86)\)\z'
    $apps = New-Object 'System.Collections.Generic.List[object]'
    Write-Host ('Looking up runtime applications...')
    foreach ($app in @(Get-CMApplication -Name 'Microsoft Windows Desktop Runtime - *' -Fast -ErrorAction Stop)) {
        if ($null -eq $app) { continue }
        $name = [string]$app.LocalizedDisplayName
        $match = [regex]::Match($name, $pattern, 'IgnoreCase')
        if (-not $match.Success) { continue }
        $parsed = $null
        if (-not [version]::TryParse($match.Groups['version'].Value, [ref]$parsed)) { continue }
        $apps.Add([pscustomobject]@{
            Name          = $name
            Version       = $match.Groups['version'].Value
            ParsedVersion = $parsed
            Bitness       = $match.Groups['arch'].Value.ToLowerInvariant()
        })
    }
    Write-Host ('Runtime applications   : {0}' -f $apps.Count)

    $protected = @{}
    if ($keep) {
        foreach ($major in $ProtectedMajorVersions) {
            foreach ($arch in @('x64', 'x86')) {
                $newest = $apps | Where-Object { $_.ParsedVersion.Major -eq $major -and $_.Bitness -eq $arch } |
                    Sort-Object -Property ParsedVersion -Descending | Select-Object -First 1
                if ($null -ne $newest) {
                    $protected[$newest.Name] = $true
                    Write-Host ('Protected              : {0}' -f $newest.Name)
                }
            }
        }
    }

    $selected = New-Object 'System.Collections.Generic.List[object]'
    foreach ($app in @($apps | Sort-Object -Property ParsedVersion, Bitness)) {
        $included = $false
        foreach ($rule in $include) {
            if (Test-RuleMatch -Rule $rule -App $app) { $included = $true; break }
        }
        if (-not $included) {
            Add-StepResult -Name $app.Name -Status 'NotSelected' -Detail 'Not matched by any include rule'
            continue
        }
        $excluded = $false
        foreach ($rule in $exclude) {
            if (Test-RuleMatch -Rule $rule -App $app) { $excluded = $true; break }
        }
        if ($excluded) {
            Add-StepResult -Name $app.Name -Status 'Excluded' -Detail 'Matched an exclude rule'
            continue
        }
        if ($protected.ContainsKey($app.Name)) {
            Add-StepResult -Name $app.Name -Status 'Kept' -Detail 'Newest protected release for this major and bitness'
            continue
        }
        $selected.Add($app)
    }

    foreach ($app in $selected) {
        $collectionName = $CollectionNamePrefix + $app.Name
        Write-Host ''
        Write-Host ('Application            : {0}' -f $app.Name)
        Write-Host ('Collection             : {0}' -f $collectionName)
        try {
            Set-Location -Path "$($SiteCode):\" -ErrorAction Stop
            $collections = @(Get-CMDeviceCollection -Name $collectionName -ErrorAction SilentlyContinue | Where-Object { $null -ne $_ -and [string]$_.Name -eq $collectionName })
            if ($collections.Count -eq 0) {
                throw "Collection '$collectionName' was not found."
            }
            if ($collections.Count -gt 1) {
                throw "More than one collection is named '$collectionName'."
            }

            $deployments = @(Get-CMApplicationDeployment -Name $app.Name -CollectionName $collectionName -DisableWildcardHandling -ErrorAction Stop | Where-Object { $null -ne $_ })
            if ($deployments.Count -gt 0) {
                $actions = @($deployments | ForEach-Object { Get-DeploymentActionText -Deployment $_ })
                $detail = 'Deployment already exists (' + ($actions -join ', ') + ')'
                if ($actions -contains 'Install') {
                    Write-Warning ("An Install deployment of '{0}' to '{1}' already exists. Microsoft Learn says an existing deployment can reinstall the application. It was left unchanged." -f $app.Name, $collectionName)
                    $detail += '; Install deployment can reinstall the application'
                }
                Write-Host ('Skipped                : {0}' -f $detail)
                Add-StepResult -Name $app.Name -Status 'Skipped' -Detail $detail
                continue
            }

            $otherDeployments = @(Get-CMApplicationDeployment -Name $app.Name -DisableWildcardHandling -ErrorAction Stop | Where-Object { $null -ne $_ })
            $otherInstalls = @($otherDeployments | Where-Object { (Get-DeploymentActionText -Deployment $_) -eq 'Install' })
            if ($otherInstalls.Count -gt 0) {
                Write-Warning ("'{0}' has {1} Install deployment(s) on other collections. Microsoft Learn says an existing deployment can reinstall the application." -f $app.Name, $otherInstalls.Count)
            }

            if ($PSCmdlet.ShouldProcess("$($app.Name) -> $collectionName", "Create Required Uninstall deployment on site $SiteCode")) {
                $now = Get-Date
                New-CMApplicationDeployment -Name $app.Name -CollectionName $collectionName -DeployAction Uninstall -DeployPurpose Required -AvailableDateTime $now -DeadlineDateTime $now -TimeBaseOn LocalTime -ErrorAction Stop | Out-Null
                Write-Host ('Created                : Required Uninstall deployment')
                Add-StepResult -Name $app.Name -Status 'Created' -Detail $collectionName
            }
            elseif ($WhatIfPreference) {
                Add-StepResult -Name $app.Name -Status 'WhatIf' -Detail $collectionName
            }
            else {
                Add-StepResult -Name $app.Name -Status 'Skipped' -Detail 'Creation not confirmed'
            }
        }
        catch {
            Write-Warning ("FAILED: {0}: {1}" -f $app.Name, $_.Exception.Message)
            Add-StepResult -Name $app.Name -Status 'Failed' -Detail $_.Exception.Message
        }
    }
}
catch {
    $fatal = $true
    Write-Warning ("SCRIPT FAILED: {0}" -f $_.Exception.Message)
}
finally {
    Set-Location -LiteralPath $startLocation.Path -ErrorAction SilentlyContinue
    Write-Host ''
    Write-Host 'Summary'
    foreach ($result in $results) {
        Write-Host ('{0,-12} {1} : {2}' -f $result.Status, $result.Name, $result.Detail)
    }
    $counts = @{}
    foreach ($status in @('Created', 'WhatIf', 'Skipped', 'Kept', 'Excluded', 'NotSelected', 'Failed')) {
        $counts[$status] = @($results | Where-Object { $_.Status -eq $status }).Count
    }
    Write-Host ('Created: {0} | WhatIf: {1} | Skipped: {2} | Kept latest: {3} | Excluded: {4} | Not selected: {5} | Failed: {6}' -f $counts['Created'], $counts['WhatIf'], $counts['Skipped'], $counts['Kept'], $counts['Excluded'], $counts['NotSelected'], $counts['Failed'])
}

if ($fatal -or @($results | Where-Object { $_.Status -eq 'Failed' }).Count -gt 0) { exit 1 }
