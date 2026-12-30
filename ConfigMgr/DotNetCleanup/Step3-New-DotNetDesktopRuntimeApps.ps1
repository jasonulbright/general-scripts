#Requires -Version 5.1
<#
.SYNOPSIS
    Step 3: creates ConfigMgr applications for staged Microsoft Windows Desktop Runtimes.

.DESCRIPTION
    Reads catalog.json and cm-dotnet-targets.json written by step 2 and creates
    one application per version and bitness. Uses content already copied to the
    ConfigMgr content share. Distributes each application's content right after
    creating it, to one distribution point or one distribution point group.
    Does not copy content or deploy applications.

    Existing applications are not changed, but their content is distributed if
    it has not already been distributed to the specified target.

.PARAMETER SiteCode
    ConfigMgr site code. Default: MCM

.PARAMETER SqlServer
    Optional SMS Provider used only to create the site PSDrive when it does not
    exist, as in step 1. This script does not query SQL Server.

.PARAMETER DestinationRoot
    Local root written by step 2, containing <Version>-<Bitness> subfolders.
    Default: C:\temp\dotnet

.PARAMETER TargetsJsonPath
    Targets JSON written by step 2.
    Default: <DestinationRoot>\cm-dotnet-targets.json

.PARAMETER FileServerPath
    UNC path of the content already copied to the share.
    Pass either the folder that directly contains the <Version>-<Bitness>
    subfolders, or the packager's file server root, which contains
    Applications\Microsoft\.NET Core\<Version>-<Bitness>.
    The script determines which of these two layouts is present.
    Default: \\fileserver\sccm$

.PARAMETER MajorVersions
    .NET major versions to process. Default: 5, 6, 7, 8, 9, 10

.PARAMETER Comment
    Free-form change/WO text stored on the ConfigMgr application Description field.

.PARAMETER EstimatedRuntimeMins
    Estimated runtime in minutes. Default: 15

.PARAMETER MaximumRuntimeMins
    Maximum allowed runtime in minutes. Default: 15

.PARAMETER DistributionPointName
    Name of the one distribution point to receive the content, such as its FQDN.
    Use either this parameter or -DistributionPointGroupName.

.PARAMETER DistributionPointGroupName
    Name of the one distribution point group to receive the content.
    Use either this parameter or -DistributionPointName.

.PARAMETER SkipDistribution
    Create applications without distributing their content.

.PARAMETER LogPath
    Optional log file. Under -WhatIf, logging is written to the console only.

.PARAMETER VerboseLog
    Shows DEBUG log lines on the console.

.EXAMPLE
    .\Step3-New-DotNetDesktopRuntimeApps.ps1 -SiteCode MCM -DestinationRoot C:\temp\dotnet -FileServerPath '\\fileserver\sccm$' -DistributionPointGroupName 'All DPs' -WhatIf
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [ValidatePattern('^[A-Za-z0-9]{3}$')]
    [string]$SiteCode,

    [string]$SqlServer,

    [string]$ProviderMachineName,

    [Alias('StagedRoot', 'DownloadRoot')]
    [ValidateNotNullOrEmpty()]
    [string]$DestinationRoot = 'C:\temp\dotnet',

    [string]$TargetsJsonPath,

    [Alias('ContentShareRoot')]
    [ValidateNotNullOrEmpty()]
    [string]$FileServerPath = "\\fileserver\sccm$",

    [ValidateNotNullOrEmpty()]
    [int[]]$MajorVersions = @(5, 6, 7, 8, 9, 10),

    [AllowEmptyString()]
    [string]$Comment = "",

    [ValidateRange(1, 1440)]
    [int]$EstimatedRuntimeMins = 15,

    [ValidateRange(1, 1440)]
    [int]$MaximumRuntimeMins = 15,

    [AllowEmptyString()]
    [string]$DistributionPointName = '',

    [Alias('DPGroupName')]
    [AllowEmptyString()]
    [string]$DistributionPointGroupName = '',

    [switch]$SkipDistribution,

    [string]$LogPath,

    [switch]$VerboseLog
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

$script:dtLogPath = $null
$script:dtResults = New-Object 'System.Collections.Generic.List[object]'
$script:dtDistributed = 0
$script:dtAlreadyDistributed = 0
$startLocation = Get-Location

function Write-Log {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '', Justification = 'Write-Log is the logging contract used by App Packager.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'Write-Log is the console log used by App Packager.')]
    param(
        [AllowEmptyString()]
        [Parameter(Mandatory, Position = 0)]
        [string]$Message,

        [ValidateSet('INFO', 'WARN', 'ERROR', 'DEBUG')]
        [string]$Level = 'INFO'
    )

    $line = "[{0}] [{1,-5}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    if ($Level -ne 'DEBUG' -or $VerboseLog) {
        Write-Host $line
    }
    if ($script:dtLogPath) {
        try {
            Add-Content -LiteralPath $script:dtLogPath -Value $line -Encoding UTF8 -WhatIf:$false -ErrorAction Stop
        }
        catch {
            Write-Host ("Could not write log file '{0}': {1}" -f $script:dtLogPath, $_.Exception.Message)
            $script:dtLogPath = $null
        }
    }
}

function Add-RunResult {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateSet('Created', 'WhatIf', 'Skipped', 'Ignored', 'Failed')][string]$Status,
        [AllowEmptyString()][string]$Detail = ''
    )
    $script:dtResults.Add([pscustomobject]@{
        Name   = $Name
        Status = $Status
        Detail = $Detail
    })
}

function Join-WindowsPath {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Child
    )
    if ($Root -match '^(\\\\|[A-Za-z]:[\\/])') {
        return ($Root.TrimEnd([char[]]@('\', '/')) + '\' + $Child)
    }
    return [System.IO.Path]::Combine($Root, $Child)
}

function Get-ProviderPath {
    param([Parameter(Mandatory)][string]$Path)
    return ('Microsoft.PowerShell.Core\FileSystem::' + $Path)
}

function Resolve-LocalPath {
    param([Parameter(Mandatory)][string]$Path)

    if ($Path -match '^(\\\\|[A-Za-z]:[\\/]|/)') { return $Path }
    if ($startLocation.Provider.Name -ne 'FileSystem') {
        throw "Relative path '$Path' cannot be resolved because the starting location is not a file system folder. Use an absolute path."
    }
    return [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($startLocation.ProviderPath, $Path))
}

function Get-ItemValue {
    param(
        [AllowNull()]$Item,
        [Parameter(Mandatory)][string]$Name
    )
    if ($null -eq $Item) { return '' }
    $property = $Item.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return '' }
    return [string]$property.Value
}

function Read-JsonEntries {
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$Required
    )

    $providerPath = Get-ProviderPath -Path $Path
    if (-not (Test-Path -LiteralPath $providerPath)) {
        if ($Required) { throw "JSON file not found: $Path" }
        Write-Log "Optional JSON not found      : $Path" -Level WARN
        return [pscustomobject]@{ Present = $false; Entries = @() }
    }

    $raw = Get-Content -LiteralPath $providerPath -Raw -Encoding UTF8 -ErrorAction Stop
    $entries = New-Object 'System.Collections.Generic.List[object]'
    if (-not [string]::IsNullOrWhiteSpace([string]$raw)) {
        try {
            $parsed = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
        }
        catch {
            throw "Could not read JSON file '$Path': $($_.Exception.Message)"
        }
        if ($null -ne $parsed) {
            if ($parsed -isnot [System.Array] -and $parsed -isnot [System.Management.Automation.PSCustomObject]) {
                throw "Expected an array of runtime entries in '$Path'."
            }
            foreach ($entry in $parsed) {
                if ($null -eq $entry -or $entry -isnot [System.Management.Automation.PSCustomObject]) {
                    throw "Found an invalid runtime entry in '$Path'."
                }
                $entries.Add($entry)
            }
        }
    }
    Write-Log ("Read JSON                    : {0} ({1} entries)" -f $Path, $entries.Count)
    return [pscustomobject]@{ Present = $true; Entries = $entries.ToArray() }
}

function Get-RuntimePlan {
    param(
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$Bitness,
        [AllowEmptyString()][string]$FileName = ''
    )

    $parsedVersion = $null
    if ($Version -notmatch '\A[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?\z' -or
        -not [version]::TryParse($Version, [ref]$parsedVersion)) {
        throw "Invalid runtime version '$Version'."
    }
    $arch = $Bitness.ToLowerInvariant()
    if ($arch -notin @('x64', 'x86')) {
        throw "Unsupported bitness '$Bitness' for version $Version."
    }

    $expectedFile = "windowsdesktop-runtime-{0}-win-{1}.exe" -f $Version, $arch
    if ($FileName -and $FileName -ine $expectedFile) {
        throw "Installer file name '$FileName' does not match '$expectedFile'."
    }

    # Match package-dotnet8.ps1, which records the Program Files path of the
    # packaging computer. ProgramW6432 is the 64-bit folder in 32-bit PowerShell.
    $programFiles = $env:ProgramFiles
    if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess -and $env:ProgramW6432) {
        $programFiles = $env:ProgramW6432
    }
    if ([string]::IsNullOrWhiteSpace($programFiles)) {
        $programFiles = '%ProgramFiles%'
        $programFilesX86 = '%ProgramFiles(x86)%'
    }
    else {
        $programFilesX86 = '{0} (x86)' -f $programFiles
    }

    if ($arch -eq 'x86') {
        $detectionParent = '{0}\dotnet\shared\Microsoft.WindowsDesktop.App' -f $programFilesX86
        $is64Bit = $false
    }
    else {
        $detectionParent = '{0}\dotnet\shared\Microsoft.WindowsDesktop.App' -f $programFiles
        $is64Bit = $true
    }

    return [pscustomobject]@{
        Version          = $Version
        ParsedVersion    = $parsedVersion
        Bitness          = $arch
        Folder           = "$Version-$arch"
        FileName         = $expectedFile
        AppName          = "Microsoft Windows Desktop Runtime - $Version ($arch)"
        Publisher        = "Microsoft Corporation"
        InstallCommand   = '"{0}" /install /quiet /norestart' -f $expectedFile
        UninstallCommand = '"{0}" /uninstall /quiet /norestart' -f $expectedFile
        DetectionParent  = $detectionParent
        DetectionPath    = '{0}\{1}' -f $detectionParent, $Version
        Is64Bit          = $is64Bit
    }
}

function Connect-CMSite {
    param(
        [Parameter(Mandatory)][string]$SiteCode,
        [string]$SMSProvider
    )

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
        )) {
            $candidates.Add($candidate)
        }

        $modulePath = $null
        foreach ($candidate in $candidates) {
            if (Test-Path -LiteralPath (Get-ProviderPath -Path $candidate)) {
                $modulePath = $candidate
                break
            }
        }
        if ($modulePath) {
            Import-Module -Name $modulePath -Global -DisableNameChecking -ErrorAction Stop
        }
        elseif (Get-Module -ListAvailable -Name ConfigurationManager) {
            Import-Module -Name ConfigurationManager -Global -DisableNameChecking -ErrorAction Stop
        }
        else {
            throw "Configuration Manager module not found. Run from a system with the ConfigMgr console installed."
        }
    }

    if (-not (Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction SilentlyContinue)) {
        if ([string]::IsNullOrWhiteSpace($SMSProvider)) {
            $SMSProvider = $env:APP_PACKAGER_CM_PROVIDER
        }
        if ([string]::IsNullOrWhiteSpace($SMSProvider)) {
            throw "ConfigMgr PSDrive '$SiteCode' is not available. Open the ConfigMgr console PowerShell session or specify -SqlServer."
        }
        # A session-only PSDrive is needed to read existing applications during -WhatIf.
        New-PSDrive -Name $SiteCode -PSProvider CMSite -Root $SMSProvider -Scope Global -WhatIf:$false -ErrorAction Stop | Out-Null
    }
    Set-Location -Path "$($SiteCode):\" -ErrorAction Stop
}

function Get-VerifiedFile {
    param([Parameter(Mandatory)][string]$Path)
    $item = Get-Item -LiteralPath (Get-ProviderPath -Path $Path) -ErrorAction SilentlyContinue
    if ($null -eq $item -or $item.PSIsContainer) {
        throw "File not found or inaccessible: $Path"
    }
    if ($item.Length -le 0) {
        throw "File is empty: $Path"
    }
    return $item
}

function New-RuntimeApplication {
    param(
        [Parameter(Mandatory)]$Plan,
        [Parameter(Mandatory)][string]$ContentLocation
    )

    Set-Location -Path "$($SiteCode):\" -ErrorAction Stop
    $step = "New-CMApplication ('$($Plan.AppName)')"
    $created = $false
    try {
        $cmApp = New-CMApplication -Name $Plan.AppName -Publisher $Plan.Publisher -SoftwareVersion $Plan.Version -Description $Comment -AutoInstall $true -ErrorAction Stop
        $created = $true
        if ($null -eq $cmApp) {
            $cmApp = Get-CMApplication -Name $Plan.AppName -DisableWildcardHandling -ErrorAction Stop
        }
        Write-Log "Created ConfigMgr application : $($Plan.AppName)"

        # The packager creates detection clauses on a file system drive.
        $step = "New-CMDetectionClauseDirectory ('$($Plan.DetectionPath)')"
        Set-Location -LiteralPath (Get-ProviderPath -Path $DestinationRoot) -ErrorAction Stop
        $clause = New-CMDetectionClauseDirectory -Path $Plan.DetectionParent -DirectoryName $Plan.Version -Existence -Is64Bit:([bool]$Plan.Is64Bit) -ErrorAction Stop

        Set-Location -Path "$($SiteCode):\" -ErrorAction Stop

        $fallback = $true
        $fallbackRaw = ([string]$env:APP_PACKAGER_DT_CONTENT_FALLBACK).Trim()
        if ($fallbackRaw -ieq 'Deny') { $fallback = $false }
        elseif ($fallbackRaw -and $fallbackRaw -ine 'Allow') {
            Write-Log "Unrecognized APP_PACKAGER_DT_CONTENT_FALLBACK '$fallbackRaw'; using Allow." -Level WARN
        }
        $slowMode = 'Download'
        $slowRaw = ([string]$env:APP_PACKAGER_DT_SLOW_NETWORK_MODE).Trim()
        if ($slowRaw -ieq 'DoNothing') { $slowMode = 'DoNothing' }
        elseif ($slowRaw -and $slowRaw -ine 'Download') {
            Write-Log "Unrecognized APP_PACKAGER_DT_SLOW_NETWORK_MODE '$slowRaw'; using Download." -Level WARN
        }

        $dtParams = @{
            ApplicationName           = $Plan.AppName
            DeploymentTypeName        = $Plan.AppName
            ContentLocation           = $ContentLocation
            InstallCommand            = $Plan.InstallCommand
            UninstallCommand          = $Plan.UninstallCommand
            InstallationBehaviorType  = 'InstallForSystem'
            LogonRequirementType      = 'WhetherOrNotUserLoggedOn'
            EstimatedRuntimeMins      = $EstimatedRuntimeMins
            MaximumRuntimeMins        = $MaximumRuntimeMins
            ContentFallback           = $fallback
            SlowNetworkDeploymentMode = $slowMode
            UserInteractionMode       = 'Hidden'
            RebootBehavior            = 'BasedOnExitCode'
            AddDetectionClause        = @($clause)
            ErrorAction               = 'Stop'
        }

        $step = "Add-CMScriptDeploymentType ('$($Plan.AppName)')"
        Add-CMScriptDeploymentType @dtParams | Out-Null
    }
    catch {
        $message = "$step failed: $($_.Exception.Message)"
        if ($_.InvocationInfo) {
            Write-Log ("Failure location             : line {0}: {1}" -f $_.InvocationInfo.ScriptLineNumber, ([string]$_.InvocationInfo.Line).Trim()) -Level DEBUG
        }
        if ($created) {
            $message += " The application was created but may be incomplete. Check it in ConfigMgr before rerunning."
        }
        throw $message
    }

    # Revision cleanup is housekeeping, as in App Packager.
    try {
        $currentCi = [UInt32]$cmApp.CI_ID
        $history = @(Get-CMApplicationRevisionHistory -Id $currentCi -ErrorAction SilentlyContinue | Where-Object { $null -ne $_ })
        $revisions = @(foreach ($revision in $history) {
                if ($revision.PSObject.Properties['Revision']) { [UInt32]$revision.Revision }
                elseif ($revision.PSObject.Properties['CIVersion']) { [UInt32]$revision.CIVersion }
            })
        if ($revisions.Count -gt 1) {
            foreach ($old in @($revisions | Sort-Object -Unique -Descending | Select-Object -Skip 1)) {
                Remove-CMApplicationRevisionHistory -Id $currentCi -Revision $old -Force -ErrorAction Stop
            }
        }
    }
    catch {
        Write-Log "Revision history cleanup     : $($_.Exception.Message)" -Level WARN
    }
}

function Send-RuntimeContent {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$ApplicationName)

    if ($SkipDistribution) { return 'content distribution skipped' }

    if (-not [string]::IsNullOrWhiteSpace($DistributionPointGroupName)) {
        $distributionTarget = "distribution point group '$DistributionPointGroupName'"
    }
    else {
        $distributionTarget = "distribution point '$DistributionPointName'"
    }

    if (-not $PSCmdlet.ShouldProcess($ApplicationName, "Distribute content to $distributionTarget")) {
        if ($WhatIfPreference) { return "would distribute content to $distributionTarget" }
        return 'content distribution not confirmed'
    }

    try {
        if (-not [string]::IsNullOrWhiteSpace($DistributionPointGroupName)) {
            Start-CMContentDistribution -ApplicationName $ApplicationName -DistributionPointGroupName $DistributionPointGroupName -ErrorAction Stop | Out-Null
        }
        else {
            Start-CMContentDistribution -ApplicationName $ApplicationName -DistributionPointName $DistributionPointName -ErrorAction Stop | Out-Null
        }
        $script:dtDistributed++
        Write-Log "Content distribution         : initiated to $distributionTarget"
        return "content distribution initiated to $distributionTarget"
    }
    catch {
        if ($_.Exception.Message -match 'already been targeted|already distributed') {
            $script:dtAlreadyDistributed++
            Write-Log "Content distribution         : already targeted to $distributionTarget (treated as success)"
            return "content already distributed to $distributionTarget"
        }
        throw "The application exists, but content distribution to $distributionTarget failed: $($_.Exception.Message). Rerun with the same distribution target to retry."
    }
}

# --- Main ---
$fatal = $false
$preview = [bool]$WhatIfPreference

try {
if (-not (Get-Module -Name ConfigurationManager)) {
    if ($env:SMS_ADMIN_UI_PATH) {
        $psd1Path = (Split-Path $env:SMS_ADMIN_UI_PATH -Parent).TrimEnd('\') + '\ConfigurationManager.psd1'
        Import-Module $psd1Path -ErrorAction SilentlyContinue
    }
}
$provider = Get-DiscoveredProvider -ProviderMachineName $ProviderMachineName -SqlServer $SqlServer
$SiteCode = Get-DiscoveredSiteCode -SiteCode $SiteCode -ProviderMachineName $provider

    $hasDP = -not [string]::IsNullOrWhiteSpace($DistributionPointName)
    $hasDPGroup = -not [string]::IsNullOrWhiteSpace($DistributionPointGroupName)
    if ($hasDP -and $hasDPGroup) {
        throw 'Specify only one distribution target: -DistributionPointName or -DistributionPointGroupName, not both.'
    }
    if ($SkipDistribution -and ($hasDP -or $hasDPGroup)) {
        throw '-SkipDistribution cannot be combined with -DistributionPointName or -DistributionPointGroupName.'
    }
    if (-not $SkipDistribution -and -not $hasDP -and -not $hasDPGroup) {
        throw 'No distribution target specified. Pass -DistributionPointGroupName or -DistributionPointName, or pass -SkipDistribution to create applications without distributing content.'
    }
    if ($EstimatedRuntimeMins -gt $MaximumRuntimeMins) {
        throw "-EstimatedRuntimeMins ($EstimatedRuntimeMins) cannot be greater than -MaximumRuntimeMins ($MaximumRuntimeMins)."
    }

    $DestinationRoot = Resolve-LocalPath -Path $DestinationRoot
    $explicitTargets = -not [string]::IsNullOrWhiteSpace($TargetsJsonPath)
    if ($explicitTargets) {
        $TargetsJsonPath = Resolve-LocalPath -Path $TargetsJsonPath
    }
    else {
        $TargetsJsonPath = Join-WindowsPath -Root $DestinationRoot -Child 'cm-dotnet-targets.json'
    }

    if (-not [string]::IsNullOrWhiteSpace($LogPath)) {
        if ($preview) {
            Write-Log "WhatIf: log file will not be written: $LogPath"
        }
        else {
            $resolvedLog = Resolve-LocalPath -Path $LogPath.Trim()
            $logParent = Split-Path -Path $resolvedLog -Parent
            if ($resolvedLog.StartsWith([string][char]92 + [char]92)) {
                $logParent = $resolvedLog.Substring(0, $resolvedLog.LastIndexOf('\'))
            }
            if ($logParent -and -not (Test-Path -LiteralPath (Get-ProviderPath -Path $logParent))) {
                New-Item -ItemType Directory -Path (Get-ProviderPath -Path $logParent) -Force -ErrorAction Stop | Out-Null
            }
            $script:dtLogPath = Get-ProviderPath -Path $resolvedLog
        }
    }

    Write-Log ("=" * 60)
    Write-Log "Microsoft Windows Desktop Runtime - Create ConfigMgr applications"
    Write-Log ("=" * 60)
    Write-Log "SiteCode                     : $SiteCode"
    Write-Log "DestinationRoot              : $DestinationRoot"
    Write-Log "TargetsJsonPath              : $TargetsJsonPath"
    Write-Log "FileServerPath               : $FileServerPath"
    Write-Log "Preview only                 : $preview"

    if ($FileServerPath -notmatch '\A\\\\[^\\]+\\[^\\]+(\\.*)?\z') {
        throw ('FileServerPath must be a UNC path. Got: ' + $FileServerPath)
    }
    if (-not (Test-Path -LiteralPath (Get-ProviderPath -Path $DestinationRoot) -PathType Container)) {
        throw "Staged root does not exist or is inaccessible: $DestinationRoot"
    }
    if (-not (Test-Path -LiteralPath (Get-ProviderPath -Path $FileServerPath) -PathType Container)) {
        throw "Network root path not accessible: $FileServerPath"
    }

    $catalogPath = Join-WindowsPath -Root $DestinationRoot -Child 'catalog.json'
    $catalog = Read-JsonEntries -Path $catalogPath
    $targets = Read-JsonEntries -Path $TargetsJsonPath -Required:$explicitTargets

    $folders = @(Get-ChildItem -LiteralPath (Get-ProviderPath -Path $DestinationRoot) -Directory -ErrorAction Stop | Sort-Object -Property Name)
    $folderPattern = '\A(?<version>[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?)-(?<arch>x64|x86|arm64)\z'

    $sourceEntries = New-Object 'System.Collections.Generic.List[object]'
    $targetKeys = @{}
    foreach ($target in $targets.Entries) {
        $targetKey = '{0}-{1}' -f (Get-ItemValue -Item $target -Name 'Version'), (Get-ItemValue -Item $target -Name 'Bitness').ToLowerInvariant()
        $targetKeys[$targetKey] = $true
    }

    if ($catalog.Present) {
        Write-Log "Input source                 : catalog.json"
        foreach ($entry in $catalog.Entries) {
            $fileName = Get-ItemValue -Item $entry -Name 'FileName'
            $sourceEntries.Add([pscustomobject]@{
                Version  = Get-ItemValue -Item $entry -Name 'Version'
                Bitness  = Get-ItemValue -Item $entry -Name 'Bitness'
                FileName = $fileName
                Invalid  = $(if ([string]::IsNullOrWhiteSpace($fileName)) { 'catalog.json entry has no FileName.' } else { '' })
            })
        }
    }
    elseif ($targets.Present) {
        Write-Log "Input source                 : cm-dotnet-targets.json (catalog.json not found)" -Level WARN
        foreach ($entry in $targets.Entries) {
            $sourceEntries.Add([pscustomobject]@{
                Version  = Get-ItemValue -Item $entry -Name 'Version'
                Bitness  = Get-ItemValue -Item $entry -Name 'Bitness'
                FileName = ''
                Invalid  = ''
            })
        }
    }
    else {
        Write-Log "Input source                 : staged folders (no JSON files found)" -Level WARN
        foreach ($folder in $folders) {
            $folderMatch = [regex]::Match($folder.Name, $folderPattern, 'IgnoreCase')
            if ($folderMatch.Success) {
                $sourceEntries.Add([pscustomobject]@{
                    Version  = $folderMatch.Groups['version'].Value
                    Bitness  = $folderMatch.Groups['arch'].Value
                    FileName = ''
                    Invalid  = ''
                })
            }
        }
    }

    $plans = New-Object 'System.Collections.Generic.List[object]'
    $seen = @{}
    foreach ($entry in $sourceEntries) {
        $key = '{0}-{1}' -f $entry.Version, ([string]$entry.Bitness).ToLowerInvariant()
        if ([string]::IsNullOrWhiteSpace($entry.Version) -and [string]::IsNullOrWhiteSpace($entry.Bitness)) {
            $key = '(entry without Version or Bitness)'
        }
        try {
            if ($seen.ContainsKey($key)) {
                Write-Log "Duplicate entry ignored      : $key" -Level WARN
                Add-RunResult -Name $key -Status Ignored -Detail 'Duplicate entry'
                continue
            }
            $seen[$key] = $true

            if ($entry.Invalid) { throw $entry.Invalid }
            if ($entry.Bitness -ieq 'arm64') {
                Write-Log "Ignoring ARM64 runtime       : $key (only x64 and x86 are supported)" -Level WARN
                Add-RunResult -Name $key -Status Ignored -Detail 'ARM64 is not supported'
                continue
            }
            if ([string]::IsNullOrWhiteSpace($entry.Version) -or [string]::IsNullOrWhiteSpace($entry.Bitness)) {
                throw "Entry must contain Version and Bitness."
            }
            $plan = Get-RuntimePlan -Version $entry.Version -Bitness $entry.Bitness -FileName $entry.FileName
            if ($MajorVersions -notcontains $plan.ParsedVersion.Major) {
                Write-Log "Ignoring major version       : $key (not in -MajorVersions)"
                Add-RunResult -Name $key -Status Ignored -Detail 'Major version excluded by -MajorVersions'
                continue
            }
            if ($catalog.Present -and $targets.Present -and -not $targetKeys.ContainsKey($plan.Folder)) {
                Write-Log "Not listed in targets JSON   : $key (present in catalog.json; processing it)" -Level WARN
            }
            $plans.Add($plan)
        }
        catch {
            Write-Log "Invalid entry                : $key : $($_.Exception.Message)" -Level ERROR
            Add-RunResult -Name $key -Status Failed -Detail $_.Exception.Message
        }
    }

    foreach ($targetKey in @($targetKeys.Keys | Sort-Object)) {
        if (-not $seen.ContainsKey($targetKey)) {
            Write-Log "Target has no catalog entry  : $targetKey (step 2 did not record an installer)" -Level WARN
            Add-RunResult -Name $targetKey -Status Ignored -Detail 'Listed in targets JSON but missing from catalog.json'
        }
    }
    foreach ($folder in $folders) {
        if (-not $seen.ContainsKey($folder.Name.ToLowerInvariant())) {
            $listed = $false
            foreach ($targetKey in $targetKeys.Keys) {
                if ($targetKey -ieq $folder.Name) { $listed = $true; break }
            }
            if (-not $listed) {
                Write-Log "Ignoring staged folder       : $($folder.Name) (not selected by the input data or not a runtime folder)"
                Add-RunResult -Name $folder.Name -Status Ignored -Detail 'Staged folder not selected by the input data or not a runtime folder'
            }
        }
    }

    # Accept the folder that directly holds the subfolders, or the packager's
    # file server root. Never create or modify folders on the share.
    $nestedRoot = $FileServerPath
    foreach ($segment in @('Applications', 'Microsoft', '.NET Core')) {
        $nestedRoot = Join-WindowsPath -Root $nestedRoot -Child $segment
    }
    $directFound = 0
    $nestedFound = 0
    foreach ($plan in $plans) {
        if (Test-Path -LiteralPath (Get-ProviderPath -Path (Join-WindowsPath -Root $FileServerPath -Child $plan.Folder)) -PathType Container) {
            $directFound++
        }
        if (Test-Path -LiteralPath (Get-ProviderPath -Path (Join-WindowsPath -Root $nestedRoot -Child $plan.Folder)) -PathType Container) {
            $nestedFound++
        }
    }
    $contentRoot = $FileServerPath
    if ($directFound -gt 0 -and $nestedFound -gt 0) {
        throw "Runtime folders exist under both '$FileServerPath' and '$nestedRoot'. Pass the exact folder to use with -FileServerPath."
    }
    if ($nestedFound -gt 0) { $contentRoot = $nestedRoot }
    Write-Log "Content root                 : $contentRoot"

    if ($plans.Count -gt 0) {
        $connected = $true
        try {
            Connect-CMSite -SiteCode $SiteCode -SMSProvider $provider
        }
        catch {
            if (-not $preview) { throw }
            $connected = $false
            Write-Log "WhatIf: ConfigMgr is unavailable; previewing without checking existing applications. $($_.Exception.Message)" -Level WARN
        }

        foreach ($plan in @($plans | Sort-Object -Property ParsedVersion, Bitness)) {
            Write-Log ""
            Write-Log "Application                  : $($plan.AppName)"
            try {
                if ($connected) {
                    Set-Location -Path "$($SiteCode):\" -ErrorAction Stop
                    $existing = @(Get-CMApplication -Name $plan.AppName -DisableWildcardHandling -ErrorAction Stop | Where-Object { $null -ne $_ })
                    if ($existing.Count -gt 0) {
                        Write-Log "Application already exists   : $($plan.AppName) (unchanged)" -Level WARN
                        $detail = 'Application already exists'
                        $deploymentTypes = @(Get-CMDeploymentType -ApplicationName $plan.AppName -ErrorAction Stop | Where-Object { $null -ne $_ })
                        if ($deploymentTypes.Count -eq 0) {
                            $detail = 'Application already exists but has no deployment type; unchanged'
                            Write-Log "Existing application has no deployment type. Check it in ConfigMgr." -Level WARN
                        }
                        if (-not $SkipDistribution) {
                            if ($existing.Count -gt 1) {
                                throw "More than one application is named '$($plan.AppName)'. Content was not distributed."
                            }
                            elseif ($deploymentTypes.Count -eq 0) {
                                throw "Existing application '$($plan.AppName)' has no deployment type. Content was not distributed."
                            }
                            else {
                                $detail += '; ' + (Send-RuntimeContent -ApplicationName $plan.AppName)
                            }
                        }
                        Add-RunResult -Name $plan.AppName -Status Skipped -Detail $detail
                        continue
                    }
                }

                $localFile = Join-WindowsPath -Root (Join-WindowsPath -Root $DestinationRoot -Child $plan.Folder) -Child $plan.FileName
                $contentLocation = Join-WindowsPath -Root $contentRoot -Child $plan.Folder
                $remoteFile = Join-WindowsPath -Root $contentLocation -Child $plan.FileName
                $localItem = Get-VerifiedFile -Path $localFile
                $remoteItem = Get-VerifiedFile -Path $remoteFile
                if ($localItem.Length -ne $remoteItem.Length) {
                    throw "File size differs between staged file '$localFile' ($($localItem.Length) bytes) and shared file '$remoteFile' ($($remoteItem.Length) bytes)."
                }

                Write-Log "Content location             : $contentLocation"
                Write-Log "Install command              : $($plan.InstallCommand)"
                Write-Log "Uninstall command            : $($plan.UninstallCommand)"
                Write-Log "Detection folder             : $($plan.DetectionPath) (Is64Bit=$($plan.Is64Bit))"

                if ($PSCmdlet.ShouldProcess($plan.AppName, "Create ConfigMgr application on site $SiteCode")) {
                    New-RuntimeApplication -Plan $plan -ContentLocation $contentLocation
                    Set-Location -Path "$($SiteCode):\" -ErrorAction Stop
                    $distributionDetail = Send-RuntimeContent -ApplicationName $plan.AppName
                    Add-RunResult -Name $plan.AppName -Status Created -Detail ($contentLocation + '; ' + $distributionDetail)
                }
                elseif ($preview) {
                    $distributionDetail = Send-RuntimeContent -ApplicationName $plan.AppName -WhatIf
                    Add-RunResult -Name $plan.AppName -Status WhatIf -Detail ($contentLocation + '; ' + $distributionDetail)
                }
                else {
                    Write-Log "Creation not confirmed       : $($plan.AppName)" -Level WARN
                    Add-RunResult -Name $plan.AppName -Status Skipped -Detail 'Creation not confirmed'
                }
            }
            catch {
                Write-Log "FAILED                       : $($plan.AppName) : $($_.Exception.Message)" -Level ERROR
                Add-RunResult -Name $plan.AppName -Status Failed -Detail $_.Exception.Message
            }
        }
    }
    else {
        Write-Log "No runtime applications to process." -Level WARN
    }
}
catch {
    $fatal = $true
    Write-Log "SCRIPT FAILED: $($_.Exception.Message)" -Level ERROR
    if ($_.InvocationInfo) {
        Write-Log ("Failure location             : line {0}: {1}" -f $_.InvocationInfo.ScriptLineNumber, ([string]$_.InvocationInfo.Line).Trim()) -Level DEBUG
    }
}
finally {
    Set-Location -LiteralPath $startLocation.Path -ErrorAction SilentlyContinue

    Write-Log ""
    Write-Log ("=" * 60)
    Write-Log "Summary"
    Write-Log ("=" * 60)
    foreach ($result in $script:dtResults) {
        Write-Log ("{0,-8} {1} : {2}" -f $result.Status, $result.Name, $result.Detail)
    }
    $counts = @{}
    foreach ($status in @('Created', 'WhatIf', 'Skipped', 'Ignored', 'Failed')) {
        $counts[$status] = @($script:dtResults | Where-Object { $_.Status -eq $status }).Count
    }
    Write-Log ("Created: {0} | WhatIf: {1} | Skipped existing/unconfirmed: {2} | Ignored: {3} | Failed: {4}" -f $counts['Created'], $counts['WhatIf'], $counts['Skipped'], $counts['Ignored'], $counts['Failed'])
    Write-Log ("Content distribution: {0} initiated | {1} already distributed" -f $script:dtDistributed, $script:dtAlreadyDistributed)
    Write-Log "No applications were deployed."
    if ($fatal) { Write-Log "The run stopped because of a script error." -Level ERROR }
}

if ($fatal -or @($script:dtResults | Where-Object { $_.Status -eq 'Failed' }).Count -gt 0) {
    exit 1
}
