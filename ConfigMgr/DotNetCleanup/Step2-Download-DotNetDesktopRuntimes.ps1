#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
[string]$SqlServer,

[string]$ProviderMachineName,

[string]$DatabaseName,

[string]$SiteCode,

[string]$NameFilter = 'Microsoft Windows Desktop Runtime - %',

[int[]]$MajorVersions = @(5, 6, 7, 8, 9, 10),

[string]$DestinationRoot = 'C:\temp\dotnet',

[string]$TargetsJsonPath,

[switch]$SkipDownload,

[switch]$Overwrite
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


function ConvertTo-JsonArray {
# Windows PowerShell 5.1 writes a single piped object as {...} instead of [{...}].
param([object[]]$Items)
$items = @($Items | Where-Object { $null -ne $_ })
if ($items.Count -eq 0) { return '[]' }
$json = ConvertTo-Json -InputObject $items -Depth 3
if ($items.Count -eq 1 -and $json.TrimStart().StartsWith('{')) { return ('[' + [Environment]::NewLine + $json + [Environment]::NewLine + ']') }
return $json
}
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol =
[Net.SecurityProtocolType]::Tls12

$databaseSpecified = $PSBoundParameters.ContainsKey('DatabaseName') -and -not [string]::IsNullOrWhiteSpace($DatabaseName)
if (-not (Get-Module -Name ConfigurationManager)) {
    if ($env:SMS_ADMIN_UI_PATH) {
        $psd1Path = (Split-Path $env:SMS_ADMIN_UI_PATH -Parent).TrimEnd('\') + '\ConfigurationManager.psd1'
        Import-Module $psd1Path -ErrorAction SilentlyContinue
    }
}
$provider = Get-DiscoveredProvider -ProviderMachineName $ProviderMachineName -SqlServer ''
$SiteCode = Get-DiscoveredSiteCode -SiteCode $SiteCode -ProviderMachineName $provider
$sqlSettings = Get-DiscoveredSqlSettings -SqlServer $SqlServer -DatabaseName $DatabaseName -DatabaseSpecified $databaseSpecified -SiteCode $SiteCode -ProviderMachineName $provider
$SqlServer = $sqlSettings.SqlServer
$DatabaseName = $sqlSettings.DatabaseName

if ([string]::IsNullOrWhiteSpace($DestinationRoot)) { $DestinationRoot = 'C:\temp\dotnet' }
if (-not ($DestinationRoot -match '^(\\\\|[A-Za-z]:[\/])')) {
    $DestinationRoot = [System.IO.Path]::Combine([Environment]::CurrentDirectory, $DestinationRoot)
}

# 1. SQL DISTINCT query matching the collection-creation pattern
$sql = @"
SELECT DISTINCT
sw.ARPDisplayName0 AS ARPDisplayName
FROM v_GS_INSTALLED_SOFTWARE sw
INNER JOIN v_GS_COMPUTER_SYSTEM cs
ON cs.ResourceID = sw.ResourceID
WHERE sw.ProductName0 LIKE @NameFilter
AND sw.ARPDisplayName0 IS NOT NULL
AND sw.ARPDisplayName0 <> ''
ORDER BY sw.ARPDisplayName0;
"@

$connString = "Server=$SqlServer;Database=$DatabaseName;Integrated Security=True;TrustServerCertificate=True;Connect Timeout=15;"
$rawNames = [System.Collections.Generic.List[string]]::new()

$conn = [System.Data.SqlClient.SqlConnection]::new($connString)
try {
$cmd = $conn.CreateCommand()
$cmd.CommandTimeout = 600
$cmd.CommandText = $sql
$param = $cmd.Parameters.Add('@NameFilter',
[System.Data.SqlDbType]::NVarChar, 256)
$param.Value = $NameFilter

Write-Host ("Opening SQL connection to {0}, database {1}; running the inventory query (command timeout 600 s)." -f $SqlServer, $DatabaseName)
$sqlWatch = [System.Diagnostics.Stopwatch]::StartNew()
$conn.Open()
$reader = $cmd.ExecuteReader()
try {
while ($reader.Read()) {
$rawNames.Add([string]$reader['ARPDisplayName'])
}
}
finally {
$reader.Close()
}
}
finally {
$conn.Dispose()
}
Write-Host ("Inventory query returned {0} runtime names in {1:N1} s." -f $rawNames.Count, $sqlWatch.Elapsed.TotalSeconds)

# 2. Hashtable dedup + regex filtering (same parsing approach as collection creation)
$seenTargets = @{}
$targets = [System.Collections.Generic.List[object]]::new()

foreach ($arpName in ($rawNames | Select-Object -Unique)) {
$verMatch = [regex]::Match($arpName,
'(?<!\d)(\d+)\.(\d+\.\d+(?:\.\d+)?)(?!\d)')
if (-not $verMatch.Success) { continue }

$major = [int]$verMatch.Groups[1].Value
if ($MajorVersions -notcontains $major) { continue }

$version = "$major.$($verMatch.Groups[2].Value)"
$channel = "$major.0"

$arch = if ($arpName -match '\((x64|x86|arm64)\)') {
$matches[1].ToLowerInvariant()
}
elseif ($arpName -match '(?i)\b(x64|amd64|win-x64)\b') { 'x64' }
elseif ($arpName -match '(?i)\b(x86|win32|win-x86)\b') { 'x86' }
elseif ($arpName -match '(?i)\b(arm64|win-arm64)\b') { 'arm64' }
else { $null }

$bitnesses = if ($null -eq $arch) { @('x64', 'x86') } else { @($arch) }

foreach ($bitness in $bitnesses) {
$key = "$version|$bitness"
if (-not $seenTargets.ContainsKey($key)) {
$seenTargets[$key] = $true
$targets.Add([PSCustomObject]@{
Channel = $channel
Major = $major
Version = $version
Bitness = $bitness
ARPDisplayName = $arpName
})
}
}
}

$uniqueTargets = @($targets | Sort-Object Major, Version, Bitness)

if ([string]::IsNullOrWhiteSpace($TargetsJsonPath)) {
$TargetsJsonPath = $DestinationRoot.TrimEnd('\') + '\cm-dotnet-targets.json'
}
elseif (-not ($TargetsJsonPath -match '^(\\\\|[A-Za-z]:[\/])')) {
$TargetsJsonPath = [System.IO.Path]::Combine([Environment]::CurrentDirectory, $TargetsJsonPath)
}

if ($PSCmdlet.ShouldProcess($DestinationRoot, 'Create destination folder')) {
New-Item -Path (Get-FileSystemPath -Path $DestinationRoot) -ItemType Directory -Force | Out-Null
}
$targetsDir = Split-Path -Path $TargetsJsonPath -Parent
if ($targetsDir -and -not (Test-Path -LiteralPath (Get-FileSystemPath -Path $targetsDir))) {
if ($PSCmdlet.ShouldProcess($targetsDir, 'Create folder for targets JSON')) {
New-Item -Path (Get-FileSystemPath -Path $targetsDir) -ItemType Directory -Force | Out-Null
}
}
if ($PSCmdlet.ShouldProcess($TargetsJsonPath, 'Write targets JSON')) {
ConvertTo-JsonArray -Items $uniqueTargets | Set-Content -LiteralPath (Get-FileSystemPath -Path $TargetsJsonPath) -Encoding UTF8
Write-Verbose "Saved $($uniqueTargets.Count) unique targets to $TargetsJsonPath"
}

if ($SkipDownload -or $uniqueTargets.Count -eq 0) {
$uniqueTargets
return
}

# 3. Download from Microsoft release-metadata feeds into C:\temp\dotnet\<version>-<bitness>\
$feedCache = @{}
$manifest = [System.Collections.Generic.List[object]]::new()

foreach ($grp in ($uniqueTargets | Group-Object -Property Channel)) {
$channel = $grp.Name
$releasesUrl = "https://dotnetcli.blob.core.windows.net/dotnet/release-metadata/$channel/releases.json"

if (-not $feedCache.ContainsKey($channel)) {
Write-Verbose "Fetching metadata for .NET $channel from $releasesUrl"
try {
$feedCache[$channel] = Invoke-RestMethod -Uri $releasesUrl -UseBasicParsing
}
catch {
Write-Warning "Failed to fetch metadata for channel $channel`: $($_.Exception.Message)"
continue
}
}

$releases = @($feedCache[$channel].releases)

foreach ($target in $grp.Group) {
$rel = $releases | Where-Object { $_.'release-version' -eq $target.Version
} | Select-Object -First 1
if ($null -eq $rel -or $null -eq $rel.windowsdesktop -or $null -eq
$rel.windowsdesktop.files) {
Write-Warning "No windowsdesktop metadata found for .NET $($target.Version) ($($target.Bitness))"
continue
}

$fileEntry = $rel.windowsdesktop.files | Where-Object {
$_.rid -eq "win-$($target.Bitness)" -and $_.url -match '\.exe$'
} | Select-Object -First 1

if ($null -eq $fileEntry) {
Write-Warning "No .exe installer found for .NET $($target.Version) ($($target.Bitness))"
continue
}

$url = [string]$fileEntry.url
$fileName = [System.IO.Path]::GetFileName(([Uri]$url).LocalPath)
$targetDir = $DestinationRoot.TrimEnd('\') + '\' + "$($target.Version)-$($target.Bitness)"
$targetFile = $targetDir.TrimEnd('\') + '\' + $fileName

$downloaded = $false
if (-not (Test-Path -LiteralPath (Get-FileSystemPath -Path $targetFile)) -or $Overwrite) {
if ($PSCmdlet.ShouldProcess($targetFile, "Download .NET $($target.Version) ($($target.Bitness))")) {
New-Item -Path (Get-FileSystemPath -Path $targetDir) -ItemType Directory -Force | Out-Null
Invoke-WebRequest -Uri $url -OutFile (Get-FileSystemPath -Path $targetFile) -UseBasicParsing
$downloaded = $true
Write-Verbose "Downloaded .NET $($target.Version) ($($target.Bitness)) -> $targetFile"
}
}
else {
Write-Verbose "Exists, skipping .NET $($target.Version) ($($target.Bitness)) -> $targetFile"
}

$manifest.Add([PSCustomObject]@{
Channel = $channel
Version = $target.Version
Bitness = $target.Bitness
FileName = $fileName
SourceUrl = $url
TargetPath = $targetFile
Downloaded = $downloaded
})
}
}

$manifestPath = $DestinationRoot.TrimEnd('\') + '\catalog.json'
if ($PSCmdlet.ShouldProcess($manifestPath, 'Write catalog.json')) {
ConvertTo-JsonArray -Items $manifest.ToArray() | Set-Content -LiteralPath (Get-FileSystemPath -Path $manifestPath) -Encoding UTF8
Write-Verbose "Wrote manifest ($($manifest.Count) entries) to $manifestPath"
}

$manifest
