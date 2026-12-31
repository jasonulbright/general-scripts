#Requires -Version 5.1
<#
.SYNOPSIS
    Proof of concept: a WPF window that discovers installed software and creates device collections.

.DESCRIPTION
    Discovers ARP display names from the ConfigMgr site database, the same inventory view
    Step 1 of DotNetCleanup uses. Checked rows become collections, either one collection
    per app across all discovered versions, or one collection per version with EQ, LT or GT.

    LT and GT rules list the discovered ARP display names whose versions satisfy the
    comparison as numbers. They do not compare versions as strings.

.EXAMPLE
    .\Start-CollectionCreatorGui.ps1
#>
[CmdletBinding()]
param(
    [string]$InitialSessionSiteCode = '',
    [string]$InitialSessionProvider = ''
)

Set-StrictMode -Version Latest

function Add-CreatorLogFile {
    param([string]$Path, $Lock, [string]$Line)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    try {
        [System.Threading.Monitor]::Enter($Lock)
        try {
            [System.IO.File]::AppendAllText($Path, $Line + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false)))
        }
        finally {
            [System.Threading.Monitor]::Exit($Lock)
        }
    }
    catch {
        Write-Verbose $_.Exception.Message
    }
}

function Write-CreatorLog {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Message,
        [switch]$Stage
    )
    $context = Get-Variable -Name creatorContext -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    if ($null -eq $context) {
        Write-Verbose $Message
        return
    }
    $lock = $context.LogLock
    [System.Threading.Monitor]::Enter($lock)
    try {
        $elapsed = $context.Watch.Elapsed.TotalSeconds
        if ($Stage) {
            $context.Step = $Message
            $context.StepStarted = $elapsed
            $context.StepNumber = [int]$context.StepNumber + 1
        }
        $line = '[{0}] [+{1} s] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $elapsed.ToString('0.0', [System.Globalization.CultureInfo]::InvariantCulture), $Message
        if ([bool]$context.Cancelled) { $line += ' [cancelled run]' }
        Add-CreatorLogFile -Path ([string]$context.LogPath) -Lock $lock -Line $line
        [void]$context.Log.Add($line)
    }
    finally {
        [System.Threading.Monitor]::Exit($lock)
    }
}

function Write-CreatorDiscoveryFailure {
    param([Parameter(Mandatory)][string]$Message)
    Write-CreatorLog -Message ('WARNING: ' + $Message)
}

function Receive-CreatorLog {
    param([Parameter(Mandatory)]$Work)
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $state = $Work.State
    $lock = $state.LogLock
    [System.Threading.Monitor]::Enter($lock)
    try {
        while ([int]$Work.LogIndex -lt $state.Log.Count) {
            $lines.Add([string]$state.Log[[int]$Work.LogIndex])
            $Work.LogIndex = [int]$Work.LogIndex + 1
        }
    }
    finally {
        [System.Threading.Monitor]::Exit($lock)
    }
    return $lines.ToArray()
}

function Get-CreatorJobValue {
    param([Parameter(Mandatory)][hashtable]$Job, [Parameter(Mandatory)][string]$Key)
    if ($Job.ContainsKey($Key) -and $null -ne $Job[$Key]) { return ([string]$Job[$Key]).Trim() }
    return ''
}

function Get-CreatorExceptionMessage {
    param($Exception)
    if ($null -eq $Exception) { return '' }
    $messages = New-Object 'System.Collections.Generic.List[string]'
    $current = $Exception
    while ($null -ne $current) {
        if (-not [string]::IsNullOrWhiteSpace([string]$current.Message) -and -not $messages.Contains([string]$current.Message)) {
            $messages.Add([string]$current.Message)
        }
        $current = $current.InnerException
    }
    return ($messages.ToArray() -join ' ')
}

function Test-CreatorInvalidColumn {
    param($Exception)
    $current = $Exception
    while ($null -ne $current) {
        $number = $current.PSObject.Properties['Number']
        if ($null -ne $number -and [int]$number.Value -eq 207) { return $true }
        if ([string]$current.Message -match 'Invalid column name') { return $true }
        $current = $current.InnerException
    }
    return $false
}

function Get-CreatorConnectionString {
    param(
        [Parameter(Mandatory)][string]$SqlServer,
        [Parameter(Mandatory)][string]$DatabaseName
    )
    $builder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $builder['Data Source'] = $SqlServer
    $builder['Initial Catalog'] = $DatabaseName
    $builder['Integrated Security'] = $true
    $builder['TrustServerCertificate'] = $true
    $builder['Connect Timeout'] = 15
    return $builder.ConnectionString
}

function Open-CreatorSqlConnection {
    param(
        [Parameter(Mandatory)][string]$SqlServer,
        [Parameter(Mandatory)][string]$DatabaseName
    )
    Write-CreatorLog -Stage -Message ('Opening SQL connection to {0}, database {1} (connect timeout 15 s).' -f $SqlServer, $DatabaseName)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $conn = New-CreatorSqlConnection -SqlServer $SqlServer -DatabaseName $DatabaseName
    try {
        $conn.Open()
        Write-CreatorLog ('SQL connection opened in {0:N1} s.' -f $watch.Elapsed.TotalSeconds)
        return $conn
    }
    catch {
        Write-CreatorLog ('SQL connection failed after {0:N1} s: {1}' -f $watch.Elapsed.TotalSeconds, (Get-CreatorExceptionMessage -Exception $_.Exception))
        $conn.Dispose()
        throw
    }
}

function New-CreatorSqlConnection {
    param(
        [Parameter(Mandatory)][string]$SqlServer,
        [Parameter(Mandatory)][string]$DatabaseName
    )
    return [System.Data.SqlClient.SqlConnection]::new((Get-CreatorConnectionString -SqlServer $SqlServer -DatabaseName $DatabaseName))
}

function New-CreatorSqlCommand {
    param(
        [Parameter(Mandatory)]$Connection,
        [Parameter(Mandatory)][string]$Query,
        [System.Collections.IDictionary]$Parameters
    )
    $cmd = $Connection.CreateCommand()
    $cmd.CommandTimeout = 600
    $cmd.CommandText = $Query
    if ($null -ne $Parameters) {
        foreach ($key in $Parameters.Keys) {
            $value = [string]$Parameters[$key]
            $size = 256
            if ($value.Length -gt $size) { $size = $value.Length }
            $param = $cmd.Parameters.Add([string]$key, [System.Data.SqlDbType]::NVarChar, $size)
            $param.Value = $value
        }
    }
    return $cmd
}

function Invoke-CreatorCollectionQuery {
    param(
        [Parameter(Mandatory)]$Connection,
        [Parameter(Mandatory)][string[]]$Names
    )
    if ($Names.Count -eq 0) { throw 'A collection query must name at least one collection.' }
    $list = New-Object 'System.Collections.Generic.List[string]'
    $parameters = [ordered]@{}
    $keys = New-Object 'System.Collections.Generic.List[string]'
    for ($i = 0; $i -lt $Names.Count; $i++) {
        $key = '@n{0}' -f $i
        if ([string]::IsNullOrEmpty($Names[$i])) { throw 'A collection query cannot use an empty collection name.' }
        $parameters[$key] = [string]$Names[$i]
        $keys.Add($key)
    }
    # v_Collection.Name is documented on Microsoft Learn. Only the named collections are read.
    $query = 'SELECT Name FROM v_Collection WHERE Name IN ({0});' -f ($keys.ToArray() -join ', ')

    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $cmd = $null
    $reader = $null
    Write-CreatorLog -Stage -Message ('Checking {0} named collection(s) in SQL (command timeout 600 s).' -f $Names.Count)
    try {
        $cmd = New-CreatorSqlCommand -Connection $Connection -Query $query -Parameters $parameters
        $reader = $cmd.ExecuteReader()
        while ($reader.Read()) {
            if (-not ($reader['Name'] -is [System.DBNull])) {
                $list.Add([string]$reader['Name'])
            }
        }
        Write-CreatorLog ('Named collection query returned {0} rows in {1:N1} s.' -f $list.Count, $watch.Elapsed.TotalSeconds)
        return $list.ToArray()
    }
    catch {
        Write-CreatorLog ('Named collection query failed after {0:N1} s: {1}' -f $watch.Elapsed.TotalSeconds, (Get-CreatorExceptionMessage -Exception $_.Exception))
        throw
    }
    finally {
        if ($null -ne $reader) { $reader.Close() }
        if ($null -ne $cmd) { $cmd.Dispose() }
    }
}

function Get-CreatorExistingCollection {
    param(
        [Parameter(Mandatory)][string]$SqlServer,
        [Parameter(Mandatory)][string]$DatabaseName,
        [AllowEmptyCollection()][AllowNull()][string[]]$Names
    )
    $existing = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([System.StringComparer]::OrdinalIgnoreCase)
    $unique = @($Names | Where-Object { -not [string]::IsNullOrEmpty($_) } | Select-Object -Unique)
    if ($unique.Count -eq 0) { return ,$existing }
    $conn = Open-CreatorSqlConnection -SqlServer $SqlServer -DatabaseName $DatabaseName
    try {
        # SQL Server allows at most 2100 parameters in one command.
        for ($start = 0; $start -lt $unique.Count; $start += 500) {
            $end = [Math]::Min($start + 500, $unique.Count) - 1
            [string[]]$batch = $unique[$start..$end]
            foreach ($name in @(Invoke-CreatorCollectionQuery -Connection $conn -Names $batch)) {
                [void]$existing.Add([string]$name)
            }
        }
    }
    finally {
        $conn.Dispose()
    }
    return ,$existing
}

function ConvertTo-WqlLiteral {
    param([AllowEmptyString()][string]$Value)
    if ($null -eq $Value) { return '' }
    return $Value.Replace('\', '\\').Replace('"', '\"')
}

function Split-ArpDisplayName {
    param(
        [Parameter(Mandatory)][string]$Name,
        [AllowEmptyString()][string]$ProductVersion = ''
    )

    $versionText = ''
    $match = [regex]::Match($Name, '(?<!\d)(\d+\.\d+(?:\.\d+){0,2})(?!\d)')
    if ($match.Success) {
        $versionText = $match.Groups[1].Value
    }
    elseif (-not [string]::IsNullOrWhiteSpace($ProductVersion)) {
        $versionText = $ProductVersion.Trim()
    }

    $bitness = ''
    $bitMatch = [regex]::Match($Name, '\((x64|x86|arm64)\)', 'IgnoreCase')
    if ($bitMatch.Success) { $bitness = $bitMatch.Groups[1].Value.ToLowerInvariant() }

    $app = $Name
    if ($versionText) {
        $app = [regex]::Replace($app, [regex]::Escape($versionText), ' ')
    }
    $app = [regex]::Replace($app, '\s*\((x64|x86|arm64)\)\s*', ' ', 'IgnoreCase')
    $app = [regex]::Replace($app, '\s*-\s*$', '')
    $app = [regex]::Replace($app, '^\s*-\s*', '')
    $app = [regex]::Replace($app, '\s{2,}', ' ').Trim().Trim('-').Trim()
    if ([string]::IsNullOrWhiteSpace($app)) { $app = $Name }

    $parsed = $null
    if ($versionText -and -not [version]::TryParse($versionText, [ref]$parsed)) {
        $parsed = $null
    }

    return [pscustomobject]@{
        AppName       = $app
        Version       = $versionText
        ParsedVersion = $parsed
        Bitness       = $bitness
    }
}

function Get-AppGroupKey {
    param([Parameter(Mandatory)]$Row)
    return ('{0}|{1}' -f $Row.AppName, $Row.Bitness)
}

function Format-BitnessSuffix {
    param([AllowEmptyString()][string]$Bitness)
    if ([string]::IsNullOrWhiteSpace($Bitness)) { return '' }
    return (' ({0})' -f $Bitness)
}

function Get-CollectionPlanName {
    param(
        [Parameter(Mandatory)][string]$AppName,
        [AllowEmptyString()][string]$Bitness,
        [Parameter(Mandatory)][ValidateSet('All', 'EQ', 'LT', 'GT')][string]$Comparison,
        [AllowEmptyString()][string]$Version = ''
    )
    $suffix = Format-BitnessSuffix -Bitness $Bitness
    if ($Comparison -eq 'All') {
        return ('{0}{1}' -f $AppName, $suffix)
    }
    return ('{0} - {1} {2}{3}' -f $AppName, $Comparison, $Version, $suffix)
}

function Test-VersionComparison {
    param(
        [AllowNull()]$Candidate,
        [AllowNull()]$Target,
        [Parameter(Mandatory)][ValidateSet('EQ', 'LT', 'GT')][string]$Comparison
    )
    if ($null -eq $Candidate -or $null -eq $Target) { return $false }
    switch ($Comparison) {
        'EQ' { return ($Candidate -eq $Target) }
        'LT' { return ($Candidate -lt $Target) }
        'GT' { return ($Candidate -gt $Target) }
    }
    return $false
}

function Get-MatchingDiscoveredRows {
    param(
        [Parameter(Mandatory)]$Discovered,
        [Parameter(Mandatory)]$Seed,
        [Parameter(Mandatory)][ValidateSet('All', 'EQ', 'LT', 'GT')][string]$Comparison
    )
    $key = Get-AppGroupKey -Row $Seed
    $same = @($Discovered | Where-Object { (Get-AppGroupKey -Row $_) -eq $key })
    if ($Comparison -eq 'All') { return $same }
    return @($same | Where-Object {
            Test-VersionComparison -Candidate $_.ParsedVersion -Target $Seed.ParsedVersion -Comparison $Comparison
        })
}

function New-InstalledSoftwareWql {
    param([Parameter(Mandatory)][string[]]$ArpDisplayNames)

    $names = @($ArpDisplayNames | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
    if ($names.Count -eq 0) { throw 'The query needs at least one ARP display name.' }

    $select = @'
select
SMS_R_SYSTEM.ResourceID,SMS_R_SYSTEM.ResourceType,SMS_R_SYSTEM.Name,SMS_R_SYSTEM.SMSUniqueIdentifier,SMS_R_SYSTEM.ResourceDomainORWorkgroup,SMS_R_SYSTEM.Client
from SMS_R_System inner join SMS_G_System_INSTALLED_SOFTWARE on
SMS_G_System_INSTALLED_SOFTWARE.ResourceID = SMS_R_System.ResourceId where
'@

    if ($names.Count -eq 1) {
        $clause = 'SMS_G_System_INSTALLED_SOFTWARE.ARPDisplayName = "{0}"' -f (ConvertTo-WqlLiteral -Value $names[0])
    }
    else {
        $quoted = @($names | ForEach-Object { '"{0}"' -f (ConvertTo-WqlLiteral -Value $_) })
        $clause = 'SMS_G_System_INSTALLED_SOFTWARE.ARPDisplayName in ({0})' -f ($quoted -join ',')
    }
    return ($select + $clause)
}

function New-CollectionPlan {
    param(
        [Parameter(Mandatory)]$Discovered,
        [Parameter(Mandatory)]$Selected,
        [Parameter(Mandatory)][ValidateSet('All', 'PerVersion')][string]$Mode,
        [ValidateSet('EQ', 'LT', 'GT')][string]$Comparison = 'EQ'
    )

    $plans = New-Object 'System.Collections.Generic.List[object]'
    $seen = @{}

    foreach ($row in @($Selected)) {
        if ($Mode -eq 'All') {
            $op = 'All'
            $key = 'All|' + (Get-AppGroupKey -Row $row)
        }
        else {
            $op = $Comparison
            $key = '{0}|{1}|{2}' -f $op, (Get-AppGroupKey -Row $row), $row.Version
        }
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true

        $name = Get-CollectionPlanName -AppName $row.AppName -Bitness $row.Bitness -Comparison $op -Version $row.Version
        $problem = ''
        $members = @()
        if ($op -ne 'All' -and $null -eq $row.ParsedVersion) {
            $problem = 'No version could be read for this row.'
        }
        else {
            $members = @(Get-MatchingDiscoveredRows -Discovered $Discovered -Seed $row -Comparison $op)
        }

        $arpNames = @($members | ForEach-Object { $_.ArpDisplayName } | Select-Object -Unique)
        $versions = @($members | ForEach-Object { $_.Version } | Where-Object { $_ } | Select-Object -Unique)
        $wql = ''
        if (-not $problem -and $arpNames.Count -eq 0) {
            $problem = 'No discovered version satisfies this comparison.'
        }
        elseif (-not $problem) {
            $wql = New-InstalledSoftwareWql -ArpDisplayNames $arpNames
        }

        $plans.Add([pscustomobject]@{
                Name         = $name
                Comparison   = $op
                AppName      = $row.AppName
                Bitness      = $row.Bitness
                Version      = $row.Version
                ArpNames     = $arpNames
                VersionList  = ($versions -join ', ')
                Wql          = $wql
                Problem      = $problem
                Status       = $(if ($problem) { 'Cannot create' } else { 'Planned' })
                Exists       = $false
            })
    }
    return $plans.ToArray()
}

function ConvertTo-RemovalRule {
    param([Parameter(Mandatory)]$Row)

    $rule = [ordered]@{}
    $versionOk = $false
    if ($Row.Version -match '\A[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?\z') {
        $parsed = $null
        $versionOk = [version]::TryParse([string]$Row.Version, [ref]$parsed)
    }
    if ($versionOk) {
        $rule['version'] = [string]$Row.Version
    }
    elseif ($null -ne $Row.ParsedVersion) {
        $rule['major'] = [int]$Row.ParsedVersion.Major
    }
    if ($Row.Bitness -in @('x64', 'x86')) {
        $rule['bitness'] = [string]$Row.Bitness
    }
    if ($rule.Count -eq 0) { return $null }
    return [pscustomobject]$rule
}

function ConvertTo-RemovalJson {
    param([Parameter(Mandatory)]$Rows)

    $include = New-Object 'System.Collections.Generic.List[object]'
    $skipped = New-Object 'System.Collections.Generic.List[string]'
    $seen = @{}
    foreach ($row in @($Rows)) {
        $rule = ConvertTo-RemovalRule -Row $row
        if ($null -eq $rule) {
            $skipped.Add([string]$row.ArpDisplayName)
            continue
        }
        $key = ($rule | ConvertTo-Json -Compress)
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $include.Add($rule)
    }

    $payload = [ordered]@{
        include = @($include.ToArray())
        exclude = @()
    }
    $json = $payload | ConvertTo-Json -Depth 4
    if ($include.Count -eq 1 -and $json -match '"include"\s*:\s*\{') {
        $json = [regex]::Replace($json, '("include"\s*:\s*)(\{.*?\})', '1[2]', 1)
    }
    if ($include.Count -eq 0) {
        $json = [regex]::Replace($json, '("include"\s*:\s*)\[\s*\]', '1[]')
    }
    return [pscustomobject]@{
        Json    = $json
        Count   = $include.Count
        Skipped = $skipped.ToArray()
    }
}

function Get-DeploymentApplicationName {
    param(
        [Parameter(Mandatory)][string]$AppName,
        [AllowEmptyString()][string]$Version,
        [AllowEmptyString()][string]$Bitness,
        [AllowEmptyString()][string]$Pattern = ''
    )
    if (-not [string]::IsNullOrWhiteSpace($Pattern)) {
        return $Pattern.Replace('{App}', $AppName).Replace('{Version}', $Version).Replace('{Bitness}', $Bitness)
    }
    if ($AppName -eq 'Microsoft Windows Desktop Runtime' -and $Bitness) {
        return ('Microsoft Windows Desktop Runtime - {0} ({1})' -f $Version, $Bitness)
    }
    if ($Version) { return ('{0} {1}' -f $AppName, $Version) }
    return $AppName
}

function Get-DiscoverySql {
    param([switch]$IncludeProductVersion)
    if ($IncludeProductVersion) {
        return @'
SELECT
sw.ARPDisplayName0 AS ARPDisplayName,
sw.ProductVersion0 AS ProductVersion,
COUNT(DISTINCT sw.ResourceID) AS DeviceCount
FROM v_GS_INSTALLED_SOFTWARE sw
WHERE sw.ARPDisplayName0 LIKE @NameFilter
AND sw.ARPDisplayName0 IS NOT NULL
AND sw.ARPDisplayName0 <> ''
GROUP BY sw.ARPDisplayName0, sw.ProductVersion0
ORDER BY sw.ARPDisplayName0;
'@
    }
    return @'
SELECT
sw.ARPDisplayName0 AS ARPDisplayName,
COUNT(DISTINCT sw.ResourceID) AS DeviceCount
FROM v_GS_INSTALLED_SOFTWARE sw
WHERE sw.ARPDisplayName0 LIKE @NameFilter
AND sw.ARPDisplayName0 IS NOT NULL
AND sw.ARPDisplayName0 <> ''
GROUP BY sw.ARPDisplayName0
ORDER BY sw.ARPDisplayName0;
'@
}

function Read-DiscoveredSoftware {
    param(
        [Parameter(Mandatory)][string]$SqlServer,
        [Parameter(Mandatory)][string]$DatabaseName,
        [Parameter(Mandatory)][string]$NameFilter,
        $Connection
    )

    $rows = New-Object 'System.Collections.Generic.List[object]'
    $includeVersion = $true
    $ownsConnection = $null -eq $Connection
    $conn = $Connection
    $cmd = $null
    $reader = $null
    try {
        if ($ownsConnection) {
            $conn = Open-CreatorSqlConnection -SqlServer $SqlServer -DatabaseName $DatabaseName
        }
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        Write-CreatorLog -Stage -Message ("Starting software query with ProductVersion0, name filter '{0}' (command timeout 600 s)." -f $NameFilter)
        try {
            $cmd = New-CreatorSqlCommand -Connection $conn -Query (Get-DiscoverySql -IncludeProductVersion) -Parameters @{ '@NameFilter' = $NameFilter }
            $reader = $cmd.ExecuteReader()
        }
        catch {
            $failure = $_.Exception
            Write-CreatorLog ('Software query with ProductVersion0 failed after {0:N1} s: {1}' -f $watch.Elapsed.TotalSeconds, (Get-CreatorExceptionMessage -Exception $failure))
            if (-not (Test-CreatorInvalidColumn -Exception $failure)) { throw }
            $includeVersion = $false
            if ($null -ne $reader) { $reader.Close(); $reader = $null }
            if ($null -ne $cmd) { $cmd.Dispose(); $cmd = $null }
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            Write-CreatorLog -Stage -Message ("Starting fallback software query without ProductVersion0, name filter '{0}' (command timeout 600 s)." -f $NameFilter)
            $cmd = New-CreatorSqlCommand -Connection $conn -Query (Get-DiscoverySql) -Parameters @{ '@NameFilter' = $NameFilter }
            $reader = $cmd.ExecuteReader()
        }
        Write-CreatorLog ('SQL Server returned the first results after {0:N1} s. Reading rows.' -f $watch.Elapsed.TotalSeconds)
        while ($reader.Read()) {
            $arp = [string]$reader['ARPDisplayName']
            $productVersion = ''
            if ($includeVersion -and -not ($reader['ProductVersion'] -is [System.DBNull])) {
                $productVersion = [string]$reader['ProductVersion']
            }
            $parts = Split-ArpDisplayName -Name $arp -ProductVersion $productVersion
            $rows.Add([pscustomobject]@{
                    Selected       = $false
                    ArpDisplayName = $arp
                    AppName        = $parts.AppName
                    Version        = $parts.Version
                    ParsedVersion  = $parts.ParsedVersion
                    Bitness        = $parts.Bitness
                    DeviceCount    = [int]$reader['DeviceCount']
                })
            if (($rows.Count % 1000) -eq 0) {
                Write-CreatorLog -Stage -Message ('Read {0} software rows.' -f $rows.Count)
            }
        }
        Write-CreatorLog ('Software query finished: {0} rows read in {1:N1} s.' -f $rows.Count, $watch.Elapsed.TotalSeconds)
    }
    finally {
        if ($null -ne $reader) { $reader.Close() }
        if ($null -ne $cmd) { $cmd.Dispose() }
        if ($ownsConnection -and $null -ne $conn) { $conn.Dispose() }
    }
    return $rows.ToArray()
}

function Import-CmModule {
    if (Get-Module -Name ConfigurationManager) {
        Write-CreatorLog 'Configuration Manager module is already loaded.'
        return
    }
    if (-not $env:SMS_ADMIN_UI_PATH) {
        throw 'SMS_ADMIN_UI_PATH is not set. Run from a system with the ConfigMgr console installed.'
    }
    $psd1Path = (Split-Path $env:SMS_ADMIN_UI_PATH -Parent).TrimEnd('\') + '\ConfigurationManager.psd1'
    Write-CreatorLog -Stage -Message ('Importing Configuration Manager module from {0}.' -f $psd1Path)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    Import-Module $psd1Path -ErrorAction Stop
    Write-CreatorLog ('Configuration Manager module imported in {0:N1} s.' -f $watch.Elapsed.TotalSeconds)
}

function Connect-CmDrive {
    param(
        [Parameter(Mandatory)][string]$SiteCode,
        [AllowEmptyString()][AllowNull()][string]$Provider
    )
    Import-CmModule
    if (-not (Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction SilentlyContinue)) {
        if ([string]::IsNullOrWhiteSpace($Provider)) {
            $Provider = [string](Get-DiscoveredProvider -ProviderMachineName '' -SqlServer '')
        }
        if ([string]::IsNullOrWhiteSpace($Provider)) {
            throw 'No SMS Provider was found. Type the SMS Provider server name in the Provider field and try again.'
        }
        New-PSDrive -Name $SiteCode -PSProvider CMSite -Root $Provider -Scope Global -ErrorAction Stop | Out-Null
    }
    $drive = Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction Stop
    Write-CreatorLog -Stage -Message ('Connecting to ConfigMgr site {0} through {1}.' -f $SiteCode, (Get-DriveRoot -Drive $drive))
    Set-Location -Path "$($SiteCode):\" -ErrorAction Stop
    Write-CreatorLog ('Connected to ConfigMgr site {0}.' -f $SiteCode)
}

function Test-CmCollectionExists {
    param([Parameter(Mandatory)][string]$Name)
    $found = @(Get-CMDeviceCollection -Name $Name -ErrorAction SilentlyContinue | Where-Object { $null -ne $_ -and [string]$_.Name -eq $Name })
    return ($found.Count -gt 0)
}

function New-CmConsoleFolder {
    param(
        [Parameter(Mandatory)][string]$SiteCode,
        [Parameter(Mandatory)][AllowEmptyString()][string]$CollectionFolderPath,
        [switch]$DryRun
    )
    $subPath = ConvertTo-DeviceCollectionSubPath -Path $CollectionFolderPath
    if ([string]::IsNullOrWhiteSpace($subPath)) { return "$($SiteCode):\DeviceCollection" }
    $CollectionFolderPath = "DeviceCollection\$subPath"
    $folderRoot = "$($SiteCode):\DeviceCollection\$subPath"
    if (-not (Test-Path -Path $folderRoot)) {
        $parts = $CollectionFolderPath -split '\\'
        $current = "$($SiteCode):\"
        for ($i = 0; $i -lt $parts.Count; $i++) {
            $parent = $current
            $current = $current.TrimEnd("\") + "\" + $parts[$i]
            if (-not (Test-Path -Path $current)) {
                if (-not $DryRun) {
                    New-Item -Path $parent -Name $parts[$i] | Out-Null
                }
            }
        }
    }
    return $folderRoot
}

function Write-CreatorActionLog {
    param([Parameter(Mandatory)]$Log, [Parameter(Mandatory)][AllowEmptyString()][string]$Message)
    $context = Get-Variable -Name creatorContext -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    if ($null -ne $context) { Write-CreatorLog -Stage -Message $Message }
    else { $Log.Add($Message) }
}

function New-PlannedCollections {
    param(
        [Parameter(Mandatory)]$Plans,
        [Parameter(Mandatory)][string]$SiteCode,
        [Parameter(Mandatory)][string]$LimitingCollectionName,
        [Parameter(Mandatory)][string]$CollectionFolderPath,
        [Parameter(Mandatory)][int]$RefreshDays,
        [switch]$DryRun
    )

    $log = New-Object 'System.Collections.Generic.List[string]'
    $folderRoot = New-CmConsoleFolder -SiteCode $SiteCode -CollectionFolderPath $CollectionFolderPath -DryRun:$DryRun
    $schedule = $null
    if (-not $DryRun) {
        $schedule = New-CMSchedule -RecurInterval Days -RecurCount $RefreshDays
    }

    foreach ($plan in @($Plans)) {
        try {
            if ($plan.Problem) {
                $plan.Status = 'Cannot create'
                Write-CreatorActionLog -Log $log -Message (('Skipped {0}: {1}' -f $plan.Name, $plan.Problem))
                continue
            }
            $exists = Test-CmCollectionExists -Name $plan.Name
            $plan.Exists = $exists
            if ($exists) {
                $plan.Status = 'Already exists'
                Write-CreatorActionLog -Log $log -Message (('Already exists, skipped: {0}' -f $plan.Name))
                continue
            }
            if ($DryRun) {
                $plan.Status = 'WhatIf'
                Write-CreatorActionLog -Log $log -Message (('What if: Performing the operation "Create device collection" on target "{0}".' -f $plan.Name))
                continue
            }
            $col = New-CMDeviceCollection -Name $plan.Name -LimitingCollectionName $LimitingCollectionName -RefreshType Periodic -RefreshSchedule $schedule -Comment ('Created by Collection creator for {0}' -f $plan.Name) -ErrorAction Stop
            Add-CMDeviceCollectionQueryMembershipRule -CollectionName $plan.Name -RuleName $plan.Name -QueryExpression $plan.Wql -ErrorAction Stop
            if ($CollectionFolderPath -and (Test-Path -Path $folderRoot)) {
                Move-CMObject -FolderPath $folderRoot -InputObject $col -ErrorAction Stop | Out-Null
            }
            $plan.Status = 'Created'
            Write-CreatorActionLog -Log $log -Message (('Created: {0}' -f $plan.Name))
        }
        catch {
            $plan.Status = 'Failed'
            Write-CreatorActionLog -Log $log -Message (('Failed {0}: {1}' -f $plan.Name, $_.Exception.Message))
        }
    }
    return [pscustomobject]@{ Plans = @($Plans); Log = $log.ToArray() }
}

function Update-PlannedCollectionRules {
    param(
        [Parameter(Mandatory)]$Plans,
        [switch]$DryRun
    )
    $log = New-Object 'System.Collections.Generic.List[string]'
    foreach ($plan in @($Plans)) {
        try {
            if ($plan.Problem) {
                $plan.Status = 'Cannot create'
                Write-CreatorActionLog -Log $log -Message (('Skipped {0}: {1}' -f $plan.Name, $plan.Problem))
                continue
            }
            if (-not (Test-CmCollectionExists -Name $plan.Name)) {
                $plan.Status = 'Missing'
                Write-CreatorActionLog -Log $log -Message (('No existing collection to refresh: {0}' -f $plan.Name))
                continue
            }
            $plan.Exists = $true
            if ($DryRun) {
                $plan.Status = 'WhatIf'
                Write-CreatorActionLog -Log $log -Message (('What if: Performing the operation "Refresh query rule" on target "{0}".' -f $plan.Name))
                continue
            }
            $rules = @(Get-CMDeviceCollectionQueryMembershipRule -CollectionName $plan.Name -ErrorAction Stop | Where-Object { $null -ne $_ })
            foreach ($rule in $rules) {
                Remove-CMDeviceCollectionQueryMembershipRule -CollectionName $plan.Name -RuleName ([string]$rule.RuleName) -Force -ErrorAction Stop
            }
            Add-CMDeviceCollectionQueryMembershipRule -CollectionName $plan.Name -RuleName $plan.Name -QueryExpression $plan.Wql -ErrorAction Stop
            $plan.Status = 'Rule refreshed'
            Write-CreatorActionLog -Log $log -Message (('Refreshed query rule: {0}' -f $plan.Name))
        }
        catch {
            $plan.Status = 'Failed'
            Write-CreatorActionLog -Log $log -Message (('Failed to refresh {0}: {1}' -f $plan.Name, $_.Exception.Message))
        }
    }
    return [pscustomobject]@{ Plans = @($Plans); Log = $log.ToArray() }
}

function Find-CmApplicationByName {
    param([Parameter(Mandatory)][string]$Name)
    return @(Get-CMApplication -Name $Name -DisableWildcardHandling -ErrorAction SilentlyContinue | Where-Object { $null -ne $_ })
}

function Test-CmApplicationDeploymentExists {
    param(
        [Parameter(Mandatory)][string]$ApplicationName,
        [Parameter(Mandatory)][string]$CollectionName
    )
    $found = @(Get-CMApplicationDeployment -Name $ApplicationName -CollectionName $CollectionName -DisableWildcardHandling -ErrorAction Stop | Where-Object { $null -ne $_ })
    return ($found.Count -gt 0)
}

function New-RequiredInstallDeployment {
    param(
        [Parameter(Mandatory)][string]$ApplicationName,
        [Parameter(Mandatory)][string]$CollectionName,
        [Parameter(Mandatory)][datetime]$Deadline,
        [switch]$DryRun
    )
    if (Test-CmApplicationDeploymentExists -ApplicationName $ApplicationName -CollectionName $CollectionName) {
        return ('Deployment already exists, skipped: {0} -> {1}' -f $ApplicationName, $CollectionName)
    }
    if ($DryRun) {
        return ('What if: Performing the operation "Deploy {0} as Required install, deadline {2}" on target "{1}".' -f $ApplicationName, $CollectionName, $Deadline)
    }
    $now = Get-Date
    New-CMApplicationDeployment -Name $ApplicationName -CollectionName $CollectionName -DeployAction Install -DeployPurpose Required -AvailableDateTime $now -DeadlineDateTime $Deadline -TimeBaseOn LocalTime -ErrorAction Stop | Out-Null
    return ('Created Required install deployment: {0} -> {1}' -f $ApplicationName, $CollectionName)
}

function Get-FileSystemPath {
    param([Parameter(Mandatory)][string]$Path)
    if ($Path -like 'Microsoft.PowerShell.Core\FileSystem::*') { return $Path }
    return ('Microsoft.PowerShell.Core\FileSystem::' + $Path)
}

function ConvertTo-DeviceCollectionSubPath {
    param([AllowEmptyString()][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    $normalized = $Path.Trim().Replace('/', '\')
    $normalized = [regex]::Replace($normalized, '^[A-Za-z0-9]{3}:\\', '')
    $parts = @($normalized -split '\\' | Where-Object { $_ -ne '' })
    if ($parts.Count -eq 0) { return '' }
    if ($parts[0] -in @('DeviceCollection', 'Device Collections', 'DeviceCollections', 'Device Collection')) {
        if ($parts.Count -eq 1) { return '' }
        $parts = @($parts[1..($parts.Count - 1)])
    }
    return ($parts -join '\')
}

function ConvertTo-DeviceCollectionFolderPath {
    param([AllowEmptyString()][string]$Path)
    $subPath = ConvertTo-DeviceCollectionSubPath -Path $Path
    if ([string]::IsNullOrWhiteSpace($subPath)) { return '' }
    return ('DeviceCollection\' + $subPath)
}

function Get-CmSiteDrives {
    return @(Get-PSDrive -PSProvider CMSite -ErrorAction SilentlyContinue | Where-Object { $null -ne $_ })
}

function Write-ProviderDiscovery {
    param(
        [Parameter(Mandatory)][string]$Message,
        [switch]$Stage
    )
    $context = Get-Variable -Name creatorContext -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    if ($null -eq $context) {
        Write-Verbose $Message
        return
    }
    Write-CreatorLog -Message $Message -Stage:$Stage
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
    if (Get-Command -Name Import-CmModule -ErrorAction SilentlyContinue) {
        Import-CmModule
    }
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
    Write-ProviderDiscovery 'No SMS Provider was found. Type the SMS Provider server name in the Provider field. WMI discovery will be skipped until a provider is available.'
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
            Write-CreatorDiscoveryFailure ("Site code lookup on {0} failed: {1}" -f $ProviderMachineName, $_.Exception.Message)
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
            Write-CreatorDiscoveryFailure ("Get-CMSiteRole did not return the SQL Server: {0}" -f $_.Exception.Message)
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
            Write-CreatorDiscoveryFailure ("Site definition lookup on {0} failed: {1}" -f $ProviderMachineName, $_.Exception.Message)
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

function Initialize-CreatorRowTypes {
    if (-not ('CollectionCreatorAppRow' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;

public class CollectionCreatorAppRow : INotifyPropertyChanged {
    private bool _selected;
    public bool Selected {
        get { return _selected; }
        set {
            if (_selected != value) {
                _selected = value;
                var h = PropertyChanged;
                if (h != null) h(this, new PropertyChangedEventArgs("Selected"));
            }
        }
    }
    public string ArpDisplayName { get; set; }
    public string AppName { get; set; }
    public string Version { get; set; }
    public Version ParsedVersion { get; set; }
    public string Bitness { get; set; }
    public int DeviceCount { get; set; }
    public event PropertyChangedEventHandler PropertyChanged;
}

public class CollectionCreatorPlanRow : INotifyPropertyChanged {
    private string _status;
    public string Name { get; set; }
    public string AppName { get; set; }
    public string Version { get; set; }
    public string Bitness { get; set; }
    public string Comparison { get; set; }
    public string Mode { get; set; }
    public string VersionList { get; set; }
    public string[] Versions { get; set; }
    public string[] ArpDisplayNames { get; set; }
    public string Wql { get; set; }
    public bool Exists { get; set; }
    public bool MatchingApp { get; set; }
    public string ApplicationName { get; set; }
    public string Problem { get; set; }
    public string Status {
        get { return _status; }
        set {
            if (_status != value) {
                _status = value;
                var h = PropertyChanged;
                if (h != null) h(this, new PropertyChangedEventArgs("Status"));
            }
        }
    }
    public event PropertyChangedEventHandler PropertyChanged;
}
'@
    }
}

function ConvertTo-CreatorAppRowList {
    param([AllowEmptyCollection()][object[]]$Rows)
    Initialize-CreatorRowTypes
    $list = New-Object 'System.Collections.Generic.List[CollectionCreatorAppRow]'
    foreach ($r in @($Rows)) {
        if ($null -eq $r) { continue }
        $item = New-Object CollectionCreatorAppRow
        $item.Selected = [bool]$r.Selected
        $item.ArpDisplayName = [string]$r.ArpDisplayName
        $item.AppName = [string]$r.AppName
        $item.Version = [string]$r.Version
        $item.ParsedVersion = $r.ParsedVersion
        $item.Bitness = [string]$r.Bitness
        $item.DeviceCount = [int]$r.DeviceCount
        $list.Add($item)
    }
    return , $list
}

function ConvertTo-CreatorPlanRowList {
    param([AllowEmptyCollection()][object[]]$Plans)
    Initialize-CreatorRowTypes
    $list = New-Object 'System.Collections.Generic.List[CollectionCreatorPlanRow]'
    foreach ($p in @($Plans)) {
        if ($null -eq $p) { continue }
        $item = New-Object CollectionCreatorPlanRow
        $item.Name = [string]$p.Name
        $item.AppName = [string]$p.AppName
        $item.Version = [string]$p.Version
        $item.Bitness = [string]$p.Bitness
        $item.Comparison = [string]$p.Comparison
        $item.Mode = [string]$p.Mode
        $item.VersionList = [string]$p.VersionList
        $item.Versions = if ($p.PSObject.Properties['Versions'] -and $null -ne $p.Versions) { [string[]]@($p.Versions) } else { [string[]]@() }
        $item.ArpDisplayNames = if ($p.PSObject.Properties['ArpDisplayNames'] -and $null -ne $p.ArpDisplayNames) { [string[]]@($p.ArpDisplayNames) } else { [string[]]@() }
        $item.Wql = [string]$p.Wql
        $item.Exists = [bool]$p.Exists
        $item.MatchingApp = if ($p.PSObject.Properties['MatchingApp']) { [bool]$p.MatchingApp } else { $false }
        $item.ApplicationName = if ($p.PSObject.Properties['ApplicationName'] -and $null -ne $p.ApplicationName) { [string]$p.ApplicationName } else { '' }
        $item.Problem = if ($p.PSObject.Properties['Problem'] -and $null -ne $p.Problem) { [string]$p.Problem } else { '' }
        $item.Status = [string]$p.Status
        $list.Add($item)
    }
    return , $list
}

function Get-SelectAllHeaderState {
    param([AllowEmptyCollection()][object[]]$VisibleRows)
    $total = 0
    $selected = 0
    foreach ($r in @($VisibleRows)) {
        if ($null -eq $r) { continue }
        $total++
        if ([bool]$r.Selected) { $selected++ }
    }
    if ($total -eq 0 -or $selected -eq 0) { return $false }
    if ($selected -eq $total) { return $true }
    return $null
}

if ($MyInvocation.InvocationName -eq '.') { return }

$initialDrive = Get-DiscoveryDrive
$script:initialSessionConnection = @{ SiteCode = ''; Provider = '' }
if ($InitialSessionSiteCode.Trim() -match '^[A-Za-z0-9]{3}$') {
    $script:initialSessionConnection = @{ SiteCode = $InitialSessionSiteCode.Trim(); Provider = $InitialSessionProvider.Trim() }
}
if ($null -ne $initialDrive) {
    $script:initialSessionConnection = @{ SiteCode = [string]$initialDrive.Name; Provider = (Get-DriveRoot -Drive $initialDrive) }
}

if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    $exe = (Get-Process -Id $PID).Path
    $relaunchArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', ('"{0}"' -f $PSCommandPath))
    if ($script:initialSessionConnection.SiteCode -match '^[A-Za-z0-9]{3}$' -and $script:initialSessionConnection.Provider -notmatch '"') {
        $relaunchArgs += @('-InitialSessionSiteCode', [string]$script:initialSessionConnection.SiteCode)
        if ($script:initialSessionConnection.Provider) {
            $relaunchArgs += @('-InitialSessionProvider', ('"{0}"' -f $script:initialSessionConnection.Provider))
        }
    }
    Start-Process -FilePath $exe -ArgumentList $relaunchArgs
    return
}

Add-Type -AssemblyName 'PresentationFramework', 'PresentationCore', 'WindowsBase', 'System.Xaml'

$xamlPath = $PSScriptRoot.TrimEnd('\') + '\CollectionCreatorWindow.xaml'
[xml]$xmlWindow = Get-Content -LiteralPath $xamlPath -Raw
$reader = New-Object -TypeName 'System.Xml.XmlNodeReader' -ArgumentList @($xmlWindow)
$window = [System.Windows.Markup.XamlReader]::Load($reader)

$ui = @{}
foreach ($name in @(
        'BarProgress', 'TxtStatus', 'TxtSiteCode', 'TxtSqlServer', 'TxtDatabase', 'TxtProvider', 'TxtDiscoverFilter', 'BtnDiscover', 'BtnCancel',
        'RbAllVersions', 'RbPerVersion', 'CmbComparison', 'TxtLimiting', 'TxtFolder', 'TxtRefreshDays', 'ChkDryRun',
        'BtnPreview', 'BtnCreate', 'BtnRefreshRules', 'BtnExport', 'TxtAppPattern', 'TxtDeadlineTime', 'DpDeadline', 'BtnDeploy',
        'BtnSelectAll', 'BtnSelectNone', 'ChkSelectAllHeader', 'TxtNameFilter', 'TxtVersionFilter', 'GridApps', 'GridPreview', 'TxtWqlPreview', 'TxtLog'
    )) {
    $ui[$name] = $window.FindName($name)
}

$script:discovered = @()
$script:plans = @()
$script:view = $null
$script:nameFilterText = ''
$script:versionFilterText = ''
$script:updatingHeaderCheck = $false
$script:work = $null
$script:cancelledWork = New-Object System.Collections.ArrayList
$script:logLock = New-Object object
$script:logPath = $env:TEMP.TrimEnd('\') + '\CollectionCreatorGui.log'

function Write-UiLog {
    param([AllowEmptyString()][string]$Message)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    $ui.TxtLog.AppendText($line + [Environment]::NewLine)
    $ui.TxtLog.ScrollToEnd()
    Add-CreatorLogFile -Path $script:logPath -Lock $script:logLock -Line $line
}

function Set-UiStatus {
    param([string]$Text)
    $ui.TxtStatus.Text = $Text
}

function Get-ProviderName {
    return $ui.TxtProvider.Text.Trim()
}

function Add-CreatorConnectionField {
    param([Parameter(Mandatory)][hashtable]$Job)
    $Job['SqlServer'] = $ui.TxtSqlServer.Text.Trim()
    $Job['DatabaseName'] = $ui.TxtDatabase.Text.Trim()
    Start-UiWork -Job $Job
}

function Get-SelectedRows {
    return @($script:discovered | Where-Object { $_.Selected })
}

function Update-SelectAllHeader {
    if ($null -eq $ui['ChkSelectAllHeader']) { return }
    $script:updatingHeaderCheck = $true
    try {
        $ui.ChkSelectAllHeader.IsChecked = Get-SelectAllHeaderState -VisibleRows @(Get-FilteredRows)
    }
    finally {
        $script:updatingHeaderCheck = $false
    }
}

function Update-GridFilter {
    $debounceTimer = Get-Variable -Name filterDebounceTimer -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    if ($null -ne $debounceTimer) { $debounceTimer.Stop() }
    $script:nameFilterText = [string]$ui.TxtNameFilter.Text
    $script:versionFilterText = [string]$ui.TxtVersionFilter.Text
    if ($null -eq $script:view) {
        Update-SelectAllHeader
        return
    }
    $script:view.Filter = {
        param($item)
        if ($null -eq $item) { return $false }
        $nf = [string]$script:nameFilterText
        $vf = [string]$script:versionFilterText
        $nameOk = [string]::IsNullOrWhiteSpace($nf) -or ([string]$item.ArpDisplayName).IndexOf($nf, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or ([string]$item.AppName).IndexOf($nf, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        $versionOk = [string]::IsNullOrWhiteSpace($vf) -or ([string]$item.Version).IndexOf($vf, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        return ($nameOk -and $versionOk)
    }
    $script:view.Refresh()
    Update-SelectAllHeader
}

function Get-FilteredRows {
    if ($null -eq $script:view) { return @() }
    return @($script:view)
}

function Show-Plans {
    param($Plans)
    $typedPlans = ConvertTo-CreatorPlanRowList -Plans @($Plans)
    $script:plans = $typedPlans
    $ui.GridPreview.ItemsSource = $null
    foreach ($col in $ui.GridPreview.Columns) { $col.SortDirection = $null }
    $ui.GridPreview.ItemsSource = [System.Windows.Data.CollectionViewSource]::GetDefaultView($script:plans)
    if ($script:plans.Count -gt 0) {
        $ui.GridPreview.SelectedIndex = 0
        $ui.TxtWqlPreview.Text = [string]$script:plans[0].Wql
    }
    else {
        $ui.TxtWqlPreview.Text = ''
    }
    Update-DeployButton
}

function Get-SelectedPlan {
    return $ui.GridPreview.SelectedItem
}

function Update-DeployButton {
    $ui.BtnDeploy.IsEnabled = $false
    $plan = Get-SelectedPlan
    if ($null -eq $plan) { return }
    if ($plan.Comparison -ne 'LT') { return }
    if ($plan.Problem) { return }
    if (-not $plan.Exists -and $plan.Status -ne 'Created' -and $plan.Status -ne 'Already exists' -and $plan.Status -ne 'Rule refreshed') { return }
    if ($plan.PSObject.Properties['MatchingApp'] -and $plan.MatchingApp) {
        $ui.BtnDeploy.IsEnabled = $true
    }
}

function Get-PlanMode {
    if ([bool]$ui.RbPerVersion.IsChecked) { return 'PerVersion' }
    return 'All'
}

function Get-Comparison {
    $item = $ui.CmbComparison.SelectedItem
    if ($null -eq $item) { return 'EQ' }
    return [string]$item.Content
}

$script:worker = {
    param($State, $ScriptPath, $Job)
    try {
        . $ScriptPath
        $script:creatorContext = $State
        $kind = [string]$Job.Kind
        Write-CreatorLog -Stage -Message ('{0} worker started.' -f $kind)

        if ($kind -eq 'Prefill') {
            $prefill = @{ SiteCode = ''; Provider = ''; SqlServer = ''; DatabaseName = '' }
            $importWatch = [System.Diagnostics.Stopwatch]::StartNew()
            try {
                if (Get-Module -Name ConfigurationManager) {
                    Write-CreatorLog -Stage -Message 'Loading the Configuration Manager module for startup discovery.'
                }
                Import-CmModule
            }
            catch {
                Write-CreatorLog ('Configuration Manager module was not loaded at startup: {0}. Checking the saved console connection.' -f $_.Exception.Message)
            }
            Write-CreatorLog ('Startup Configuration Manager module import finished in {0:N1} s.' -f $importWatch.Elapsed.TotalSeconds)

            $provider = Get-CreatorJobValue -Job $Job -Key 'Provider'
            $sessionSite = Get-CreatorJobValue -Job $Job -Key 'SessionSiteCode'
            $sessionProvider = Get-CreatorJobValue -Job $Job -Key 'SessionProvider'
            $drive = Get-DiscoveryDrive
            $driveSite = ''
            $driveProvider = ''
            if ($null -ne $drive) {
                $driveSite = [string]$drive.Name
                $driveProvider = Get-DriveRoot -Drive $drive
                Write-CreatorLog ('Configuration Manager site drive: {0}; SMS Provider: {1}.' -f $driveSite, $driveProvider)
            }
            $site = ''
            if ($provider) {
                Write-CreatorLog ('Using the SMS Provider entered in the window: {0}' -f $provider)
                if ($sessionSite -and (-not $sessionProvider -or $sessionProvider -eq $provider)) { $site = $sessionSite }
                elseif ($driveSite -and (-not $driveProvider -or $driveProvider -eq $provider)) { $site = $driveSite }
            }
            elseif ($sessionSite -or $sessionProvider) {
                $site = $sessionSite
                $provider = $sessionProvider
                Write-CreatorLog ('Using the main session site drive. Site code: {0}; SMS Provider: {1}.' -f $site, $provider)
                if (-not $provider -and $driveProvider -and (-not $site -or $site -eq $driveSite)) {
                    $provider = $driveProvider
                }
            }
            elseif ($driveSite) {
                $site = $driveSite
                $provider = $driveProvider
            }

            if (-not $provider) {
                Write-CreatorLog -Stage -Message 'Discovering the SMS Provider.'
                $provider = [string](Get-DiscoveredProvider -ProviderMachineName '' -SqlServer '')
            }
            $prefill.Provider = [string]$provider
            try {
                if ($site) {
                    Write-CreatorLog ('Using site code {0} from the ConfigMgr site drive.' -f $site)
                }
                else {
                    Write-CreatorLog -Stage -Message 'Discovering the site code.'
                    $site = Get-DiscoveredSiteCode -SiteCode '' -ProviderMachineName $provider
                }
                $prefill.SiteCode = [string]$site
                if ($provider) {
                    Write-CreatorLog -Stage -Message ('Discovering SQL Server and database for site {0}.' -f $site)
                    $settings = Get-DiscoveredSqlSettings -SqlServer '' -DatabaseName '' -DatabaseSpecified $false -SiteCode $site -ProviderMachineName $provider
                    $prefill.SqlServer = [string]$settings.SqlServer
                    $prefill.DatabaseName = [string]$settings.DatabaseName
                    Write-CreatorLog ('SQL Server: {0}; database: {1}.' -f $prefill.SqlServer, $prefill.DatabaseName)
                }
            }
            catch {
                if ($provider) {
                    Write-CreatorLog ('WARNING: Connection fields were not fully prefilled: {0}' -f $_.Exception.Message)
                }
                else {
                    Write-CreatorLog 'Startup discovery could not find the site without an SMS Provider. Enter the SMS Provider in the Provider field.'
                }
            }
            $State.Result = $prefill
        }
        else {
            $site = Get-CreatorJobValue -Job $Job -Key 'SiteCode'
            $sql = Get-CreatorJobValue -Job $Job -Key 'SqlServer'
            $database = Get-CreatorJobValue -Job $Job -Key 'DatabaseName'
            $provider = Get-CreatorJobValue -Job $Job -Key 'Provider'
            $providerDiscoveryAttempted = $false

            if ($site -and $sql -and $database) {
                Write-CreatorLog ('Site code, SQL Server and database are filled. Skipping connection discovery.')
                $Job.SiteCode = $site.ToUpperInvariant()
                $Job.SqlServer = $sql
                $Job.DatabaseName = $database
            }
            else {
                if (-not $provider) {
                    Write-CreatorLog -Stage -Message 'Discovering the SMS Provider.'
                    $providerDiscoveryAttempted = $true
                    $provider = [string](Get-DiscoveredProvider -ProviderMachineName '' -SqlServer $sql -SessionProvider (Get-CreatorJobValue -Job $Job -Key 'SessionProvider'))
                }
                if ($provider) { Write-CreatorLog ('SMS Provider: {0}' -f $provider) }
                if (-not $site) {
                    $sessionSite = Get-CreatorJobValue -Job $Job -Key 'SessionSiteCode'
                    $sessionProvider = Get-CreatorJobValue -Job $Job -Key 'SessionProvider'
                    if ($sessionSite -and (-not $provider -or -not $sessionProvider -or $provider -eq $sessionProvider)) {
                        $site = $sessionSite
                        Write-CreatorLog ('Using site code {0} from the main session site drive.' -f $site)
                    }
                    else {
                        Write-CreatorLog -Stage -Message 'Discovering the site code.'
                    }
                }
                $Job.SiteCode = Get-DiscoveredSiteCode -SiteCode $site -ProviderMachineName $provider
                Write-CreatorLog ('Site code: {0}' -f $Job.SiteCode)
                if ($kind -in @('Discover', 'Preview')) {
                    if (-not $sql -or -not $database) {
                        Write-CreatorLog -Stage -Message 'Discovering SQL Server and database.'
                    }
                    $settings = Get-DiscoveredSqlSettings -SqlServer $sql -DatabaseName $database -DatabaseSpecified ([bool]$database) -SiteCode ([string]$Job.SiteCode) -ProviderMachineName $provider
                    $Job.SqlServer = $settings.SqlServer
                    $Job.DatabaseName = $settings.DatabaseName
                    Write-CreatorLog ('SQL Server: {0}; database: {1}.' -f $Job.SqlServer, $Job.DatabaseName)
                }
            }

            if (-not $provider -and -not $providerDiscoveryAttempted) {
                if ($kind -in @('Discover', 'Preview')) {
                    $provider = [string](Get-DiscoveredProvider -ProviderMachineName '' -SqlServer (Get-CreatorJobValue -Job $Job -Key 'SqlServer') -SessionProvider (Get-CreatorJobValue -Job $Job -Key 'SessionProvider') -SkipModuleImport)
                }
                else {
                    $provider = [string](Get-DiscoveredProvider -ProviderMachineName '' -SqlServer (Get-CreatorJobValue -Job $Job -Key 'SqlServer') -SessionProvider (Get-CreatorJobValue -Job $Job -Key 'SessionProvider'))
                }
            }
            $Job.Provider = [string]$provider
            $State.Connection = @{
                SiteCode = Get-CreatorJobValue -Job $Job -Key 'SiteCode'
                SqlServer = Get-CreatorJobValue -Job $Job -Key 'SqlServer'
                DatabaseName = Get-CreatorJobValue -Job $Job -Key 'DatabaseName'
                Provider = $provider
            }

            switch ($kind) {
                'Discover' {
                    $rows = @(Read-DiscoveredSoftware -SqlServer $Job.SqlServer -DatabaseName $Job.DatabaseName -NameFilter $Job.NameFilter)
                    $State.Result = [pscustomobject]@{ Rows = $rows }
                }
                'Preview' {
                    Write-CreatorLog -Stage -Message 'Building the collection preview.'
                    $plans = @(New-CollectionPlan -Discovered $Job.Discovered -Selected $Job.Selected -Mode $Job.Mode -Comparison $Job.Comparison)
                    Write-CreatorLog ('Built {0} planned collection(s).' -f $plans.Count)
                    try {
                        $names = @($plans | Where-Object { -not $_.Problem } | ForEach-Object { [string]$_.Name })
                        $existing = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([System.StringComparer]::OrdinalIgnoreCase)
                        if ($names.Count -gt 0) {
                            try {
                                $existing = Get-CreatorExistingCollection -SqlServer $Job.SqlServer -DatabaseName $Job.DatabaseName -Names $names
                            }
                            catch {
                                Write-CreatorLog ('WARNING: SQL existence check failed: {0}. Checking each planned collection by name in ConfigMgr.' -f $_.Exception.Message)
                                Connect-CmDrive -SiteCode $Job.SiteCode -Provider $Job.Provider
                                foreach ($name in $names) {
                                    Write-CreatorLog -Stage -Message ('Checking collection {0}.' -f $name)
                                    if (Test-CmCollectionExists -Name $name) { [void]$existing.Add($name) }
                                }
                            }
                        }
                        foreach ($plan in $plans) {
                            if ($plan.Problem) { continue }
                            $plan.Exists = $existing.Contains([string]$plan.Name)
                            if ($plan.Exists) { $plan.Status = 'Already exists' }
                        }

                        $ltPlans = @($plans | Where-Object { -not $_.Problem -and $_.Comparison -eq 'LT' })
                        if ($ltPlans.Count -gt 0) {
                            Connect-CmDrive -SiteCode $Job.SiteCode -Provider $Job.Provider
                            foreach ($plan in $ltPlans) {
                                $appName = Get-DeploymentApplicationName -AppName $plan.AppName -Version $plan.Version -Bitness $plan.Bitness -Pattern $Job.Pattern
                                Write-CreatorLog -Stage -Message ('Looking up application {0}.' -f $appName)
                                $apps = @(Find-CmApplicationByName -Name $appName)
                                $plan | Add-Member -NotePropertyName MatchingApp -NotePropertyValue ($apps.Count -eq 1) -Force
                                $plan | Add-Member -NotePropertyName ApplicationName -NotePropertyValue $appName -Force
                                if ($apps.Count -eq 1) { Write-CreatorLog ('Matching application: {0}' -f $appName) }
                                else { Write-CreatorLog ('No single application named {0}' -f $appName) }
                            }
                        }
                    }
                    catch {
                        Write-CreatorLog ('WARNING: Preview check did not finish: {0}' -f $_.Exception.Message)
                    }
                    $State.Result = $plans
                }
                'Create' {
                    Connect-CmDrive -SiteCode $Job.SiteCode -Provider $Job.Provider
                    Write-CreatorLog -Stage -Message ('Looking up limiting collection {0}.' -f $Job.LimitingCollectionName)
                    if ([string]::IsNullOrWhiteSpace([string]$Job.LimitingCollectionName) -or -not (Test-CmCollectionExists -Name ([string]$Job.LimitingCollectionName))) {
                        throw ('Limiting collection ''{0}'' was not found. Enter the exact name of an existing device collection.' -f $Job.LimitingCollectionName)
                    }
                    Write-CreatorLog -Stage -Message 'Preparing collections.'
                    $State.Result = New-PlannedCollections -Plans $Job.Plans -SiteCode $Job.SiteCode -LimitingCollectionName $Job.LimitingCollectionName -CollectionFolderPath $Job.CollectionFolderPath -RefreshDays $Job.RefreshDays -DryRun:$Job.DryRun
                }
                'Refresh' {
                    Connect-CmDrive -SiteCode $Job.SiteCode -Provider $Job.Provider
                    Write-CreatorLog -Stage -Message 'Refreshing collection rules.'
                    $State.Result = Update-PlannedCollectionRules -Plans $Job.Plans -DryRun:$Job.DryRun
                }
                'Deploy' {
                    Connect-CmDrive -SiteCode $Job.SiteCode -Provider $Job.Provider
                    Write-CreatorLog -Stage -Message ('Deploying {0} to {1}.' -f $Job.ApplicationName, $Job.CollectionName)
                    $State.Result = New-RequiredInstallDeployment -ApplicationName $Job.ApplicationName -CollectionName $Job.CollectionName -Deadline $Job.Deadline -DryRun:$Job.DryRun
                }
            }
        }
        Write-CreatorLog ('{0} worker finished.' -f $Job.Kind)
    }
    catch {
        $State.ErrorMsg = Get-CreatorExceptionMessage -Exception $_.Exception
        if ([string]::IsNullOrWhiteSpace([string]$State.ErrorMsg)) { $State.ErrorMsg = $_.Exception.Message }
        try { Write-CreatorLog ('ERROR: {0}' -f $State.ErrorMsg) } catch { Write-Verbose $_.Exception.Message }
    }
    finally {
        $State.Done = $true
    }
}

function Set-CreatorBusy {
    param([bool]$Busy)
    foreach ($name in @('BtnDiscover', 'BtnPreview', 'BtnCreate', 'BtnRefreshRules')) {
        $ui[$name].IsEnabled = -not $Busy
    }
    $ui.BtnCancel.IsEnabled = $Busy
    if ($Busy) {
        $ui.BtnDeploy.IsEnabled = $false
        $ui.BarProgress.Visibility = 'Visible'
    }
    else {
        $ui.BarProgress.Visibility = 'Hidden'
        Update-DeployButton
    }
}

function Show-CreatorWorkLog {
    param([Parameter(Mandatory)]$Work)
    $lines = @(Receive-CreatorLog -Work $Work)
    if ($lines.Count -eq 0) { return }
    # Worker lines are already in the file.
    $ui.TxtLog.AppendText(($lines -join [Environment]::NewLine) + [Environment]::NewLine)
    $ui.TxtLog.ScrollToEnd()
}

function Close-CreatorRunspace {
    param([Parameter(Mandatory)]$Work)
    try {
        if ($Work.Handle.IsCompleted) { [void]$Work.PowerShell.EndInvoke($Work.Handle) }
    }
    catch {
        Write-Verbose $_.Exception.Message
    }
    try { $Work.PowerShell.Dispose() } catch { Write-Verbose $_.Exception.Message }
    try { $Work.Runspace.Dispose() } catch { Write-Verbose $_.Exception.Message }
}

function Update-CreatorCleanup {
    for ($i = $script:cancelledWork.Count - 1; $i -ge 0; $i--) {
        $old = $script:cancelledWork[$i]
        $stopped = $false
        if ($null -ne $old.StopHandle) { $stopped = [bool]$old.StopHandle.IsCompleted }
        if ($stopped -or ([bool]$old.Handle.IsCompleted)) {
            # Only dispose once the original invocation has ended; disposing a running pipeline can block.
            if ([bool]$old.Handle.IsCompleted -and ($null -eq $old.StopHandle -or $stopped)) {
                Show-CreatorWorkLog -Work $old
                $script:cancelledWork.RemoveAt($i)
                Close-CreatorRunspace -Work $old
            }
        }
    }
}

function Get-CreatorSessionConnection {
    $sessionSite = ''
    $sessionProvider = ''
    $drive = Get-DiscoveryDrive
    if ($null -ne $drive) {
        $sessionSite = [string]$drive.Name
        $sessionProvider = Get-DriveRoot -Drive $drive
    }
    $initial = Get-Variable -Name initialSessionConnection -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    if (-not $sessionSite -and $null -ne $initial) {
        return $initial
    }
    return @{ SiteCode = $sessionSite; Provider = $sessionProvider }
}

function Start-UiWork {
    param([hashtable]$Job)
    if ($null -ne $script:work -and [string]$script:work.Job.Kind -eq 'Prefill' -and [string]$Job.Kind -ne 'Prefill') {
        Stop-UiWork
    }
    if ($null -ne $script:work) {
        Write-UiLog ('Ignoring {0} click: {1} is already in progress (step: {2}).' -f $Job.Kind, $script:work.Job.Kind, $script:work.State.Step)
        return
    }
    if ([string]$Job.Kind -notin @('Prefill', 'Discover')) {
        foreach ($creating in @($script:cancelledWork)) {
            if ([string]$creating.Job.Kind -in @('Create', 'Refresh', 'Deploy')) {
                Write-UiLog 'The cancelled change is still stopping. Wait for it to stop before starting another change.'
                return
            }
        }
    }

    $mainSession = Get-CreatorSessionConnection
    if (-not (Get-CreatorJobValue -Job $Job -Key 'SessionSiteCode') -and -not (Get-CreatorJobValue -Job $Job -Key 'SessionProvider')) {
        $Job['SessionSiteCode'] = [string]$mainSession.SiteCode
        $Job['SessionProvider'] = [string]$mainSession.Provider
    }

    $state = [hashtable]::Synchronized(@{
            Step = 'Starting.'
            StepStarted = 0.0
            StepNumber = 0
            Watch = [System.Diagnostics.Stopwatch]::StartNew()
            Log = [System.Collections.ArrayList]::Synchronized((New-Object -TypeName 'System.Collections.ArrayList'))
            LogLock = $script:logLock
            LogPath = $script:logPath
            Done = $false
            Cancelled = $false
            Result = $null
            Connection = $null
            ErrorMsg = $null
        })
    $runspace = [runspacefactory]::CreateRunspace()
    $runspace.ApartmentState = 'STA'
    $runspace.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $runspace
    [void]$ps.AddScript($script:worker.ToString()).AddArgument($state).AddArgument($PSCommandPath).AddArgument($Job)
    Write-UiLog ('Starting {0}.' -f $Job.Kind)
    $handle = $ps.BeginInvoke()
    $script:work = @{
        State = $state
        PowerShell = $ps
        Runspace = $runspace
        Handle = $handle
        Job = $Job
        LogIndex = 0
        WarnedStep = -1
        LastWarning = 0.0
        StopHandle = $null
    }
    Set-CreatorBusy -Busy $true
    if ([string]$Job.Kind -eq 'Prefill') {
        # Starting Discover or another action replaces the background prefill.
        foreach ($name in @('BtnDiscover', 'BtnPreview', 'BtnCreate', 'BtnRefreshRules')) { $ui[$name].IsEnabled = $true }
    }
    Set-UiStatus -Text ([string]$Job.Kind)
    $script:timer.Start()
}

function Stop-UiWork {
    if ($null -eq $script:work) { return }
    $work = $script:work
    $script:work = $null
    $work.State.Cancelled = $true
    Write-UiLog ('Cancelling {0} during: {1}' -f $work.Job.Kind, $work.State.Step)
    try {
        $work.StopHandle = $work.PowerShell.BeginStop($null, $null)
    }
    catch {
        Write-UiLog ('Cancel request reported: {0}' -f $_.Exception.Message)
    }
    [void]$script:cancelledWork.Add($work)
    Show-CreatorWorkLog -Work $work
    Set-CreatorBusy -Busy $false
    Set-UiStatus -Text 'Cancelled.'
    $message = '{0} cancelled.' -f $work.Job.Kind
    if ([string]$work.Job.Kind -in @('Create', 'Refresh', 'Deploy') -and -not [bool]$work.Job.DryRun) {
        $message += ' Changes already made were not rolled back. Run Preview to see the current state.'
    }
    Write-UiLog $message
    $script:timer.Start()
}

function Set-CreatorFilledField {
    param([string]$Name, $Value)
    if ([string]::IsNullOrWhiteSpace($ui[$Name].Text) -and -not [string]::IsNullOrWhiteSpace([string]$Value)) {
        $ui[$Name].Text = [string]$Value
    }
}

function Complete-UiWork {
    $work = $script:work
    $script:work = $null
    $state = $work.State
    try {
        try { [void]$work.PowerShell.EndInvoke($work.Handle) }
        catch {
            if (-not $state.ErrorMsg) { $state.ErrorMsg = $_.Exception.Message }
        }
        Show-CreatorWorkLog -Work $work
        try { $work.PowerShell.Dispose() } catch { Write-Verbose $_.Exception.Message }
        try { $work.Runspace.Dispose() } catch { Write-Verbose $_.Exception.Message }
    }
    catch {
        if (-not $state.ErrorMsg) { $state.ErrorMsg = $_.Exception.Message }
    }

    Set-UiStatus -Text 'Ready.'
    try {
        if ($null -ne $state.Connection) {
            Set-CreatorFilledField -Name 'TxtSiteCode' -Value $state.Connection.SiteCode
            Set-CreatorFilledField -Name 'TxtSqlServer' -Value $state.Connection.SqlServer
            Set-CreatorFilledField -Name 'TxtDatabase' -Value $state.Connection.DatabaseName
        }
        if ($state.ErrorMsg) {
            Write-UiLog ('Stopped: {0}' -f $state.ErrorMsg)
            Set-UiStatus -Text ('Stopped: {0}' -f $state.ErrorMsg)
            return
        }

        switch ([string]$work.Job.Kind) {
            'Prefill' {
                $result = $state.Result
                Set-CreatorFilledField -Name 'TxtSiteCode' -Value $result.SiteCode
                Set-CreatorFilledField -Name 'TxtSqlServer' -Value $result.SqlServer
                Set-CreatorFilledField -Name 'TxtDatabase' -Value $result.DatabaseName
                Set-CreatorFilledField -Name 'TxtProvider' -Value $result.Provider
                Set-UiStatus -Text 'Ready.'
            }
            'Discover' {
                $ui.GridApps.ItemsSource = $null
                foreach ($col in $ui.GridApps.Columns) { $col.SortDirection = $null }
                $typedRows = ConvertTo-CreatorAppRowList -Rows @($state.Result.Rows)
                foreach ($r in $typedRows) {
                    $r.add_PropertyChanged({
                            if (-not $script:updatingHeaderCheck) { Update-SelectAllHeader }
                        })
                }
                $script:discovered = $typedRows
                $script:view = [System.Windows.Data.CollectionViewSource]::GetDefaultView($script:discovered)
                $ui.GridApps.ItemsSource = $script:view
                Update-GridFilter
                Set-UiStatus -Text ('Discovered {0} installed software names.' -f $script:discovered.Count)
                Write-UiLog ('Discovered {0} rows in {1:N1} s.' -f $script:discovered.Count, $state.Watch.Elapsed.TotalSeconds)
            }
            'Preview' {
                Show-Plans -Plans $state.Result
                Set-UiStatus -Text ('Preview: {0} collection(s).' -f @($state.Result).Count)
            }
            'Create' {
                foreach ($line in @($state.Result.Log)) { Write-UiLog $line }
                Show-Plans -Plans $state.Result.Plans
                Set-UiStatus -Text 'Create finished.'
            }
            'Refresh' {
                foreach ($line in @($state.Result.Log)) { Write-UiLog $line }
                Show-Plans -Plans $state.Result.Plans
                Set-UiStatus -Text 'Rule refresh finished.'
            }
            'Deploy' {
                Write-UiLog ([string]$state.Result)
                Set-UiStatus -Text ([string]$state.Result)
            }
        }
    }
    catch {
        Write-UiLog ('Could not show the result: {0}' -f $_.Exception.Message)
        Set-UiStatus -Text ('Error: {0}' -f $_.Exception.Message)
    }
    finally {
        Set-CreatorBusy -Busy $false
    }
}

$script:timer = New-Object -TypeName 'System.Windows.Threading.DispatcherTimer'
$script:timer.Interval = [TimeSpan]::FromMilliseconds(200)
$script:timer.Add_Tick({
        try {
            Update-CreatorCleanup
            if ($null -eq $script:work) {
                if ($script:cancelledWork.Count -eq 0) { $script:timer.Stop() }
                return
            }
            $work = $script:work
            Show-CreatorWorkLog -Work $work
            Set-UiStatus -Text ([string]$work.State.Step)
            $elapsed = $work.State.Watch.Elapsed.TotalSeconds - [double]$work.State.StepStarted
            if ($elapsed -ge 60) {
                $warnNow = $false
                if ([int]$work.WarnedStep -ne [int]$work.State.StepNumber) { $warnNow = $true }
                elseif (($work.State.Watch.Elapsed.TotalSeconds - [double]$work.LastWarning) -ge 60) { $warnNow = $true }
                if ($warnNow) {
                    $work.WarnedStep = [int]$work.State.StepNumber
                    $work.LastWarning = $work.State.Watch.Elapsed.TotalSeconds
                    Write-UiLog ('WARNING: This step has been running for {0:N0} s: {1} Use Cancel to stop the run.' -f $elapsed, $work.State.Step)
                }
            }
            if ([bool]$work.State.Done -and [bool]$work.Handle.IsCompleted) {
                Complete-UiWork
            }
            elseif (-not [bool]$work.State.Done -and [bool]$work.Handle.IsCompleted) {
                $work.State.ErrorMsg = 'The background run ended unexpectedly.'
                Complete-UiWork
            }
        }
        catch {
            try { Write-UiLog ('UI update failed: {0}' -f $_.Exception.Message) } catch { Write-Verbose $_.Exception.Message }
        }
    })

function Assert-ConnectionFields {
    return $true
}

function New-CurrentPlans {
    $selected = @(Get-SelectedRows)
    if ($selected.Count -eq 0) {
        [System.Windows.MessageBox]::Show('Check at least one row.', 'Collection creator') | Out-Null
        return $null
    }
    return @(New-CollectionPlan -Discovered $script:discovered -Selected $selected -Mode (Get-PlanMode) -Comparison (Get-Comparison))
}

$ui.BtnDiscover.Add_Click({
        if (-not (Assert-ConnectionFields)) { return }
        $filter = $ui.TxtDiscoverFilter.Text
        if ([string]::IsNullOrWhiteSpace($filter)) { $filter = '%' }
        Add-CreatorConnectionField -Job @{
            Kind = 'Discover'
            SiteCode = $ui.TxtSiteCode.Text.Trim()
            SqlServer = $ui.TxtSqlServer.Text.Trim()
            DatabaseName = $ui.TxtDatabase.Text.Trim()
            Provider = Get-ProviderName
            NameFilter = $filter
        }
    })

$script:filterDebounceTimer = New-Object -TypeName 'System.Windows.Threading.DispatcherTimer'
$script:filterDebounceTimer.Interval = [TimeSpan]::FromMilliseconds(350)
$script:filterDebounceTimer.Add_Tick({
        $script:filterDebounceTimer.Stop()
        Update-GridFilter
    })
$ui.TxtNameFilter.Add_TextChanged({
        $script:filterDebounceTimer.Stop()
        $script:filterDebounceTimer.Start()
    })
$ui.TxtNameFilter.Add_KeyDown({
        $e = $args[1]
        if ($e.Key -eq [System.Windows.Input.Key]::Enter) {
            Update-GridFilter
            $e.Handled = $true
        }
    })
$ui.TxtVersionFilter.Add_TextChanged({
        $script:filterDebounceTimer.Stop()
        $script:filterDebounceTimer.Start()
    })
$ui.TxtVersionFilter.Add_KeyDown({
        $e = $args[1]
        if ($e.Key -eq [System.Windows.Input.Key]::Enter) {
            Update-GridFilter
            $e.Handled = $true
        }
    })

$ui.BtnSelectAll.Add_Click({
        $script:updatingHeaderCheck = $true
        try {
            foreach ($row in @(Get-FilteredRows)) { $row.Selected = $true }
        }
        finally {
            $script:updatingHeaderCheck = $false
        }
        Update-SelectAllHeader
    })
$ui.BtnSelectNone.Add_Click({
        $script:updatingHeaderCheck = $true
        try {
            foreach ($row in @(Get-FilteredRows)) { $row.Selected = $false }
        }
        finally {
            $script:updatingHeaderCheck = $false
        }
        Update-SelectAllHeader
    })
$ui.ChkSelectAllHeader.Add_Click({
        if ($script:updatingHeaderCheck) { return }
        $check = ([bool]$ui.ChkSelectAllHeader.IsChecked)
        $script:updatingHeaderCheck = $true
        try {
            foreach ($row in @(Get-FilteredRows)) { $row.Selected = $check }
        }
        finally {
            $script:updatingHeaderCheck = $false
        }
        Update-SelectAllHeader
    })

$ui.BtnPreview.Add_Click({
        $plans = New-CurrentPlans
        if ($null -eq $plans) { return }
        if (-not (Assert-ConnectionFields)) { return }
        Add-CreatorConnectionField -Job @{
            Kind = 'Preview'
            SiteCode = $ui.TxtSiteCode.Text.Trim()
            Provider = Get-ProviderName
            Discovered = $script:discovered
            Selected = @(Get-SelectedRows)
            Mode = Get-PlanMode
            Comparison = Get-Comparison
            Pattern = $ui.TxtAppPattern.Text
        }
    })

$ui.BtnCreate.Add_Click({
        if ($script:plans.Count -eq 0) {
            $plans = New-CurrentPlans
            if ($null -eq $plans) { return }
            $script:plans = $plans
        }
        $days = 7
        if (-not [int]::TryParse($ui.TxtRefreshDays.Text, [ref]$days) -or $days -lt 1) {
            [System.Windows.MessageBox]::Show('Refresh days must be a whole number of at least 1.', 'Collection creator') | Out-Null
            return
        }
        Add-CreatorConnectionField -Job @{
            Kind = 'Create'
            SiteCode = $ui.TxtSiteCode.Text.Trim()
            Provider = Get-ProviderName
            Plans = $script:plans
            LimitingCollectionName = $ui.TxtLimiting.Text.Trim()
            CollectionFolderPath = (ConvertTo-DeviceCollectionSubPath -Path $ui.TxtFolder.Text)
            RefreshDays = $days
            DryRun = [bool]$ui.ChkDryRun.IsChecked
        }
    })

$ui.BtnRefreshRules.Add_Click({
        if ($script:plans.Count -eq 0) {
            [System.Windows.MessageBox]::Show('Preview the collections first.', 'Collection creator') | Out-Null
            return
        }
        Add-CreatorConnectionField -Job @{
            Kind = 'Refresh'
            SiteCode = $ui.TxtSiteCode.Text.Trim()
            Provider = Get-ProviderName
            Plans = $script:plans
            DryRun = [bool]$ui.ChkDryRun.IsChecked
        }
    })

$ui.GridPreview.Add_SelectionChanged({
        $plan = Get-SelectedPlan
        if ($null -eq $plan) { $ui.TxtWqlPreview.Text = '' }
        else { $ui.TxtWqlPreview.Text = [string]$plan.Wql }
        Update-DeployButton
    })

$ui.BtnExport.Add_Click({
        $rows = @(Get-SelectedRows)
        if ($rows.Count -eq 0) {
            [System.Windows.MessageBox]::Show('Check at least one row.', 'Collection creator') | Out-Null
            return
        }
        $export = ConvertTo-RemovalJson -Rows $rows
        $dialog = New-Object System.Windows.Forms.SaveFileDialog
        $dialog.Filter = 'JSON (*.json)|*.json'
        $dialog.FileName = 'dotnet-removal.json'
        if ($dialog.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
        [System.IO.File]::WriteAllText($dialog.FileName, $export.Json)
        Write-UiLog ('Exported {0} include rule(s) to {1}' -f $export.Count, $dialog.FileName)
        foreach ($name in @($export.Skipped)) { Write-UiLog ('Not exported, no version or bitness: {0}' -f $name) }
    })

$ui.BtnDeploy.Add_Click({
        $plan = Get-SelectedPlan
        if ($null -eq $plan -or -not $plan.ApplicationName) { return }
        $date = $ui.DpDeadline.SelectedDate
        if ($null -eq $date) {
            [System.Windows.MessageBox]::Show('Pick a deadline date.', 'Collection creator') | Out-Null
            return
        }
        $time = [datetime]::MinValue
        if (-not [datetime]::TryParse($ui.TxtDeadlineTime.Text, [ref]$time)) {
            [System.Windows.MessageBox]::Show('Enter the deadline time as HH:mm.', 'Collection creator') | Out-Null
            return
        }
        $deadline = $date.Date.Add($time.TimeOfDay)
        Add-CreatorConnectionField -Job @{
            Kind = 'Deploy'
            SiteCode = $ui.TxtSiteCode.Text.Trim()
            Provider = Get-ProviderName
            ApplicationName = [string]$plan.ApplicationName
            CollectionName = [string]$plan.Name
            Deadline = $deadline
            DryRun = [bool]$ui.ChkDryRun.IsChecked
        }
    })

Add-Type -AssemblyName 'System.Windows.Forms'
$ui.DpDeadline.SelectedDate = (Get-Date).Date
Write-UiLog ('Log file: {0}' -f $script:logPath)
$ui.BtnCancel.Add_Click({ Stop-UiWork })

$window.Add_ContentRendered({
        try {
            # This only reads drives that already exist in this session. Network discovery runs in the background.
            $session = Get-CreatorSessionConnection
            $sessionSite = [string]$session.SiteCode
            $sessionProvider = [string]$session.Provider
            if ($null -eq $script:work) {
                Start-UiWork -Job @{
                    Kind = 'Prefill'
                    Provider = $ui.TxtProvider.Text.Trim()
                    SessionSiteCode = $sessionSite
                    SessionProvider = $sessionProvider
                }
            }
        }
        catch {
            Write-UiLog ('Connection fields were not prefilled: {0}' -f $_.Exception.Message)
        }
    })

$window.Add_Closing({
        $script:filterDebounceTimer.Stop()
        if ($null -ne $script:work) { Stop-UiWork }
    })

[void]$window.ShowDialog()
