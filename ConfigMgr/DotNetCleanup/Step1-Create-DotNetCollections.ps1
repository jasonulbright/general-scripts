#Requires -Version 5.1

[CmdletBinding(SupportsShouldProcess)]
param(
[string]$SiteCode,

[string]$SqlServer,

[string]$ProviderMachineName,

[string]$DatabaseName,

[string]$LimitingCollectionName = 'All Systems',

[string]$CollectionFolderPath = 'DeviceCollection\Inventory\.NET Runtimes',

[int]$RefreshDays = 7,

[string]$NameFilter = 'Microsoft Windows Desktop Runtime - %'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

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


$created = 0
$skipped = 0
$declined = 0
$failed = 0

$databaseSpecified = $PSBoundParameters.ContainsKey('DatabaseName') -and -not [string]::IsNullOrWhiteSpace($DatabaseName)
$provider = Get-DiscoveredProvider -ProviderMachineName $ProviderMachineName -SqlServer ''
if (-not (Get-Module -Name ConfigurationManager)) {
    if ($env:SMS_ADMIN_UI_PATH) {
        $psd1Path = (Split-Path $env:SMS_ADMIN_UI_PATH -Parent).TrimEnd('\') + '\ConfigurationManager.psd1'
        Import-Module $psd1Path -ErrorAction SilentlyContinue
    }
}
$SiteCode = Get-DiscoveredSiteCode -SiteCode $SiteCode -ProviderMachineName $provider
if (-not [string]::IsNullOrWhiteSpace($provider) -and -not (Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction SilentlyContinue)) {
    try {
        New-PSDrive -Name $SiteCode -PSProvider CMSite -Root $provider -Scope Global -ErrorAction Stop | Out-Null
    }
    catch {
        Write-Verbose ("Site drive was not created before SQL discovery: {0}" -f $_.Exception.Message)
    }
}
$sqlSettings = Get-DiscoveredSqlSettings -SqlServer $SqlServer -DatabaseName $DatabaseName -DatabaseSpecified $databaseSpecified -SiteCode $SiteCode -ProviderMachineName $provider
$SqlServer = $sqlSettings.SqlServer
$DatabaseName = $sqlSettings.DatabaseName

# 1. Query distinct .NET runtime ARPDisplayName values from CM_DB
$sqlQuery = @"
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
$runtimes = [System.Collections.Generic.List[string]]::new()

$conn = [System.Data.SqlClient.SqlConnection]::new($connString)
try {
$cmd = $conn.CreateCommand()
$cmd.CommandTimeout = 600
$cmd.CommandText = $sqlQuery
$param = $cmd.Parameters.Add('@NameFilter',
[System.Data.SqlDbType]::NVarChar, 256)
$param.Value = $NameFilter

Write-Host ("Opening SQL connection to {0}, database {1}; running the inventory query (command timeout 600 s)." -f $SqlServer, $DatabaseName)
$sqlWatch = [System.Diagnostics.Stopwatch]::StartNew()
$conn.Open()
$reader = $cmd.ExecuteReader()
while ($reader.Read()) {
$runtimes.Add([string]$reader['ARPDisplayName'])
}
$reader.Close()
}
finally {
$conn.Dispose()
}

Write-Host ("Inventory query returned {0} runtime names in {1:N1} s." -f $runtimes.Count, $sqlWatch.Elapsed.TotalSeconds)

if ($runtimes.Count -eq 0) {
Write-Warning "No matching .NET runtime ARPDisplayName rows returned for filter '$NameFilter'."
return
}

# 2. Load ConfigurationManager module and switch to CMSite drive
if (-not (Get-Module -Name ConfigurationManager)) {
if (-not $env:SMS_ADMIN_UI_PATH) {
throw "SMS_ADMIN_UI_PATH is not set. Run from a system with the ConfigMgr console installed."
}
$psd1Path = (Split-Path $env:SMS_ADMIN_UI_PATH -Parent).TrimEnd('\') + '\ConfigurationManager.psd1'
Import-Module $psd1Path
}

$originalLocation = Get-Location
if (-not (Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction SilentlyContinue)) {
if ([string]::IsNullOrWhiteSpace($provider)) {
    throw "No SMS Provider was found. Specify the SMS Provider with -ProviderMachineName."
}
New-PSDrive -Name $SiteCode -PSProvider CMSite -Root $provider | Out-Null
}

try {
Set-Location "$($SiteCode):\"

if ([string]::IsNullOrWhiteSpace($LimitingCollectionName)) {
throw 'LimitingCollectionName is empty. Pass the exact name of the limiting device collection.'
}
$limiting = @(Get-CMDeviceCollection -Name $LimitingCollectionName -ErrorAction SilentlyContinue | Where-Object { $null -ne $_ -and [string]$_.Name -eq $LimitingCollectionName })
if ($limiting.Count -eq 0) {
throw ("Limiting collection '{0}' was not found. Pass the exact name of an existing device collection." -f $LimitingCollectionName)
}

# Ensure target console folder exists (System Center Dudes folder pattern)
$CollectionFolderPath = ConvertTo-DeviceCollectionFolderPath -Path $CollectionFolderPath
$folderRoot = "$($SiteCode):\$CollectionFolderPath"
if (-not (Test-Path -Path $folderRoot)) {
$parts = $CollectionFolderPath -split '\\'
$current = "$($SiteCode):\"
for ($i = 0; $i -lt $parts.Count; $i++) {
$parent = $current
$current = $current.TrimEnd("\") + "\" + $parts[$i]
if (-not (Test-Path -Path $current)) {
if ($PSCmdlet.ShouldProcess($current, 'Create console folder')) {
New-Item -Path $parent -Name $parts[$i] | Out-Null
}
}

}
}

$schedule = New-CMSchedule -RecurInterval Days -RecurCount $RefreshDays

foreach ($arpName in $runtimes) {
$collectionName = $arpName
$escapedArpName = $arpName.Replace('"', '\"')

$wqlQuery = @"
select
SMS_R_SYSTEM.ResourceID,SMS_R_SYSTEM.ResourceType,SMS_R_SYSTEM.Name,SMS_R_SYSTEM.SMSUniqueIdentifier,SMS_R_SYSTEM.ResourceDomainORWorkgroup,SMS_R_SYSTEM.Client
from SMS_R_System inner join SMS_G_System_INSTALLED_SOFTWARE on
SMS_G_System_INSTALLED_SOFTWARE.ResourceID = SMS_R_System.ResourceId where
SMS_G_System_INSTALLED_SOFTWARE.ARPDisplayName = "$escapedArpName"
"@

$existing = @(Get-CMDeviceCollection -Name $collectionName -ErrorAction SilentlyContinue | Where-Object { $null -ne $_ -and [string]$_.Name -eq $collectionName })
if ($existing.Count -eq 0) {
if ($PSCmdlet.ShouldProcess($collectionName, 'Create CM device collection and WQL rule')) {
try {
$col = New-CMDeviceCollection `
-Name $collectionName `
-LimitingCollectionName $LimitingCollectionName `
-RefreshType Periodic `
-RefreshSchedule $schedule `
-Comment "Auto-generated inventory collection for $arpName"

Add-CMDeviceCollectionQueryMembershipRule `
-CollectionName $collectionName `
-RuleName $arpName `
-QueryExpression $wqlQuery

if (Test-Path -Path $folderRoot) {
Move-CMObject -FolderPath $folderRoot -InputObject $col | Out-Null
}
$created++
}
catch {
$failed++
Write-Warning "Failed to create collection '$collectionName': $($_.Exception.Message)"
}
}
else {
$declined++
}
}
else {
$skipped++
Write-Verbose "Collection already exists, skipping creation: $collectionName"
}
}
}
finally {
Set-Location $originalLocation
}

Write-Host ("Collections: {0} created, {1} already existed, {2} not confirmed, {3} failed (of {4} runtime names)" -f $created, $skipped, $declined, $failed, $runtimes.Count)
