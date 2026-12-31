#Requires -Version 5.1
<#
.SYNOPSIS
    Proof of concept: a WPF window that audits ConfigMgr collections via read-only SQL
    and performs mass cleanup through ConfigMgr provider cmdlets.

.DESCRIPTION
    Reads collections, collection settings, maintenance windows, folder paths, query rules,
    deployments, limiting collection relationships, include and exclude membership rules, and RBAC
    admin-to-collection scope assignments directly from the ConfigMgr site database
    (read-only SQL). Never writes to the database.

    Mass deletion uses only Configuration Manager provider cmdlets:
    Remove-CMCollectionFromAdministrativeUser and Remove-CMCollection.
    Built-in collections and collections referenced as a limiting collection or by include/exclude
    membership rules outside the delete plan are protected.

.EXAMPLE
    .\Start-CollectionAuditorGui.ps1
#>
[CmdletBinding()]
param(
    [string]$InitialSessionSiteCode = '',
    [string]$InitialSessionProvider = ''
)

Set-StrictMode -Version Latest

function Add-AuditorLogFile {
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

function Write-AuditorLog {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Message,
        [switch]$Stage
    )
    $context = Get-Variable -Name auditorContext -Scope Script -ValueOnly -ErrorAction SilentlyContinue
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
        Add-AuditorLogFile -Path ([string]$context.LogPath) -Lock $lock -Line $line
        [void]$context.Log.Add($line)
    }
    finally {
        [System.Threading.Monitor]::Exit($lock)
    }
}

function Write-AuditorDiscoveryFailure {
    param([Parameter(Mandatory)][string]$Message)
    Write-AuditorLog -Message ('WARNING: ' + $Message)
}

function Receive-AuditorLog {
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

function Get-AuditorJobValue {
    param([Parameter(Mandatory)][hashtable]$Job, [Parameter(Mandatory)][string]$Key)
    if ($Job.ContainsKey($Key) -and $null -ne $Job[$Key]) { return ([string]$Job[$Key]).Trim() }
    return ''
}

function Get-AuditorExceptionMessage {
    param($Exception)
    if ($null -eq $Exception) { return '' }
    $messages = New-Object 'System.Collections.Generic.List[string]'
    $current = $Exception
    while ($null -ne $current) {
        if (-not [string]::IsNullOrWhiteSpace($current.Message) -and -not $messages.Contains($current.Message)) {
            $messages.Add($current.Message)
        }
        $current = $current.InnerException
    }
    return ($messages -join ' -> ')
}

function Get-AuditorConnectionString {
    param([Parameter(Mandatory)][string]$SqlServer, [Parameter(Mandatory)][string]$DatabaseName)
    return "Server=$SqlServer;Database=$DatabaseName;Integrated Security=True;Encrypt=True;TrustServerCertificate=True;Connect Timeout=15;"
}

function New-AuditorSqlConnection {
    param([Parameter(Mandatory)][string]$SqlServer, [Parameter(Mandatory)][string]$DatabaseName)
    $connectionString = Get-AuditorConnectionString -SqlServer $SqlServer -DatabaseName $DatabaseName
    return (New-Object -TypeName 'System.Data.SqlClient.SqlConnection' -ArgumentList @($connectionString))
}

function New-AuditorSqlCommand {
    param(
        [Parameter(Mandatory)]$Connection,
        [Parameter(Mandatory)][string]$Query,
        [int]$CommandTimeout = 600
    )
    $command = $Connection.CreateCommand()
    $command.CommandText = $Query
    $command.CommandTimeout = $CommandTimeout
    return $command
}

function Open-AuditorSqlConnection {
    param([Parameter(Mandatory)][string]$SqlServer, [Parameter(Mandatory)][string]$DatabaseName)
    Write-AuditorLog -Stage -Message ('Opening SQL connection to {0}\{1} (connect timeout 15 s).' -f $SqlServer, $DatabaseName)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $connection = New-AuditorSqlConnection -SqlServer $SqlServer -DatabaseName $DatabaseName
    try {
        $connection.Open()
        Write-AuditorLog ('SQL connection opened in {0:N1} s.' -f $watch.Elapsed.TotalSeconds)
        Initialize-AuditorSchema -Connection $connection
        return $connection
    }
    catch {
        $connection.Dispose()
        throw
    }
}

function ConvertTo-CollectionTypeText {
    param([int]$CollectionType)
    switch ($CollectionType) {
        1 { return 'User' }
        2 { return 'Device' }
        default { return ('Type {0}' -f $CollectionType) }
    }
}

function ConvertTo-RefreshTypeText {
    param([int]$RefreshType)
    switch ($RefreshType) {
        0 { return 'None' }
        1 { return 'Manual' }
        2 { return 'Scheduled updates' }
        4 { return 'Incremental updates' }
        6 { return 'Incremental updates and scheduled updates' }
        default { return ('Type {0}' -f $RefreshType) }
    }
}

function ConvertTo-FeatureTypeText {
    param([int]$FeatureType)
    switch ($FeatureType) {
        1 { return 'Application' }
        2 { return 'Package / Program' }
        3 { return 'Mobile Program' }
        4 { return 'Script' }
        5 { return 'Software Update' }
        6 { return 'Baseline' }
        7 { return 'Task Sequence' }
        8 { return 'Content Distribution' }
        9 { return 'Distribution Point Group' }
        10 { return 'Distribution Point Health' }
        11 { return 'Configuration Policy' }
        default { return ('Feature {0}' -f $FeatureType) }
    }
}

function ConvertTo-DeploymentIntentText {
    param([int]$DeploymentIntent)
    switch ($DeploymentIntent) {
        1 { return 'Required' }
        2 { return 'Available' }
        3 { return 'Simulate' }
        default { return ('Intent {0}' -f $DeploymentIntent) }
    }
}

function ConvertTo-RelationshipTypeText {
    param([int]$RelationshipType)
    switch ($RelationshipType) {
        1 { return 'Limiting collection' }
        2 { return 'Include membership rule' }
        3 { return 'Exclude membership rule' }
        default { return ('Type {0}' -f $RelationshipType) }
    }
}

function Format-CollectionFolderPath {
    param([AllowEmptyString()][AllowNull()][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    $clean = $Path.Trim()
    if ($clean -match '^[A-Za-z0-9]{3}:\\?(.*)$') { $clean = $Matches[1] }
    $clean = $clean.Trim('\')
    if ([string]::IsNullOrWhiteSpace($clean)) { return '' }
    $parts = @($clean -split '\\+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($parts.Count -eq 0) { return '' }
    if ($parts[0] -in @('DeviceCollection', 'Device Collections', 'DeviceCollections', 'Device Collection', 'UserCollection', 'User Collections', 'UserCollections', 'User Collection')) {
        if ($parts.Count -eq 1) { return '' }
        $parts = @($parts[1..($parts.Count - 1)])
    }
    return ($parts -join '\')
}

function Format-AuditTimestamp {
    param($Value)
    if ($null -eq $Value -or $Value -is [System.DBNull]) { return '' }
    if ($Value -is [DateTime]) {
        return $Value.ToString('yyyy-MM-dd HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
    }
    return ([string]$Value).Trim()
}

function Get-AuditorRowValue {
    param($Row, [string]$Name)
    if ($null -eq $Row) { return $null }
    if ($Row -is [System.Collections.IDictionary]) {
        if ($Row.Contains($Name)) { return $Row[$Name] }
        return $null
    }
    $p = $Row.PSObject.Properties[$Name]
    if ($null -ne $p) { return $p.Value }
    return $null
}

function Get-AuditorText {
    param($Row, [string]$Name)
    $v = Get-AuditorRowValue -Row $Row -Name $Name
    if ($null -eq $v -or $v -is [System.DBNull]) { return '' }
    return ([string]$v).Trim()
}

function Get-AuditorInt {
    param($Row, [string]$Name)
    $v = Get-AuditorRowValue -Row $Row -Name $Name
    if ($null -eq $v -or $v -is [System.DBNull] -or [string]$v -eq '') { return 0 }
    return [int]$v
}

function Invoke-AuditorSql {
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$Query)
    if ($Query -notmatch '^\s*(SELECT|WITH)\b' -or $Query -match ';\s*\S') {
        throw 'Only a single read-only SELECT query is allowed.'
    }
    $cmd = $null
    $reader = $null
    $rows = New-Object 'System.Collections.Generic.List[object]'
    try {
        $cmd = New-AuditorSqlCommand -Connection $Connection -Query $Query -CommandTimeout 600
        $reader = $cmd.ExecuteReader()
        while ($reader.Read()) {
            $row = @{}
            for ($i = 0; $i -lt $reader.FieldCount; $i++) {
                $v = $reader.GetValue($i)
                if ($v -is [System.DBNull]) { $v = $null }
                $row[$reader.GetName($i)] = $v
            }
            $rows.Add($row)
        }
    }
    finally {
        if ($null -ne $reader) { $reader.Dispose() }
        if ($null -ne $cmd) { $cmd.Dispose() }
    }
    return [pscustomobject]@{ Rows = $rows.ToArray() }
}

function Initialize-AuditorSchema {
    param([Parameter(Mandatory)]$Connection)
    $names = @(
        'v_Collections', 'v_Collection', 'v_CollectionSettings', 'v_ServiceWindow',
        'v_CollectionRuleQuery', 'v_DeploymentSummary',
        'V_CategoryPermissions', 'v_Admins', 'v_SecuredScopePermissions', 'v_Roles', 'vRBAC_Permissions',
        'vSMS_CollectionDependencies', 'Collection_Rules', 'vSMS_Folders', 'vFolderMembers'
    )
    $list = (@($names | ForEach-Object { "'" + $_ + "'" }) -join ', ')
    Write-AuditorLog -Stage -Message 'Checking available SQL objects and columns in sys.objects and sys.columns.'
    $query = @"
SELECT o.name AS ObjectName, o.type_desc AS ObjectType, c.name AS ColumnName, t.name AS DataType
FROM sys.objects o
LEFT JOIN sys.columns c ON c.object_id = o.object_id
LEFT JOIN sys.types t ON t.user_type_id = c.user_type_id
WHERE o.schema_id = SCHEMA_ID(N'dbo')
  AND o.name IN ($list)
ORDER BY o.name, c.column_id
"@
    try {
        $result = Invoke-AuditorSql -Connection $Connection -Query $query
    }
    catch {
        Write-AuditorLog ('WARNING: Could not read sys.objects/sys.columns: {0}. Trying INFORMATION_SCHEMA.COLUMNS.' -f (Get-AuditorExceptionMessage -Exception $_.Exception))
        $query = @"
SELECT TABLE_NAME AS ObjectName, '' AS ObjectType, COLUMN_NAME AS ColumnName, DATA_TYPE AS DataType
FROM INFORMATION_SCHEMA.COLUMNS
WHERE TABLE_SCHEMA = N'dbo'
  AND TABLE_NAME IN ($list)
ORDER BY TABLE_NAME, ORDINAL_POSITION
"@
        $result = Invoke-AuditorSql -Connection $Connection -Query $query
    }

    $schema = @{}
    foreach ($name in $names) {
        $schema[$name] = [pscustomobject]@{
            Exists = $false
            Columns = (New-Object 'System.Collections.Generic.List[string]')
            Types = @{}
        }
    }
    foreach ($row in $result.Rows) {
        $object = Get-AuditorText $row 'ObjectName'
        if (-not $schema.ContainsKey($object)) { continue }
        $schema[$object].Exists = $true
        $column = Get-AuditorText $row 'ColumnName'
        $type = Get-AuditorText $row 'DataType'
        if ($column -and $type -notin @('binary', 'varbinary', 'image', 'timestamp', 'rowversion')) {
            $schema[$object].Columns.Add($column)
            $schema[$object].Types[$column] = $type
        }
    }
    $undocumented = @('Collection_Rules', 'vSMS_CollectionDependencies', 'vSMS_Folders', 'vFolderMembers', 'vRBAC_Permissions')
    foreach ($name in $names) {
        $mark = if ($undocumented -contains $name) { ' (undocumented)' } else { ' (documented)' }
        if ($schema[$name].Exists) {
            Write-AuditorLog ('SQL object {0}{1}: {2}' -f $name, $mark, ($schema[$name].Columns -join ', '))
        }
        else {
            Write-AuditorLog ('SQL object {0}{1}: not found or not visible to this account.' -f $name, $mark)
        }
    }
    $script:auditorSchema = $schema
}

function Test-AuditorObject {
    param([Parameter(Mandatory)][string]$Name)
    $schema = Get-Variable -Name auditorSchema -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    if ($null -eq $schema) { throw 'SQL schema has not been checked.' }
    return ($schema.ContainsKey($Name) -and [bool]$schema[$Name].Exists)
}

function Get-AuditorColumn {
    param([Parameter(Mandatory)][string]$View, [Parameter(Mandatory)][string[]]$Candidates)
    if (-not (Test-AuditorObject -Name $View)) { return '' }
    foreach ($candidate in $Candidates) {
        foreach ($column in $script:auditorSchema[$View].Columns) {
            if ($column -eq $candidate) { return [string]$column }
        }
    }
    return ''
}

function ConvertTo-AuditorSqlName {
    param([Parameter(Mandatory)][string]$Name)
    return ('[' + $Name.Replace(']', ']]') + ']')
}

function Read-AuditorView {
    param(
        [Parameter(Mandatory)]$Connection,
        [Parameter(Mandatory)][string]$View,
        [System.Collections.IDictionary]$Fields,
        [string[]]$Required = @(),
        [switch]$All,
        [switch]$Undocumented,
        [string]$FilterField = '',
        [int[]]$FilterValues = @(),
        [switch]$Distinct
    )
    if (-not (Test-AuditorObject -Name $View)) {
        throw ('{0} was not found or is not visible to this account.' -f $View)
    }
    $select = New-Object 'System.Collections.Generic.List[string]'
    $resolved = @{}
    if ($All) {
        foreach ($column in $script:auditorSchema[$View].Columns) {
            $select.Add((ConvertTo-AuditorSqlName -Name $column))
        }
    }
    else {
        foreach ($field in $Fields.Keys) {
            $column = Get-AuditorColumn -View $View -Candidates ([string[]]@($Fields[$field]))
            if ($column) {
                $resolved[$field] = $column
                $select.Add(('{0} AS {1}' -f (ConvertTo-AuditorSqlName -Name $column), (ConvertTo-AuditorSqlName -Name $field)))
            }
            elseif ($Required -contains $field) {
                throw ('{0} has none of the required columns for {1}: {2}.' -f $View, $field, (@($Fields[$field]) -join ', '))
            }
        }
    }
    if ($select.Count -eq 0) { throw ('No readable columns were found in {0}.' -f $View) }
    $prefix = if ($Distinct) { 'SELECT DISTINCT ' } else { 'SELECT ' }
    $query = $prefix + ($select -join ', ') + ' FROM [dbo].' + (ConvertTo-AuditorSqlName -Name $View)
    if ($FilterField) {
        if (-not $resolved.ContainsKey($FilterField)) { throw ('Cannot filter {0} by {1}.' -f $View, $FilterField) }
        $query += ' WHERE ' + (ConvertTo-AuditorSqlName -Name $resolved[$FilterField]) + ' IN (' + ($FilterValues -join ', ') + ')'
    }
    $mark = if ($Undocumented) { ' (undocumented)' } else { '' }
    Write-AuditorLog -Stage -Message ('Reading {0}{1}.' -f $View, $mark)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $result = Invoke-AuditorSql -Connection $Connection -Query $query
    Write-AuditorLog ('Read {0} rows from {1}{2} in {3:N1} s.' -f @($result.Rows).Count, $View, $mark, $watch.Elapsed.TotalSeconds)
    return $result
}

function Read-AuditCollections {
    param([Parameter(Mandatory)]$Connection)
    $primary = @()
    $supplement = @()
    $primaryOk = $false
    $supplementOk = $false
    try {
        $fields = [ordered]@{
            CollectionID = @('CollectionID')
            Name = @('CollectionName', 'Name')
            CollectionType = @('CollectionType')
            MemberCount = @('MemberCount')
            RefreshType = @('RefreshType')
            LastChangeTime = @('LastChangeTime')
            LastRefreshRequest = @('LastRefreshRequest')
            LastRefreshTime = @('LastRefreshTime')
            LastMemberChangeTime = @('LastMemberChangeTime')
            LimitToCollectionID = @('LimitToCollectionID')
            LimitToCollectionName = @('LimitToCollectionName')
            IsBuiltIn = @('IsBuiltIn')
            CollID = @('CollID')
            SiteID = @('SiteID')
        }
        $primary = @((Read-AuditorView -Connection $Connection -View 'v_Collections' -Fields $fields -Required @('CollectionID')).Rows)
        $primaryOk = $true
    }
    catch {
        Write-AuditorLog ('WARNING: Could not read v_Collections: {0}. Falling back to documented v_Collection.' -f (Get-AuditorExceptionMessage -Exception $_.Exception))
    }
    try {
        $fields = [ordered]@{
            CollectionID = @('CollectionID')
            Name = @('Name', 'CollectionName')
            CollectionType = @('CollectionType')
            MemberCount = @('MemberCount')
            RefreshType = @('RefreshType')
            LastMemberChangeTime = @('LastMemberChangeTime')
            LastRefreshTime = @('LastRefreshTime')
            LimitToCollectionID = @('LimitToCollectionID')
            LimitToCollectionName = @('LimitToCollectionName')
            IsBuiltIn = @('IsBuiltIn')
            CollID = @('CollID')
        }
        $supplement = @((Read-AuditorView -Connection $Connection -View 'v_Collection' -Fields $fields -Required @('CollectionID')).Rows)
        $supplementOk = $true
    }
    catch {
        Write-AuditorLog ('WARNING: Could not read v_Collection: {0}.' -f (Get-AuditorExceptionMessage -Exception $_.Exception))
    }
    if (-not $primaryOk -and -not $supplementOk) {
        throw 'Neither v_Collections nor v_Collection could be read.'
    }

    $supplementById = @{}
    $supplementByInternal = @{}
    foreach ($s in $supplement) {
        if ($null -eq $s) { continue }
        $id = Get-AuditorText $s 'CollectionID'
        if (-not $id) { continue }
        $supplementById[$id] = $s
        $internal = Get-AuditorText $s 'CollID'
        if ($internal) { $supplementByInternal[$internal] = $s }
    }

    $numericPrimary = 0
    foreach ($p in $primary) {
        $id = Get-AuditorText $p 'CollectionID'
        if (-not $id) { continue }
        if ($id -match '^\d+$') { $numericPrimary++ }
    }
    $hasSiteId = [bool](Get-AuditorColumn -View 'v_Collections' -Candidates @('SiteID'))
    $internalMode = ($numericPrimary -gt 0 -and ($hasSiteId -or $supplementByInternal.Count -gt 0))

    $byId = [ordered]@{}
    $primaryById = @{}
    $internalById = @{}
    $conflicts = @{}
    $siteMatches = 0
    $internalMatches = 0
    $directMatches = 0

    foreach ($p in $primary) {
        if ($null -eq $p) { continue }
        $key = Get-AuditorText $p 'CollectionID'
        if (-not $key) { continue }
        $id = $key
        if ($internalMode -and $key -match '^\d+$') {
            $site = Get-AuditorText $p 'SiteID'
            $bySite = $null
            $byInternal = $null
            if ($site -and $supplementById.ContainsKey($site)) { $bySite = $supplementById[$site] }
            if ($supplementByInternal.ContainsKey($key)) { $byInternal = $supplementByInternal[$key] }

            if ($site -and $site -notmatch '^\d+$') {
                $id = $site
                if ($null -ne $bySite) { $siteMatches++ }
                elseif ($null -ne $byInternal) {
                    # Do not merge two collections whose identifiers disagree.
                    $conflicts[$id] = $true
                }
                if ($null -ne $bySite -and $null -ne $byInternal -and
                    (Get-AuditorText $bySite 'CollectionID') -ne (Get-AuditorText $byInternal 'CollectionID')) {
                    $conflicts[$id] = $true
                }
            }
            elseif ($null -ne $byInternal) {
                $id = Get-AuditorText $byInternal 'CollectionID'
                $internalMatches++
            }
            else {
                $conflicts[$id] = $true
            }
            $internalById[$id] = $key
        }
        elseif ($supplementById.ContainsKey($id)) {
            $directMatches++
        }

        if ($primaryById.ContainsKey($id)) { $conflicts[$id] = $true }
        else {
            $primaryById[$id] = $p
            $byId[$id] = $true
        }
    }
    foreach ($s in $supplement) {
        $id = Get-AuditorText $s 'CollectionID'
        if ($id -and -not $byId.Contains($id)) { $byId[$id] = $true }
    }

    if ($primaryOk -and $supplementOk) {
        if ($internalMode) {
            Write-AuditorLog ('Collection join: v_Collections.CollectionID is numeric. Used v_Collections.SiteID = v_Collection.CollectionID ({0} matches) and v_Collections.CollectionID = v_Collection.CollID ({1} internal-only matches).' -f $siteMatches, $internalMatches)
        }
        else {
            Write-AuditorLog ('Collection join: v_Collections.CollectionID = v_Collection.CollectionID ({0} matches).' -f $directMatches)
        }
        $unmatched = @($byId.Keys | Where-Object { -not $primaryById.ContainsKey($_) -or -not $supplementById.ContainsKey($_) })
        if ($unmatched.Count -gt 0) {
            Write-AuditorLog ('Collection join left {0} collection(s) present in only one view. Samples: {1}.' -f $unmatched.Count, (@($unmatched | Select-Object -First 5) -join ', '))
        }
    }
    elseif ($primaryOk) {
        if ($internalMode) { Write-AuditorLog 'Collection join: only v_Collections was read; using v_Collections.SiteID as the string CollectionID.' }
        else { Write-AuditorLog 'Collection join: only v_Collections was read; using v_Collections.CollectionID.' }
    }
    else {
        Write-AuditorLog 'Collection join: only v_Collection was read; using v_Collection.CollectionID.'
    }

    $rows = New-Object 'System.Collections.Generic.List[object]'
    foreach ($id in $byId.Keys) {
        $p = $null; $s = $null
        if ($primaryById.ContainsKey($id)) { $p = $primaryById[$id] }
        if ($supplementById.ContainsKey($id)) { $s = $supplementById[$id] }
        $values = @{}
        foreach ($field in @('Name', 'LimitToCollectionID', 'LimitToCollectionName', 'IsBuiltIn', 'LastChangeTime', 'LastRefreshRequest', 'CollID')) {
            $v = Get-AuditorRowValue $p $field
            if ($null -eq $v -and ($null -eq $p -or -not $p.ContainsKey($field))) {
                $v = Get-AuditorRowValue $s $field
            }
            $values[$field] = $v
        }
        foreach ($field in @('CollectionType', 'MemberCount', 'RefreshType', 'LastMemberChangeTime')) {
            $v = Get-AuditorRowValue $s $field
            if ($null -eq $v) { $v = Get-AuditorRowValue $p $field }
            $values[$field] = $v
        }
        $refresh = $values['LastRefreshRequest']
        if ($null -eq $refresh) { $refresh = Get-AuditorRowValue $p 'LastRefreshTime' }
        if ($null -eq $refresh) { $refresh = Get-AuditorRowValue $s 'LastRefreshTime' }

        $missing = New-Object 'System.Collections.Generic.List[string]'
        if ($conflicts.ContainsKey($id)) { $missing.Add('CollectionID') }
        if ([string]::IsNullOrWhiteSpace((Get-AuditorText $values 'MemberCount'))) { $missing.Add('MemberCount') }
        if ([string]::IsNullOrWhiteSpace((Get-AuditorText $values 'CollectionType'))) { $missing.Add('CollectionType') }
        $hasLimit = (($null -ne $p -and $p.ContainsKey('LimitToCollectionID')) -or ($null -ne $s -and $s.ContainsKey('LimitToCollectionID')))
        if (-not $hasLimit) { $missing.Add('LimitToCollectionID') }

        $internalId = if ($internalById.ContainsKey($id)) { [string]$internalById[$id] } else { '' }
        $collId = Get-AuditorText $s 'CollID'
        if (-not $collId) { $collId = Get-AuditorText $p 'CollID' }
        if (-not $collId) { $collId = $internalId }

        $rows.Add([pscustomobject]@{
                CollectionID = [string]$id
                Name = Get-AuditorText $values 'Name'
                CollectionTypeCode = Get-AuditorInt $values 'CollectionType'
                MemberCount = $(if ($missing.Contains('MemberCount')) { $null } else { Get-AuditorInt $values 'MemberCount' })
                RefreshTypeCode = Get-AuditorInt $values 'RefreshType'
                LastMemberChangeTime = $values['LastMemberChangeTime']
                LastChangeTime = $values['LastChangeTime']
                LastRefreshTime = $refresh
                LimitToCollectionID = Get-AuditorText $values 'LimitToCollectionID'
                LimitToCollectionName = Get-AuditorText $values 'LimitToCollectionName'
                IsBuiltInValue = $values['IsBuiltIn']
                CollID = $collId
                InternalCollectionID = $internalId
                SiteID = Get-AuditorText $p 'SiteID'
                UsesInternalKey = $internalMode
                UnknownFields = $missing
            })
    }

    $names = @{}
    $internalIndex = @{}
    foreach ($r in $rows) {
        if ($r.InternalCollectionID) { $internalIndex[$r.InternalCollectionID] = $r.CollectionID }
    }
    foreach ($r in $rows) {
        if ($r.CollID -and -not $internalIndex.ContainsKey($r.CollID)) { $internalIndex[$r.CollID] = $r.CollectionID }
    }
    foreach ($r in $rows) { $names[$r.CollectionID] = $r.Name }

    $numericLimits = 0
    $stringLimits = 0
    foreach ($r in $rows) {
        $limit = [string]$r.LimitToCollectionID
        if ($limit -and $limit -match '^\d+$' -and -not $names.ContainsKey($limit)) {
            $numericLimits++
            if ($internalIndex.ContainsKey($limit)) {
                $r.LimitToCollectionID = [string]$internalIndex[$limit]
            }
            else {
                $fallbackLimit = ''
                if ($supplementById.ContainsKey($r.CollectionID)) {
                    $fallbackLimit = Get-AuditorText $supplementById[$r.CollectionID] 'LimitToCollectionID'
                }
                if ($fallbackLimit -and $names.ContainsKey($fallbackLimit)) {
                    $r.LimitToCollectionID = $fallbackLimit
                }
                else {
                    # Keep the original value for diagnosis, but mark the limiting collection unknown.
                    if (-not $r.UnknownFields.Contains('LimitToCollectionID')) { $r.UnknownFields.Add('LimitToCollectionID') }
                }
            }
        }
        elseif ($limit) { $stringLimits++ }

        if ($r.LimitToCollectionID -and $names.ContainsKey($r.LimitToCollectionID)) {
            $r.LimitToCollectionName = [string]$names[$r.LimitToCollectionID]
        }
    }
    if (($numericLimits + $stringLimits) -gt 0) {
        Write-AuditorLog ('Limiting collection identifiers: {0} string CollectionID value(s), {1} numeric value(s) checked against the internal-to-string index.' -f $stringLimits, $numericLimits)
    }

    $counts = [ordered]@{ CollectionID = 0; MemberCount = 0; CollectionType = 0; LimitToCollectionID = 0 }
    $affected = New-Object 'System.Collections.Generic.List[string]'
    foreach ($r in $rows) {
        foreach ($field in $r.UnknownFields) { $counts[$field] = [int]$counts[$field] + 1 }
        if ($r.UnknownFields.Count -gt 0) { $affected.Add($r.CollectionID) }
        $r.UnknownFields = [string](@($r.UnknownFields.ToArray()) -join ', ')
    }

    if ($rows.Count -gt 0) {
        $absent = @('MemberCount', 'CollectionType', 'LimitToCollectionID' | Where-Object { $counts[$_] -eq $rows.Count })
        if ($absent.Count -gt 0) {
            $found = New-Object 'System.Collections.Generic.List[string]'
            foreach ($view in @('v_Collections', 'v_Collection')) {
                $readOk = if ($view -eq 'v_Collections') { $primaryOk } else { $supplementOk }
                if (Test-AuditorObject -Name $view) {
                    $cols = New-Object 'System.Collections.Generic.List[string]'
                    $types = Get-AuditorRowValue -Row $script:auditorSchema[$view] -Name 'Types'
                    foreach ($column in $script:auditorSchema[$view].Columns) {
                        if ($null -ne $types -and $types.ContainsKey($column) -and $types[$column]) {
                            $cols.Add(('{0} ({1})' -f $column, $types[$column]))
                        }
                        else { $cols.Add([string]$column) }
                    }
                    $state = if ($readOk) { 'read' } else { 'could not be read' }
                    $found.Add(('{0} [{1}]: {2}' -f $view, $state, ($cols -join ', ')))
                }
                else { $found.Add(('{0}: not found or not visible to this account' -f $view)) }
            }
            throw ('No collection has a usable value for {0}. The audit was stopped. Views and columns found: {1}.' -f ($absent -join ', '), ($found -join '; '))
        }
    }
    if ($affected.Count -gt 0) {
        Write-AuditorLog ('WARNING: Missing or unresolved collection data for {0} of {1} collection(s): MemberCount={2}, CollectionType={3}, LimitToCollectionID={4}, CollectionID={5}. Samples: {6}. Affected flags are Unknown and deletion of these collections is blocked.' -f $affected.Count, $rows.Count, $counts['MemberCount'], $counts['CollectionType'], $counts['LimitToCollectionID'], $counts['CollectionID'], (@($affected | Select-Object -First 5) -join ', '))
    }
    return @($rows | Sort-Object -Property Name)
}

function Get-AuditorCollectionIndex {
    param(
        [AllowEmptyCollection()][object[]]$Collections,
        [string[]]$AlternateFields = @('CollID', 'InternalCollectionID', 'SiteID')
    )
    $index = @{}
    # Alternate internal identifiers first; actual CollectionID values take precedence.
    foreach ($field in $AlternateFields) {
        foreach ($c in $Collections) {
            $alt = Get-AuditorText $c $field
            if ($alt) { $index[$alt] = [string]$c.CollectionID }
        }
    }
    foreach ($c in $Collections) { $index[[string]$c.CollectionID] = [string]$c.CollectionID }
    return $index
}

function Read-AuditDependencies {
    param(
        [Parameter(Mandatory)]$Connection,
        [AllowEmptyCollection()][object[]]$Collections = @()
    )
    $index = Get-AuditorCollectionIndex -Collections $Collections -AlternateFields @('CollID', 'InternalCollectionID')
    foreach ($source in @('vSMS_CollectionDependencies', 'Collection_Rules')) {
        if (-not (Test-AuditorObject -Name $source)) {
            Write-AuditorLog ('{0} (undocumented) is not available for include and exclude membership rules.' -f $source)
            continue
        }
        try {
            $rows = New-Object 'System.Collections.Generic.List[object]'
            $unmapped = 0
            if ($source -eq 'vSMS_CollectionDependencies') {
                $fields = [ordered]@{
                    SourceCollectionID = @('SourceCollectionID')
                    DependentCollectionID = @('DependentCollectionID')
                    RelationshipType = @('RelationshipType')
                }
                $data = Read-AuditorView -Connection $Connection -View $source -Fields $fields -Required @('SourceCollectionID', 'DependentCollectionID', 'RelationshipType') -Undocumented -FilterField 'RelationshipType' -FilterValues @(2, 3)
                foreach ($d in $data.Rows) {
                    $src = Get-AuditorText $d 'SourceCollectionID'
                    $dep = Get-AuditorText $d 'DependentCollectionID'
                    $type = Get-AuditorInt $d 'RelationshipType'
                    if ($type -notin @(2, 3) -or -not $src -or -not $dep) { continue }
                    $rows.Add([pscustomobject]@{ SourceCollectionID = $src; DependentCollectionID = $dep; RelationshipType = $type })
                }
            }
            else {
                $useInternal = [bool](Get-AuditorColumn -View 'v_Collection' -Candidates @('CollID'))
                if (-not $useInternal) { throw 'v_Collection.CollID is not available to join Collection_Rules to its collections.' }
                # Resolve each rule's owner through v_Collection.CollID; the referenced value can be a CollectionID or CollID.
                foreach ($required in @('CollectionID', 'RuleType', 'ReferencedCollectionID')) {
                    if (-not (Get-AuditorColumn -View 'Collection_Rules' -Candidates @($required))) {
                        throw ('Collection_Rules has no {0} column.' -f $required)
                    }
                }
                Write-AuditorLog -Stage -Message 'Reading include and exclude membership rules from Collection_Rules (undocumented).'
                $watch = [System.Diagnostics.Stopwatch]::StartNew()
                $query = @"
SELECT c.[CollectionID] AS OwnerCollectionID, r.[ReferencedCollectionID], r.[RuleType]
FROM [dbo].[Collection_Rules] r
LEFT JOIN [dbo].[v_Collection] c ON c.[CollID] = r.[CollectionID]
WHERE r.[RuleType] IN (3, 4)
"@
                $data = Invoke-AuditorSql -Connection $Connection -Query $query
                Write-AuditorLog ('Read {0} include and exclude membership rules from Collection_Rules (undocumented) in {1:N1} s.' -f @($data.Rows).Count, $watch.Elapsed.TotalSeconds)
                foreach ($d in $data.Rows) {
                    $dep = Get-AuditorText $d 'OwnerCollectionID'
                    $ref = Get-AuditorText $d 'ReferencedCollectionID'
                    $type = Get-AuditorInt $d 'RuleType'
                    if (-not $ref) { continue }
                    if (-not $dep -or -not $index.ContainsKey($ref)) { $unmapped++; continue }
                    $relationship = if ($type -eq 3) { 2 } elseif ($type -eq 4) { 3 } else { continue }
                    $rows.Add([pscustomobject]@{ SourceCollectionID = [string]$index[$ref]; DependentCollectionID = $dep; RelationshipType = $relationship })
                }
            }
            if ($unmapped -gt 0) {
                throw ('{0} include or exclude membership rules could not be matched to collections.' -f $unmapped)
            }
            Write-AuditorLog ('Using {0} (undocumented) for include and exclude membership rules. Limiting collection relationships come from documented collection views.' -f $source)
            return [pscustomobject]@{ Rows = $rows.ToArray(); Available = $true; Source = $source }
        }
        catch {
            Write-AuditorLog ('WARNING: Could not read include and exclude membership rules from {0} (undocumented): {1}.' -f $source, (Get-AuditorExceptionMessage -Exception $_.Exception))
        }
    }
    Write-AuditorLog 'WARNING: No source for include and exclude membership rules could be read. Only documented limiting collection relationships are shown, and live deletion will be blocked.'
    return [pscustomobject]@{ Rows = @(); Available = $false; Source = 'Fallback' }
}

function Read-AuditDeployments {
    param([Parameter(Mandatory)]$Connection)
    $rows = New-Object 'System.Collections.Generic.List[object]'
    try {
        $fields = [ordered]@{
            CollectionID = @('CollectionID')
            SoftwareName = @('SoftwareName', 'DeploymentName', 'Name')
            FeatureType = @('FeatureType')
            DeploymentIntent = @('DeploymentIntent')
            DeploymentTime = @('DeploymentTime')
            AssignmentID = @('AssignmentID')
            OfferID = @('OfferID')
            PackageID = @('PackageID')
        }
        $data = Read-AuditorView -Connection $Connection -View 'v_DeploymentSummary' -Fields $fields -Required @('CollectionID')
        foreach ($d in $data.Rows) {
            $id = Get-AuditorText $d 'CollectionID'
            if (-not $id) { continue }
            $depId = Get-AuditorText $d 'AssignmentID'
            if (-not $depId) { $depId = Get-AuditorText $d 'OfferID' }
            if (-not $depId) { $depId = Get-AuditorText $d 'PackageID' }
            $software = Get-AuditorText $d 'SoftwareName'
            $feature = Get-AuditorInt $d 'FeatureType'
            $intent = Get-AuditorInt $d 'DeploymentIntent'
            $rows.Add([pscustomobject]@{
                    CollectionID = $id
                    SoftwareName = if ($software) { $software } else { $depId }
                    FeatureType = $feature
                    FeatureTypeText = ConvertTo-FeatureTypeText -FeatureType $feature
                    DeploymentIntent = $intent
                    IntentText = ConvertTo-DeploymentIntentText -DeploymentIntent $intent
                    DeploymentTime = Format-AuditTimestamp -Value (Get-AuditorRowValue $d 'DeploymentTime')
                    DeploymentID = $depId
                })
        }
        return [pscustomobject]@{ Rows = $rows.ToArray(); Available = $true }
    }
    catch {
        Write-AuditorLog ('WARNING: Could not read v_DeploymentSummary ({0}).' -f (Get-AuditorExceptionMessage -Exception $_.Exception))
        return [pscustomobject]@{ Rows = @(); Available = $false }
    }
}

function Read-AuditAdminAssignments {
    param(
        [Parameter(Mandatory)]$Connection,
        [AllowEmptyCollection()][object[]]$Collections = @()
    )
    $adminAlternate = @('CollID', 'InternalCollectionID')
    foreach ($c in $Collections) {
        if ([bool](Get-AuditorRowValue -Row $c -Name 'UsesInternalKey')) {
            # Here SiteID is the string collection ID; permissions refer to the internal numeric key.
            break
        }
        if (Get-AuditorText $c 'SiteID') { $adminAlternate = @('SiteID', 'CollID'); break }
    }
    $index = Get-AuditorCollectionIndex -Collections $Collections -AlternateFields $adminAlternate
    $admins = @{}
    try {
        $adminData = Read-AuditorView -Connection $Connection -View 'v_Admins' -Fields ([ordered]@{
                AdminID = @('AdminID')
                LogonName = @('LogonName', 'UserName', 'Name')
            }) -Required @('AdminID', 'LogonName')
        foreach ($a in $adminData.Rows) {
            $admins[('' + (Get-AuditorInt $a 'AdminID'))] = Get-AuditorText $a 'LogonName'
        }

        $permissionFields = [ordered]@{
            AdminID = @('AdminID')
            CollectionID = @('CollectionID', 'CategoryID', 'ScopeID')
            CategoryTypeID = @('CategoryTypeID')
        }
        $permissionParams = @{
            Connection = $Connection
            View = 'V_CategoryPermissions'
            Fields = $permissionFields
            Required = @('AdminID', 'CollectionID')
            Distinct = $true
        }
        if (Get-AuditorColumn -View 'V_CategoryPermissions' -Candidates @('CategoryTypeID')) {
            $permissionParams['FilterField'] = 'CategoryTypeID'
            $permissionParams['FilterValues'] = @(1)
        }
        $permissions = Read-AuditorView @permissionParams

        $rolesById = @{}
        $rolesByName = @{}
        try {
            $roleLookup = @{}
            if (Test-AuditorObject -Name 'v_Roles') {
                try {
                    $roleData = Read-AuditorView -Connection $Connection -View 'v_Roles' -Fields ([ordered]@{
                            RoleID = @('RoleID', 'ID')
                            RoleName = @('RoleName', 'Name')
                        }) -Required @('RoleName')
                    foreach ($r in $roleData.Rows) {
                        $rid = Get-AuditorText $r 'RoleID'
                        if ($rid) { $roleLookup[$rid] = Get-AuditorText $r 'RoleName' }
                    }
                }
                catch {
                    Write-AuditorLog ('WARNING: Could not read role names from v_Roles: {0}.' -f (Get-AuditorExceptionMessage -Exception $_.Exception))
                }
            }
            $scopeData = Read-AuditorView -Connection $Connection -View 'v_SecuredScopePermissions' -Distinct -Fields ([ordered]@{
                    AdminID = @('AdminID')
                    LogonName = @('LogonName', 'UserName')
                    RoleName = @('RoleName')
                    RoleID = @('RoleID')
                })
            foreach ($s in $scopeData.Rows) {
                $role = Get-AuditorText $s 'RoleName'
                $rid = Get-AuditorText $s 'RoleID'
                if (-not $role -and $rid -and $roleLookup.ContainsKey($rid)) { $role = [string]$roleLookup[$rid] }
                if (-not $role) { continue }

                $sid = Get-AuditorText $s 'AdminID'
                $target = $null; $key = ''
                if ($sid) { $target = $rolesById; $key = $sid }
                else {
                    $key = Get-AuditorText $s 'LogonName'
                    if (-not $key) { continue }
                    $target = $rolesByName
                }
                if (-not $target.ContainsKey($key)) {
                    $target[$key] = New-Object 'System.Collections.Generic.List[string]'
                }
                if (-not $target[$key].Contains($role)) { $target[$key].Add($role) }
            }
        }
        catch {
            Write-AuditorLog ('WARNING: Could not read roles from v_SecuredScopePermissions: {0}. Admin assignments from V_CategoryPermissions are still shown.' -f (Get-AuditorExceptionMessage -Exception $_.Exception))
        }

        $rows = New-Object 'System.Collections.Generic.List[object]'
        $seen = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($p in $permissions.Rows) {
            $categoryType = Get-AuditorRowValue $p 'CategoryTypeID'
            if ($null -ne $categoryType -and [int]$categoryType -ne 1) { continue }
            $ref = Get-AuditorText $p 'CollectionID'
            if (-not $ref -or -not $index.ContainsKey($ref)) { continue }
            $id = [string]$index[$ref]
            $adminId = Get-AuditorInt $p 'AdminID'
            $adminKey = '' + $adminId
            $logon = ''
            if ($admins.ContainsKey($adminKey)) { $logon = [string]$admins[$adminKey] }
            if (-not $logon -and $adminId -le 0) { continue }
            if (-not $seen.Add($id + '|' + $adminKey)) { continue }
            $roles = ''
            if ($rolesById.ContainsKey($adminKey)) { $roles = ($rolesById[$adminKey] -join ', ') }
            elseif ($logon -and $rolesByName.ContainsKey($logon)) { $roles = ($rolesByName[$logon] -join ', ') }
            $rows.Add([pscustomobject]@{ CollectionID = $id; AdminID = $adminId; LogonName = $logon; RoleName = $roles })
        }
        if ($rows.Count -eq 0) {
            $collectionPermissionRows = 0
            foreach ($p in $permissions.Rows) {
                $categoryType = Get-AuditorRowValue $p 'CategoryTypeID'
                if ($null -ne $categoryType -and [int]$categoryType -eq 1) { $collectionPermissionRows++ }
            }
            if ($collectionPermissionRows -gt 0) {
                throw ('V_CategoryPermissions returned {0} collection permission rows, but none matched a collection and an administrator.' -f $collectionPermissionRows)
            }
        }
        $source = 'V_CategoryPermissions + v_Admins + v_SecuredScopePermissions'
        Write-AuditorLog ('Read {0} admin scope assignments from {1}.' -f $rows.Count, $source)
        return [pscustomobject]@{ Rows = $rows.ToArray(); Available = $true; Source = $source }
    }
    catch {
        Write-AuditorLog ('WARNING: Could not read documented admin scope views: {0}. Trying vRBAC_Permissions (undocumented).' -f (Get-AuditorExceptionMessage -Exception $_.Exception))
    }

    try {
        $data = Read-AuditorView -Distinct -Connection $Connection -View 'vRBAC_Permissions' -Fields ([ordered]@{
                CollectionID = @('CollectionID', 'CategoryID')
                AdminID = @('AdminID')
                LogonName = @('LogonName')
                RoleName = @('RoleName')
                CategoryTypeID = @('CategoryTypeID')
            }) -Required @('CollectionID') -Undocumented
        $adminsByName = @{}
        foreach ($k in $admins.Keys) {
            if ($admins[$k]) { $adminsByName[[string]$admins[$k]] = [int]$k }
        }
        $rows = New-Object 'System.Collections.Generic.List[object]'
        foreach ($p in $data.Rows) {
            $categoryType = Get-AuditorRowValue $p 'CategoryTypeID'
            if ($null -ne $categoryType -and [int]$categoryType -ne 1) { continue }
            $ref = Get-AuditorText $p 'CollectionID'
            if (-not $ref -or -not $index.ContainsKey($ref)) { continue }
            $logon = Get-AuditorText $p 'LogonName'
            $adminId = Get-AuditorInt $p 'AdminID'
            if ($adminId -le 0 -and $logon -and $adminsByName.ContainsKey($logon)) { $adminId = [int]$adminsByName[$logon] }
            if (-not $logon -and $admins.ContainsKey(('' + $adminId))) { $logon = [string]$admins[('' + $adminId)] }
            if (-not $logon -and $adminId -le 0) { continue }
            $rows.Add([pscustomobject]@{ CollectionID = [string]$index[$ref]; AdminID = $adminId; LogonName = $logon; RoleName = (Get-AuditorText $p 'RoleName') })
        }
        return [pscustomobject]@{ Rows = $rows.ToArray(); Available = $true; Source = 'vRBAC_Permissions (undocumented fallback)' }
    }
    catch {
        Write-AuditorLog ('WARNING: Could not read admin scope fallback: {0}. Deletion with admin scope stripping will be blocked.' -f (Get-AuditorExceptionMessage -Exception $_.Exception))
        return [pscustomobject]@{ Rows = @(); Available = $false; Source = 'Unavailable' }
    }
}

function Read-AuditQueryRules {
    param([Parameter(Mandatory)]$Connection)
    $rows = New-Object 'System.Collections.Generic.List[object]'
    try {
        $data = Read-AuditorView -Connection $Connection -View 'v_CollectionRuleQuery' -Fields ([ordered]@{
                CollectionID = @('CollectionID')
                RuleName = @('RuleName', 'Name', 'QueryName')
                QueryExpression = @('QueryExpression', 'Query')
            }) -Required @('CollectionID', 'QueryExpression')
        foreach ($q in $data.Rows) {
            $id = Get-AuditorText $q 'CollectionID'
            if (-not $id) { continue }
            $rows.Add([pscustomobject]@{
                    CollectionID = $id
                    RuleName = Get-AuditorText $q 'RuleName'
                    QueryExpression = Get-AuditorText $q 'QueryExpression'
                })
        }
        return [pscustomobject]@{ Rows = $rows.ToArray(); Available = $true }
    }
    catch {
        Write-AuditorLog ('WARNING: Could not read v_CollectionRuleQuery ({0}). Query rules will be empty.' -f (Get-AuditorExceptionMessage -Exception $_.Exception))
        return [pscustomobject]@{ Rows = @(); Available = $false }
    }
}

function Read-AuditFolderPaths {
    param([Parameter(Mandatory)]$Connection)
    $map = @{}
    try {
        $folders = Read-AuditorView -Connection $Connection -View 'vSMS_Folders' -Fields ([ordered]@{
                ContainerNodeID = @('ContainerNodeID', 'FolderID')
                ParentContainerNodeID = @('ParentContainerNodeID', 'ParentFolderID')
                ObjectType = @('ObjectType')
                Name = @('Name', 'FolderName')
            }) -Required @('ContainerNodeID', 'ParentContainerNodeID', 'ObjectType', 'Name') -Undocumented -FilterField 'ObjectType' -FilterValues @(5000, 5001)
        $members = Read-AuditorView -Connection $Connection -View 'vFolderMembers' -Fields ([ordered]@{
                InstanceKey = @('InstanceKey', 'CollectionID')
                ContainerNodeID = @('ContainerNodeID', 'FolderID')
                ObjectType = @('ObjectType')
            }) -Required @('InstanceKey', 'ContainerNodeID', 'ObjectType') -Undocumented -FilterField 'ObjectType' -FilterValues @(5000, 5001)
        $nodes = @{}
        foreach ($f in $folders.Rows) {
            $nodes[(Get-AuditorText $f 'ObjectType') + ':' + (Get-AuditorText $f 'ContainerNodeID')] = $f
        }
        foreach ($m in $members.Rows) {
            $id = Get-AuditorText $m 'InstanceKey'
            $type = Get-AuditorText $m 'ObjectType'
            $node = Get-AuditorText $m 'ContainerNodeID'
            $parts = New-Object 'System.Collections.Generic.List[string]'
            $seen = New-Object 'System.Collections.Generic.HashSet[string]'
            while ($node -and $node -ne '0' -and $seen.Add($node)) {
                $key = $type + ':' + $node
                if (-not $nodes.ContainsKey($key)) { break }
                $f = $nodes[$key]
                $parts.Insert(0, (Get-AuditorText $f 'Name'))
                $node = Get-AuditorText $f 'ParentContainerNodeID'
            }
            if ($id -and $parts.Count -gt 0) {
                $map[$id] = Format-CollectionFolderPath -Path ($parts -join '\')
            }
        }
        Write-AuditorLog ('Read {0} folder assignments from vSMS_Folders and vFolderMembers (undocumented).' -f $map.Count)
        return [pscustomobject]@{ Map = $map; Available = $true }
    }
    catch {
        Write-AuditorLog ('WARNING: Could not read folder views vSMS_Folders/vFolderMembers (undocumented) ({0}). Folder paths will be blank.' -f (Get-AuditorExceptionMessage -Exception $_.Exception))
        return [pscustomobject]@{ Map = @{}; Available = $false }
    }
}

function Read-AuditMaintenanceWindows {
    param([Parameter(Mandatory)]$Connection)
    $rows = New-Object 'System.Collections.Generic.List[object]'
    try {
        $data = Read-AuditorView -Connection $Connection -View 'v_ServiceWindow' -Fields ([ordered]@{
                CollectionID = @('CollectionID')
                Name = @('Name', 'ServiceWindowName', 'WindowName')
                Description = @('Description')
                StartTime = @('StartTime')
                Duration = @('Duration')
                IsEnabled = @('IsEnabled')
                ServiceWindowType = @('ServiceWindowType')
            }) -Required @('CollectionID')
        foreach ($w in $data.Rows) {
            $id = Get-AuditorText $w 'CollectionID'
            if (-not $id) { continue }
            $enabled = Get-AuditorRowValue $w 'IsEnabled'
            $enabledText = ''
            if ($null -ne $enabled) { $enabledText = if ([bool]$enabled) { 'Yes' } else { 'No' } }
            $rows.Add([pscustomobject]@{
                    CollectionID = $id
                    Name = Get-AuditorText $w 'Name'
                    Description = Get-AuditorText $w 'Description'
                    StartTime = Format-AuditTimestamp -Value (Get-AuditorRowValue $w 'StartTime')
                    Duration = Get-AuditorText $w 'Duration'
                    Enabled = $enabledText
                    ServiceWindowType = Get-AuditorText $w 'ServiceWindowType'
                })
        }
        return [pscustomobject]@{ Rows = $rows.ToArray(); Available = $true }
    }
    catch {
        Write-AuditorLog ('WARNING: Could not read maintenance windows from v_ServiceWindow: {0}.' -f (Get-AuditorExceptionMessage -Exception $_.Exception))
        return [pscustomobject]@{ Rows = @(); Available = $false }
    }
}

function Read-AuditCollectionSetting {
    param([Parameter(Mandatory)]$Connection)
    $map = @{}
    try {
        $idColumn = Get-AuditorColumn -View 'v_CollectionSettings' -Candidates @('CollectionID')
        if (-not $idColumn) { throw 'v_CollectionSettings has no readable CollectionID column.' }
        $data = Read-AuditorView -Connection $Connection -View 'v_CollectionSettings' -All
        $columns = @($script:auditorSchema['v_CollectionSettings'].Columns)
        foreach ($s in $data.Rows) {
            $id = Get-AuditorText $s $idColumn
            if (-not $id) { continue }
            $list = New-Object 'System.Collections.Generic.List[object]'
            foreach ($column in $columns) {
                if ($column -eq $idColumn) { continue }
                $value = Get-AuditorRowValue $s $column
                if ($null -eq $value) { continue }
                $list.Add([pscustomobject]@{ Name = $column; Value = (Format-AuditorSetting -Value $value) })
            }
            $map[$id] = $list.ToArray()
        }
        return [pscustomobject]@{ Map = $map; Available = $true }
    }
    catch {
        Write-AuditorLog ('WARNING: Could not read v_CollectionSettings: {0}. Collection settings will be empty.' -f (Get-AuditorExceptionMessage -Exception $_.Exception))
        return [pscustomobject]@{ Map = @{}; Available = $false }
    }
}

function Format-AuditorSetting {
    param($Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [DateTime]) { return (Format-AuditTimestamp -Value $Value) }
    return [string]$Value
}

function Get-AuditorFlagToolTip {
    param([AllowEmptyCollection()][string[]]$Flags)
    $map = @{
        'Built-in' = 'Whether the collection is built-in, or was created by an administrator (IsBuiltIn). The default Configuration Manager collections cannot be modified. You can''t delete the collections that are built into Configuration Manager. Collection IDs that start with SMS are also protected from deletion.'
        'Cleanup candidate' = 'Not built-in, 0 members, 0 deployments, not used as a limiting collection or in include/exclude membership rules by another collection, and all values known.'
        'Empty collection' = 'Empty Collections: Lists collections in your environment that have no members.'
        'Incremental updates' = 'Use incremental updates for this collection: Select this option to periodically scan for and update only new or changed resources from the previous collection evaluation. This process is independent of a full collection evaluation. By default, incremental updates occur at 5-minute intervals.'
        'Scheduled full update without query or include/exclude rules' = 'Schedule a full update on this collection: Schedule a regular full evaluation of the collection membership. This collection has no query, include, or exclude membership rules. Use direct rules to choose the users or computers that you want to add to a collection. The membership doesn''t change unless you remove a resource from Configuration Manager.'
        'Query rules without incremental or scheduled updates' = 'Query rule: Dynamically update the membership of a collection based on a query that Configuration Manager runs on a schedule. This collection has query rules, but neither Use incremental updates for this collection nor Schedule a full update on this collection is enabled. Manual (1): An administrator manually triggers a membership update in the Configuration Manager console with Update Membership or with the Invoke-CMCollectionUpdate cmdlet.'
        'No deployments' = 'No deployments: v_DeploymentSummary, which lists all deployments that are currently active at the site, has no deployment targeted to this collection.'
        'Not used as limiting collection or by include/exclude membership rules' = 'No other collection uses this collection as its limiting collection or refers to it using include or exclude membership rules. Dependent collections are collections that the current collection limits, or that refer to the current collection using include or exclude rules.'
        'Not assigned to administrative users' = 'You assign collections to an administrative user. You can also assign collections to limit the administrative scope of the user or group. This collection is not assigned to any administrative user.'
        'Maintenance windows' = 'Use maintenance windows to define when Configuration Manager can run impacting tasks on devices. Includes only maintenance windows defined directly on this collection.'
        'Unknown (Member count)' = 'The member count could not be read. The delete plan blocks this collection.'
        'Unknown (Collection type)' = 'The collection type could not be read. The delete plan blocks this collection.'
        'Unknown (Collection ID)' = 'The collection identifiers in the two collection views conflict, or no string collection ID was found. The delete plan blocks this collection.'
        'Unknown (Limiting collection)' = 'The limiting collection data could not be read or resolved. The delete plan blocks this collection.'
        'Unknown (References)' = 'Cannot determine whether another collection uses this collection as its limiting collection or refers to it in an include or exclude membership rule, because some limiting collection data or membership rules could not be read.'
        'Unknown (Deployments)' = 'Deployments could not be read, so it is unknown whether this collection has deployments.'
        'Unknown (Administrative users)' = 'The assignments of collections to administrative users could not be read.'
        'Unknown (Cleanup candidate)' = 'Cannot determine whether this collection is a cleanup candidate because a required value is unknown.'
    }
    $result = New-Object 'System.Collections.Generic.List[string]'
    foreach ($flag in $Flags) {
        if ($map.ContainsKey($flag)) { $result.Add($flag + ': ' + $map[$flag]) }
    }
    if ($result.Count -eq 0) { return 'No audit flags for this collection.' }
    return ($result -join ([Environment]::NewLine + [Environment]::NewLine))
}

function Get-AuditorRefreshToolTip {
    param([int]$RefreshType)
    switch ($RefreshType) {
        0 { return ('None: The None value (0) is functionally the same as Manual.') }
        1 { return ('Manual: An administrator manually triggers a membership update in the Configuration Manager console or with the Invoke-CMCollectionUpdate cmdlet.') }
        2 { return ('Schedule a full update on this collection: Schedule a regular full evaluation of the collection membership. Periodic (2): The site does a full update on a schedule. It doesn''t use incremental updates.') }
        4 { return ('Use incremental updates for this collection: Select this option to periodically scan for and update only new or changed resources from the previous collection evaluation. This process is independent of a full collection evaluation. By default, incremental updates occur at 5-minute intervals.') }
        6 { return ('Both: A combination of both Periodic and Continuous, with both incremental updates and a full update on a schedule.' + [Environment]::NewLine + 'Use incremental updates for this collection.' + [Environment]::NewLine + 'Schedule a full update on this collection: Schedule a regular full evaluation of the collection membership.') }
        default { return ('Unrecognized RefreshType value: {0}.' -f $RefreshType) }
    }
}


function New-CollectionAuditData {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Collections,
        [AllowEmptyCollection()][object[]]$Dependencies = @(),
        [bool]$DependenciesAvailable = $true,
        [AllowEmptyCollection()][object[]]$Deployments = @(),
        [AllowEmptyCollection()][object[]]$AdminAssignments = @(),
        [AllowEmptyCollection()][object[]]$QueryRules = @(),
        [hashtable]$FolderMap = @{},
        [AllowEmptyCollection()][object[]]$MaintenanceWindows = @(),
        [bool]$MaintenanceWindowsAvailable = $true,
        [hashtable]$SettingsMap = @{},
        [bool]$SettingsAvailable = $true,
        [bool]$DeploymentsAvailable = $true,
        [bool]$AdminAssignmentsAvailable = $true,
        [bool]$QueryRulesAvailable = $true
    )
    $byId = @{}
    foreach ($c in $Collections) {
        $byId[[string]$c.CollectionID] = $c
    }

    # Limiting collection relationships always come from the documented collection views.
    $effectiveDeps = New-Object 'System.Collections.Generic.List[object]'
    $seenLinks = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($c in $Collections) {
        $limitId = [string]$c.LimitToCollectionID
        if (-not [string]::IsNullOrWhiteSpace($limitId) -and $limitId -ne [string]$c.CollectionID) {
            [void]$seenLinks.Add($limitId + '|' + [string]$c.CollectionID + '|1')
            $effectiveDeps.Add([pscustomobject]@{
                    SourceCollectionID = $limitId
                    DependentCollectionID = [string]$c.CollectionID
                    RelationshipType = 1
                })
        }
    }
    if ($DependenciesAvailable) {
        foreach ($d in $Dependencies) {
            if ($null -eq $d) { continue }
            $type = [int]$d.RelationshipType
            if ($type -notin @(2, 3)) { continue }
            $link = [string]$d.SourceCollectionID + '|' + [string]$d.DependentCollectionID + '|' + [string]$type
            if ($seenLinks.Add($link)) { $effectiveDeps.Add($d) }
        }
    }

    # Index collections that use a collection as their limiting collection or reference it in an include/exclude membership rule.
    $dependentsBySource = @{}
    foreach ($d in $effectiveDeps) {
        $src = [string]$d.SourceCollectionID
        $dep = [string]$d.DependentCollectionID
        if (-not $src -or -not $dep -or $src -eq $dep) { continue }
        if (-not $dependentsBySource.ContainsKey($src)) {
            $dependentsBySource[$src] = New-Object 'System.Collections.Generic.List[object]'
        }
        $depName = if ($byId.ContainsKey($dep)) { [string]$byId[$dep].Name } else { $dep }
        $dependentsBySource[$src].Add([pscustomobject]@{
                SourceCollectionID = $src
                DependentCollectionID = $dep
                DependentCollectionName = $depName
                RelationshipType = [int]$d.RelationshipType
                RelationshipTypeText = ConvertTo-RelationshipTypeText -RelationshipType ([int]$d.RelationshipType)
            })
    }

    # Collections that own include or exclude membership rules.
    $includeExcludeOwners = @{}
    $queryOwners = @{}
    if ($DependenciesAvailable) {
        foreach ($d in $Dependencies) {
            if ($null -eq $d) { continue }
            if ([int]$d.RelationshipType -in @(2, 3)) {
                $includeExcludeOwners[[string]$d.DependentCollectionID] = $true
            }
        }
    }
    if ($QueryRulesAvailable) {
        $queryIndex = Get-AuditorCollectionIndex -Collections $Collections
        foreach ($q in $QueryRules) {
            if ($null -eq $q) { continue }
            $qid = [string]$q.CollectionID
            if ($queryIndex.ContainsKey($qid)) { $qid = [string]$queryIndex[$qid] }
            $queryOwners[$qid] = $true
        }
    }

    $deploymentsByColl = @{}
    foreach ($dp in $Deployments) {
        $id = [string]$dp.CollectionID
        if (-not $deploymentsByColl.ContainsKey($id)) {
            $deploymentsByColl[$id] = New-Object 'System.Collections.Generic.List[object]'
        }
        $deploymentsByColl[$id].Add($dp)
    }

    $adminsByColl = @{}
    $uniqueAdminCountByColl = @{}
    foreach ($a in $AdminAssignments) {
        $id = [string]$a.CollectionID
        if (-not $adminsByColl.ContainsKey($id)) {
            $adminsByColl[$id] = New-Object 'System.Collections.Generic.List[object]'
            $uniqueAdminCountByColl[$id] = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([System.StringComparer]::OrdinalIgnoreCase)
        }
        $adminsByColl[$id].Add($a)
        $key = if (-not [string]::IsNullOrWhiteSpace([string]$a.LogonName)) { [string]$a.LogonName } else { 'ID:' + [string]$a.AdminID }
        [void]$uniqueAdminCountByColl[$id].Add($key)
    }

    $queriesByColl = @{}
    foreach ($q in $QueryRules) {
        $id = [string]$q.CollectionID
        if (-not $queriesByColl.ContainsKey($id)) {
            $queriesByColl[$id] = New-Object 'System.Collections.Generic.List[object]'
        }
        $queriesByColl[$id].Add($q)
    }

    $windowsByColl = @{}
    foreach ($w in $MaintenanceWindows) {
        if ($null -eq $w) { continue }
        $wid = [string]$w.CollectionID
        if (-not $windowsByColl.ContainsKey($wid)) {
            $windowsByColl[$wid] = New-Object 'System.Collections.Generic.List[object]'
        }
        $windowsByColl[$wid].Add($w)
    }
    $windowsMap = @{}
    foreach ($k in $windowsByColl.Keys) { $windowsMap[$k] = $windowsByColl[$k].ToArray() }

    $rows = New-Object 'System.Collections.Generic.List[object]'
    $incrementalTotal = 0
    $orphanedTotal = 0
    $unknownLimits = New-Object 'System.Collections.Generic.List[string]'
    foreach ($c in $Collections) {
        if (@((Get-AuditorText $c 'UnknownFields') -split ', ') -contains 'LimitToCollectionID') {
            $unknownLimits.Add([string]$c.CollectionID)
        }
    }

    foreach ($c in $Collections) {
        $id = [string]$c.CollectionID
        $builtInValue = Get-AuditorRowValue -Row $c -Name 'IsBuiltInValue'
        $isBuiltIn = ($null -ne $builtInValue -and [bool]$builtInValue) -or $id.StartsWith('SMS', [System.StringComparison]::OrdinalIgnoreCase)
        $unknownText = Get-AuditorText $c 'UnknownFields'
        $unknown = @($unknownText -split ', ' | Where-Object { $_ })
        $isEmpty = (($unknown -notcontains 'MemberCount') -and ([int]$c.MemberCount -eq 0))
        $isIncremental = ([int]$c.RefreshTypeCode -in @(4, 6))
        if ($isIncremental) { $incrementalTotal++ }

        $depList = if ($dependentsBySource.ContainsKey($id)) { @($dependentsBySource[$id].ToArray()) } else { @() }
        $deployCount = if ($deploymentsByColl.ContainsKey($id)) { $deploymentsByColl[$id].Count } else { 0 }
        $adminCount = if ($uniqueAdminCountByColl.ContainsKey($id)) { $uniqueAdminCountByColl[$id].Count } else { 0 }

        # Count distinct referencing collections (one collection can reference another in more than one way).
        $distinctDeps = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($dl in $depList) { [void]$distinctDeps.Add([string]$dl.DependentCollectionID) }
        $depCount = $distinctDeps.Count

        $noDeployments = ($DeploymentsAvailable -and $deployCount -eq 0)
        $noDependents = ($DependenciesAvailable -and $depCount -eq 0)
        $noAdminRefs = ($AdminAssignmentsAvailable -and $adminCount -eq 0)
        $looksOrphaned = (-not $isBuiltIn -and $isEmpty -and $noDeployments -and $noDependents -and $unknown.Count -eq 0)
        if ($unknownLimits.Count -gt 0 -and $depCount -eq 0) {
            $looksOrphaned = $false
            $noDependents = $false
        }
        $cleanupUnknown = ($unknown.Count -gt 0 -or -not $DeploymentsAvailable -or (-not $DependenciesAvailable -and $depCount -eq 0) -or ($unknownLimits.Count -gt 0 -and $depCount -eq 0))
        if ($looksOrphaned) { $orphanedTotal++ }

        $isScheduledWithoutRules = $false
        $scheduledWithoutRulesDetails = 'Unknown'
        if (-not $isBuiltIn -and ($unknown -notcontains 'CollectionID') -and ($unknown -notcontains 'CollectionType') -and [int]$c.CollectionTypeCode -in @(1, 2) -and [int]$c.RefreshTypeCode -in @(2, 6)) {
            if ($queryOwners.ContainsKey($id) -or $includeExcludeOwners.ContainsKey($id)) {
                $scheduledWithoutRulesDetails = 'No'
            }
            elseif ($QueryRulesAvailable -and $DependenciesAvailable) {
                $isScheduledWithoutRules = $true
                $scheduledWithoutRulesDetails = 'Yes'
            }
        }
        else {
            $scheduledWithoutRulesDetails = 'No'
        }

        $hasQueryRules = ($QueryRulesAvailable -and $queryOwners.ContainsKey($id))
        $manualQueryEligible = (-not $isBuiltIn -and ($unknown -notcontains 'CollectionID') -and ($unknown -notcontains 'CollectionType') -and [int]$c.CollectionTypeCode -in @(1, 2))
        $isManualQuery = $false
        $manualQueryDetails = 'No'
        if ($manualQueryEligible -and [int]$c.RefreshTypeCode -eq 1) {
            if (-not $QueryRulesAvailable) {
                $manualQueryDetails = 'Unknown'
            }
            elseif ($hasQueryRules) {
                $isManualQuery = $true
                $manualQueryDetails = 'Yes'
            }
        }

        $flags = New-Object 'System.Collections.Generic.List[string]'
        if ($isBuiltIn) { $flags.Add('Built-in') }
        if ($looksOrphaned) { $flags.Add('Cleanup candidate') }
        if ($isEmpty) { $flags.Add('Empty collection') }
        if ($isIncremental) { $flags.Add('Incremental updates') }
        if ($isScheduledWithoutRules) { $flags.Add('Scheduled full update without query or include/exclude rules') }
        if ($isManualQuery) { $flags.Add('Query rules without incremental or scheduled updates') }
        if ($noDeployments) { $flags.Add('No deployments') }
        if ($noDependents) { $flags.Add('Not used as limiting collection or by include/exclude membership rules') }
        if ($noAdminRefs) { $flags.Add('Not assigned to administrative users') }
        if ($unknown -contains 'MemberCount') { $flags.Add('Unknown (Member count)') }
        if ($unknown -contains 'CollectionType') { $flags.Add('Unknown (Collection type)') }
        if ($unknown -contains 'CollectionID') { $flags.Add('Unknown (Collection ID)') }
        if ($unknown -contains 'LimitToCollectionID') { $flags.Add('Unknown (Limiting collection)') }
        if ((-not $DependenciesAvailable -or $unknownLimits.Count -gt 0) -and $depCount -eq 0) {
            $flags.Add('Unknown (References)')
        }
        if (-not $DeploymentsAvailable) { $flags.Add('Unknown (Deployments)') }
        if (-not $AdminAssignmentsAvailable) { $flags.Add('Unknown (Administrative users)') }
        if ($cleanupUnknown -and -not $isBuiltIn) { $flags.Add('Unknown (Cleanup candidate)') }

        $lastChange = Format-AuditTimestamp -Value (Get-AuditorRowValue -Row $c -Name 'LastChangeTime')
        if (-not $lastChange -and $SettingsMap.ContainsKey($id)) {
            foreach ($setting in @($SettingsMap[$id])) {
                if ([string]$setting.Name -in @('LastChangeTime', 'LastModificationTime', 'LastModifiedTime', 'LastModified')) {
                    $lastChange = [string]$setting.Value
                    break
                }
            }
        }
        $lastActivity = Format-AuditTimestamp -Value $c.LastRefreshTime
        if (-not $lastActivity) { $lastActivity = $lastChange }
        if (-not $lastActivity) {
            $lastActivity = Format-AuditTimestamp -Value $c.LastMemberChangeTime
        }
        $windowCount = if ($windowsMap.ContainsKey($id)) { @($windowsMap[$id]).Count } else { 0 }
        if ($windowCount -gt 0) { $flags.Add('Maintenance windows') }
        $limitText = if (-not [string]::IsNullOrWhiteSpace([string]$c.LimitToCollectionName)) {
            [string]$c.LimitToCollectionName
        }
        elseif (-not [string]::IsNullOrWhiteSpace([string]$c.LimitToCollectionID)) {
            [string]$c.LimitToCollectionID
        }
        else { '' }

        if ($unknown -contains 'LimitToCollectionID') { $limitText = 'Unknown' }
        $folder = if ($FolderMap.ContainsKey($id)) { Format-CollectionFolderPath -Path ([string]$FolderMap[$id]) } else { '' }

        $rows.Add([pscustomobject]@{
                Selected = $false
                CollectionID = $id
                Name = [string]$c.Name
                CollectionType = $(if ($unknown -contains 'CollectionType') { 'Unknown' } else { ConvertTo-CollectionTypeText -CollectionType ([int]$c.CollectionTypeCode) })
                UnknownFields = $unknownText
                CollectionTypeCode = [int]$c.CollectionTypeCode
                FolderPath = $folder
                MemberCount = $(if ($unknown -contains 'MemberCount') { $null } else { [int]$c.MemberCount })
                RefreshTypeCode = [int]$c.RefreshTypeCode
                RefreshTypeText = ConvertTo-RefreshTypeText -RefreshType ([int]$c.RefreshTypeCode)
                LastActivityTime = $lastActivity
                LastRefreshTime = Format-AuditTimestamp -Value $c.LastRefreshTime
                LastChangeTime = $lastChange
                MaintenanceWindowCount = $windowCount
                LimitToCollectionID = [string]$c.LimitToCollectionID
                LimitToCollectionName = [string]$c.LimitToCollectionName
                LimitingCollection = $limitText
                DeploymentCount = $deployCount
                AdminUserCount = $adminCount
                DependentCount = $depCount
                IsBuiltIn = $isBuiltIn
                IsEmpty = $isEmpty
                IsIncremental = $isIncremental
                IsScheduledWithoutRules = $isScheduledWithoutRules
                ScheduledWithoutRulesDetails = $scheduledWithoutRulesDetails
                IsManualQuery = $isManualQuery
                ManualQueryDetails = $manualQueryDetails
                HasQueryRulesForManualFlag = ($hasQueryRules -and $manualQueryEligible)
                NoDeployments = $noDeployments
                NoDependents = $noDependents
                NoAdminRefs = $noAdminRefs
                LooksOrphaned = $looksOrphaned
                FlagsText = ($flags -join ', ')
                FlagsToolTip = $(Get-AuditorFlagToolTip -Flags $flags.ToArray())
                RefreshTypeToolTip = $(Get-AuditorRefreshToolTip -RefreshType ([int]$c.RefreshTypeCode))
            })
    }

    $depsMap = @{}
    foreach ($k in $dependentsBySource.Keys) { $depsMap[$k] = $dependentsBySource[$k].ToArray() }
    $deploysMap = @{}
    foreach ($k in $deploymentsByColl.Keys) { $deploysMap[$k] = $deploymentsByColl[$k].ToArray() }
    $adminsMap = @{}
    foreach ($k in $adminsByColl.Keys) { $adminsMap[$k] = $adminsByColl[$k].ToArray() }
    $queriesMap = @{}
    foreach ($k in $queriesByColl.Keys) { $queriesMap[$k] = $queriesByColl[$k].ToArray() }

    return [pscustomobject]@{
        Rows = $rows.ToArray()
        DependentsBySource = $depsMap
        DeploymentsByCollection = $deploysMap
        AdminsByCollection = $adminsMap
        QueriesByCollection = $queriesMap
        MaintenanceWindowsByCollection = $windowsMap
        MaintenanceWindowsAvailable = $MaintenanceWindowsAvailable
        SettingsByCollection = $SettingsMap
        SettingsAvailable = $SettingsAvailable
        EffectiveDependencies = $effectiveDeps.ToArray()
        IncrementalCount = $incrementalTotal
        OrphanedCount = $orphanedTotal
        UnknownLimitingCollections = $unknownLimits.ToArray()
    }
}

function Read-FullCollectionAudit {
    param(
        [Parameter(Mandatory)][string]$SqlServer,
        [Parameter(Mandatory)][string]$DatabaseName
    )
    $conn = Open-AuditorSqlConnection -SqlServer $SqlServer -DatabaseName $DatabaseName
    try {
        $collections = @(Read-AuditCollections -Connection $conn)
        $deps = Read-AuditDependencies -Connection $conn -Collections $collections
        $deploys = Read-AuditDeployments -Connection $conn
        $admins = Read-AuditAdminAssignments -Connection $conn -Collections $collections
        $queries = Read-AuditQueryRules -Connection $conn
        $folders = Read-AuditFolderPaths -Connection $conn
        $windows = Read-AuditMaintenanceWindows -Connection $conn
        $settings = Read-AuditCollectionSetting -Connection $conn
    }
    finally {
        $conn.Dispose()
    }

    Write-AuditorLog -Stage -Message 'Building audit flags and indexing limiting collection and include/exclude membership rule references.'
    $auditParams = @{
        Collections = $collections
        Dependencies = $deps.Rows
        DependenciesAvailable = ([bool]$deps.Available)
        Deployments = $deploys.Rows
        AdminAssignments = $admins.Rows
        QueryRules = $queries.Rows
        QueryRulesAvailable = ([bool]$queries.Available)
        FolderMap = $folders.Map
        MaintenanceWindows = $windows.Rows
        MaintenanceWindowsAvailable = ([bool]$windows.Available)
        SettingsMap = $settings.Map
        SettingsAvailable = ([bool]$settings.Available)
        DeploymentsAvailable = ([bool]$deploys.Available)
        AdminAssignmentsAvailable = ([bool]$admins.Available)
    }
    $audit = New-CollectionAuditData @auditParams

    $audit | Add-Member -NotePropertyName DependenciesSource -NotePropertyValue ([string]$deps.Source) -Force
    $audit | Add-Member -NotePropertyName AdminsSource -NotePropertyValue ([string]$admins.Source) -Force
    $warnings = New-Object 'System.Collections.Generic.List[string]'
    if (-not $deps.Available) { $warnings.Add('Include/exclude membership rules unavailable') }
    if (-not $admins.Available) { $warnings.Add('Admin scopes unavailable') }
    if (-not $deploys.Available) { $warnings.Add('Deployments unavailable') }
    if (-not $windows.Available) { $warnings.Add('Maintenance windows unavailable') }
    if (-not $settings.Available) { $warnings.Add('Collection settings unavailable') }
    if (-not $queries.Available) { $warnings.Add('Query rules unavailable') }
    if (-not $folders.Available) { $warnings.Add('Folders unavailable') }
    $unknownCount = @($audit.Rows | Where-Object { Get-AuditorText $_ 'UnknownFields' }).Count
    if ($unknownCount -gt 0) { $warnings.Add(('{0} collection(s) have unknown data' -f $unknownCount)) }
    $audit | Add-Member -NotePropertyName Warnings -NotePropertyValue ($warnings -join ', ') -Force
    $audit | Add-Member -NotePropertyName MembershipRulesAvailable -NotePropertyValue ([bool]$deps.Available) -Force
    $audit | Add-Member -NotePropertyName AdminScopesAvailable -NotePropertyValue ([bool]$admins.Available) -Force
    $audit | Add-Member -NotePropertyName DeploymentsAvailable -NotePropertyValue ([bool]$deploys.Available) -Force
    $audit | Add-Member -NotePropertyName FoldersAvailable -NotePropertyValue ([bool]$folders.Available) -Force
    return $audit
}

function New-CollectionDeletePlan {
    param(
        [Parameter(Mandatory)]$AuditData,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$SelectedIds,
        [switch]$IncludeExternalDependents,
        [switch]$StripAdminScopes,
        [switch]$RemoveMembershipRules
    )
    $rowById = @{}
    foreach ($row in @($AuditData.Rows)) {
        $rowById[[string]$row.CollectionID] = $row
    }

    $selectedSet = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($id in $SelectedIds) {
        if (-not [string]::IsNullOrWhiteSpace($id) -and $rowById.ContainsKey($id)) {
            [void]$selectedSet.Add($id)
        }
    }

    $targetSet = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($id in $selectedSet) { [void]$targetSet.Add($id) }

    # Optionally add non-built-in referencing collections outside the selection, transitively.
    if ($IncludeExternalDependents) {
        $queue = New-Object 'System.Collections.Generic.Queue[string]'
        foreach ($id in $selectedSet) { $queue.Enqueue($id) }
        while ($queue.Count -gt 0) {
            $current = $queue.Dequeue()
            if (-not $AuditData.DependentsBySource.ContainsKey($current)) { continue }
            foreach ($dep in @($AuditData.DependentsBySource[$current])) {
                if ($RemoveMembershipRules -and [int]$dep.RelationshipType -in @(2, 3)) { continue }
                $depId = [string]$dep.DependentCollectionID
                if ($depId.StartsWith('SMS', [System.StringComparison]::OrdinalIgnoreCase)) { continue }
                if ($rowById.ContainsKey($depId) -and $rowById[$depId].IsBuiltIn) { continue }
                if ($rowById.ContainsKey($depId) -and $targetSet.Add($depId)) {
                    $queue.Enqueue($depId)
                }
            }
        }
    }

    # First pass: block built-in collections and collections referenced outside the plan.
    $blockersById = @{}
    foreach ($id in $targetSet) {
        $blockers = New-Object 'System.Collections.Generic.List[string]'
        $row = $rowById[$id]
        if ($row.IsBuiltIn) {
            $blockers.Add('Built-in collection cannot be deleted')
        }
        $unknown = Get-AuditorText $row 'UnknownFields'
        if ($unknown) {
            $blockers.Add(('Cannot delete: missing or unresolved collection data ({0}); reload the audit after correcting the data' -f $unknown))
        }
        if ($AuditData.DependentsBySource.ContainsKey($id)) {
            foreach ($dep in @($AuditData.DependentsBySource[$id])) {
                $depId = [string]$dep.DependentCollectionID
                if (-not $targetSet.Contains($depId)) {
                    if ($RemoveMembershipRules -and [int]$dep.RelationshipType -in @(2, 3)) {
                        if ($rowById.ContainsKey($depId)) {
                            $outside = $rowById[$depId]
                            $outsideType = Get-AuditorText $outside 'CollectionType'
                            if (-not $outside.IsBuiltIn -and -not $depId.StartsWith('SMS', [System.StringComparison]::OrdinalIgnoreCase) -and $outsideType -in @('Device', 'User')) {
                                if ((Get-AuditorText $outside 'UnknownFields') -notmatch 'CollectionID') { continue }
                            }
                        }
                    }
                    $blockers.Add(('Referenced by collection outside plan: {0} ({1}) [{2}]' -f $dep.DependentCollectionName, $depId, $dep.RelationshipTypeText))
                }
            }
        }
        $rulesAvailable = Get-AuditorRowValue -Row $AuditData -Name 'MembershipRulesAvailable'
        if ($null -ne $rulesAvailable -and -not [bool]$rulesAvailable) {
            $blockers.Add('Include/exclude membership rules could not be read; reload the audit before deleting')
        }
        $scopesAvailable = Get-AuditorRowValue -Row $AuditData -Name 'AdminScopesAvailable'
        if ($StripAdminScopes -and $null -ne $scopesAvailable -and -not [bool]$scopesAvailable) {
            $blockers.Add('Admin scope assignments could not be read; reload the audit before stripping them')
        }
        $blockersById[$id] = $blockers
    }

    # Propagate blocks: if collection B references A and B is blocked, A cannot be deleted either.
    $changed = $true
    while ($changed) {
        $changed = $false
        foreach ($id in $targetSet) {
            if ($blockersById[$id].Count -gt 0) { continue }
            if (-not $AuditData.DependentsBySource.ContainsKey($id)) { continue }
            foreach ($dep in @($AuditData.DependentsBySource[$id])) {
                $depId = [string]$dep.DependentCollectionID
                if ($targetSet.Contains($depId) -and $blockersById[$depId].Count -gt 0) {
                    $blockersById[$id].Add(('Referenced by blocked collection: {0} ({1}) [{2}]' -f $dep.DependentCollectionName, $depId, $dep.RelationshipTypeText))
                    $changed = $true
                }
            }
        }
    }

    # Delete referencing collections BEFORE the collections they reference.
    $deletable = New-Object 'System.Collections.Generic.List[string]'
    $blocked = New-Object 'System.Collections.Generic.List[string]'
    foreach ($id in ($targetSet | Sort-Object)) {
        if ($blockersById[$id].Count -eq 0) { $deletable.Add($id) }
        else { $blocked.Add($id) }
    }

    $deletableSet = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($id in $deletable) { [void]$deletableSet.Add($id) }

    # Edge: referencing collection -> referenced collection (referencing collection must come first).
    # In-degree of node X = number of deletable referencing collections that must be deleted before X.
    $inDegree = @{}
    $sourcesOf = @{}
    foreach ($id in $deletable) {
        $inDegree[$id] = 0
        $sourcesOf[$id] = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([System.StringComparer]::OrdinalIgnoreCase)
    }
    foreach ($src in $deletable) {
        if (-not $AuditData.DependentsBySource.ContainsKey($src)) { continue }
        $seenDeps = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($dep in @($AuditData.DependentsBySource[$src])) {
            $depId = [string]$dep.DependentCollectionID
            if ($deletableSet.Contains($depId) -and $depId -ne $src -and $seenDeps.Add($depId)) {
                $inDegree[$src] = [int]$inDegree[$src] + 1
                [void]$sourcesOf[$depId].Add($src)
            }
        }
    }

    $orderedDeletable = New-Object 'System.Collections.Generic.List[string]'
    $ready = New-Object 'System.Collections.Generic.List[string]'
    foreach ($id in $deletable) {
        if ($inDegree[$id] -eq 0) { $ready.Add($id) }
    }
    while ($ready.Count -gt 0) {
        $ready.Sort()
        $next = $ready[0]
        $ready.RemoveAt(0)
        $orderedDeletable.Add($next)
        foreach ($src in $sourcesOf[$next]) {
            $inDegree[$src] = [int]$inDegree[$src] - 1
            if ($inDegree[$src] -eq 0) { $ready.Add($src) }
        }
    }
    # If limiting collection relationships or include/exclude membership rules form cycles, append remaining IDs for retry rounds.
    foreach ($id in $deletable) {
        if (-not $orderedDeletable.Contains($id)) { $orderedDeletable.Add($id) }
    }

    $plan = New-Object 'System.Collections.Generic.List[object]'
    $order = 0
    $allOrdered = @($orderedDeletable) + @($blocked)

    foreach ($id in $allOrdered) {
        $row = $rowById[$id]
        $canDelete = ($blockersById[$id].Count -eq 0)
        if ($canDelete) { $order++ }

        # Deduplicate admin users per collection for removal.
        $uniqueAdmins = New-Object 'System.Collections.Generic.List[object]'
        $seenAdmins = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([System.StringComparer]::OrdinalIgnoreCase)
        if ($AuditData.AdminsByCollection.ContainsKey($id)) {
            foreach ($a in @($AuditData.AdminsByCollection[$id])) {
                $key = if (-not [string]::IsNullOrWhiteSpace([string]$a.LogonName)) { [string]$a.LogonName } else { 'ID:' + [string]$a.AdminID }
                if ($seenAdmins.Add($key)) {
                    $uniqueAdmins.Add([pscustomobject]@{ AdminID = [int]$a.AdminID; LogonName = [string]$a.LogonName })
                }
            }
        }
        $adminNames = @($uniqueAdmins | ForEach-Object { if ($_.LogonName) { $_.LogonName } else { 'AdminID ' + $_.AdminID } })
        $adminSummary = if ($uniqueAdmins.Count -eq 0) { 'None' }
        elseif ($StripAdminScopes) { ('{0}: {1}' -f $uniqueAdmins.Count, ($adminNames -join ', ')) }
        else { ('{0} (not stripping): {1}' -f $uniqueAdmins.Count, ($adminNames -join ', ')) }

        $deploys = @(if ($AuditData.DeploymentsByCollection.ContainsKey($id)) { $AuditData.DeploymentsByCollection[$id] })
        $deployNames = @($deploys | ForEach-Object { [string]$_.SoftwareName } | Select-Object -Unique)
        $deploySummary = if ($deploys.Count -eq 0) { 'None' } else { ('{0}: {1}' -f $deploys.Count, ($deployNames -join ', ')) }

        $planWarnings = New-Object 'System.Collections.Generic.List[string]'
        $windowCount = 0
        $allWindows = Get-AuditorRowValue -Row $AuditData -Name 'MaintenanceWindowsByCollection'
        if ($null -ne $allWindows -and $allWindows.ContainsKey($id)) {
            $windowNames = New-Object 'System.Collections.Generic.List[string]'
            foreach ($w in @($allWindows[$id])) {
                $windowCount++
                $wn = [string]$w.Name
                if (-not $wn) { $wn = [string]$w.Description }
                if (-not $wn) { $wn = 'Unnamed maintenance window' }
                $windowNames.Add($wn)
            }
            if ($windowCount -gt 0) {
                $planWarnings.Add(('Warning: {0} maintenance window(s) will be removed: {1}' -f $windowCount, ($windowNames -join ', ')))
            }
        }
        $windowsAvailable = Get-AuditorRowValue -Row $AuditData -Name 'MaintenanceWindowsAvailable'
        if ($null -ne $windowsAvailable -and -not [bool]$windowsAvailable) {
            $planWarnings.Add('Warning: Maintenance windows could not be read')
        }
        $deploymentsAvailable = Get-AuditorRowValue -Row $AuditData -Name 'DeploymentsAvailable'
        if ($null -ne $deploymentsAvailable -and -not [bool]$deploymentsAvailable) {
            $planWarnings.Add('Warning: Deployments could not be read')
            $deploySummary = 'Unavailable'
        }
        $unknownLimits = Get-AuditorRowValue -Row $AuditData -Name 'UnknownLimitingCollections'
        if ($null -ne $unknownLimits -and @($unknownLimits).Count -gt 0) {
            $planWarnings.Add(('Warning: {0} collection(s) have an unknown limiting collection and might use this collection as their limiting collection' -f @($unknownLimits).Count))
        }
        $scopesAvailable = Get-AuditorRowValue -Row $AuditData -Name 'AdminScopesAvailable'
        if ($null -ne $scopesAvailable -and -not [bool]$scopesAvailable) {
            $planWarnings.Add('Warning: Admin scope assignments could not be read')
            $adminSummary = 'Unavailable'
        }

        $ruleRemovals = New-Object 'System.Collections.Generic.List[object]'
        $referencingInPlan = New-Object 'System.Collections.Generic.List[string]'
        if ($RemoveMembershipRules -and $AuditData.DependentsBySource.ContainsKey($id)) {
            $seenRules = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($dep in @($AuditData.DependentsBySource[$id])) {
                $depId = [string]$dep.DependentCollectionID
                if ($targetSet.Contains($depId)) {
                    if (-not $referencingInPlan.Contains($depId)) { $referencingInPlan.Add($depId) }
                    continue
                }
                $ruleType = [int]$dep.RelationshipType
                if (-not $canDelete -or $ruleType -notin @(2, 3)) { continue }
                if (-not $seenRules.Add($depId + '|' + $ruleType)) { continue }
                $outside = $rowById[$depId]
                $outsideType = [string]$outside.CollectionType
                $kind = if ($ruleType -eq 2) { 'Include' } else { 'Exclude' }
                $command = 'Remove-CM' + $outsideType + 'Collection' + $kind + 'MembershipRule'
                $description = ('Remove {0} membership rule for {1} ({2}) from {3} ({4})' -f $kind.ToLowerInvariant(), $row.Name, $id, $outside.Name, $depId)
                $warn = $false
                if ($ruleType -eq 3) {
                    $memberValue = Get-AuditorRowValue -Row $row -Name 'MemberCount'
                    $memberNumber = 0
                    $memberKnown = ($null -ne $memberValue -and [int]::TryParse([string]$memberValue, [ref]$memberNumber))
                    $rowUnknown = (Get-AuditorText $row 'UnknownFields') -split ', '
                    if (-not $memberKnown -or $memberNumber -ne 0 -or $rowUnknown -contains 'MemberCount') {
                        $warn = $true
                        $planWarnings.Add(('Warning: {0}. When you remove an exclude membership rule from a collection, resources may become members of the collection. This action can cause any software or configuration deployment to apply to resources in the previously excluded collection.' -f $description))
                    }
                }
                $ruleRemovals.Add([pscustomobject]@{
                        CollectionID = $depId
                        CollectionName = [string]$outside.Name
                        ReferencedCollectionID = $id
                        RelationshipType = $ruleType
                        Command = $command
                        Description = $description
                        IsWarning = $warn
                        Status = 'Planned'
                        Error = ''
                    })
            }
        }
        $ruleTexts = @($ruleRemovals | ForEach-Object { $_.Description })

        $sourceLabel = if ($selectedSet.Contains($id)) { 'Selected' } else { 'Auto-added referencing collection' }
        $plan.Add([pscustomobject]@{
                Order = if ($canDelete) { $order } else { 0 }
                CollectionID = $id
                Name = [string]$row.Name
                CollectionType = [string]$row.CollectionType
                Source = $sourceLabel
                CanDelete = $canDelete
                AdminUsers = $uniqueAdmins.ToArray()
                AdminCount = $uniqueAdmins.Count
                AdminSummary = $adminSummary
                Deployments = $deploys
                DeploymentCount = $deploys.Count
                DeploymentSummary = $deploySummary
                Blockers = $blockersById[$id].ToArray()
                BlockersText = ($blockersById[$id] -join '; ')
                Warnings = ($planWarnings -join '; ')
                MaintenanceWindowCount = $windowCount
                MembershipRuleRemovals = $ruleRemovals.ToArray()
                MembershipRuleRemovalsText = ($ruleTexts -join '; ')
                ReferencingCollectionIDs = $referencingInPlan.ToArray()
                Status = if ($canDelete) { 'Ready' } else { 'Blocked' }
            })
    }

    return $plan.ToArray()
}

function Get-AuditorPlanRuleRemoval {
    param($Item)
    $value = Get-AuditorRowValue -Row $Item -Name 'MembershipRuleRemovals'
    if ($null -ne $value) {
        foreach ($rule in $value) {
            if ($null -ne $rule) { $rule }
        }
    }
}

function ConvertTo-AuditorRuleRemovalText {
    param($Item)
    $texts = New-Object 'System.Collections.Generic.List[string]'
    foreach ($rule in @(Get-AuditorPlanRuleRemoval -Item $Item)) {
        if ($null -eq $rule) { continue }
        $text = [string]$rule.Description + ' [' + [string]$rule.Status
        if ($rule.Error) { $text += ': ' + [string]$rule.Error }
        $texts.Add($text + ']')
    }
    $Item.MembershipRuleRemovalsText = ($texts -join '; ')
}

function Invoke-AuditorRuleBlock {
    param($Item, [string]$Reason)
    $Item.CanDelete = $false
    $Item.Status = 'Blocked'
    $existing = @(@($Item.Blockers) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    $Item.Blockers = [string[]]@($existing + $Reason)
    $Item.BlockersText = ($Item.Blockers -join '; ')
    foreach ($rule in @(Get-AuditorPlanRuleRemoval -Item $Item)) {
        if ($null -ne $rule -and $rule.Status -eq 'Planned') { $rule.Status = 'Not removed' }
    }
    if ($null -ne (Get-AuditorRowValue -Row $Item -Name 'MembershipRuleRemovals')) {
        ConvertTo-AuditorRuleRemovalText -Item $Item
    }
    Write-AuditorLog ('SKIP {0} ({1}): {2}' -f $Item.Name, $Item.CollectionID, $Reason)
}

function Invoke-AuditorRuleBlockPropagation {
    param($Pending, $RuleBlocked)
    $changed = $true
    while ($changed) {
        $changed = $false
        foreach ($candidate in $Pending) {
            $candidateId = [string]$candidate.CollectionID
            if ($RuleBlocked.Contains($candidateId)) { continue }
            $refs = Get-AuditorRowValue -Row $candidate -Name 'ReferencingCollectionIDs'
            if ($null -eq $refs) { continue }
            foreach ($refId in @($refs)) {
                if ($RuleBlocked.Contains([string]$refId)) {
                    [void]$RuleBlocked.Add($candidateId)
                    Invoke-AuditorRuleBlock -Item $candidate -Reason ('Referenced by blocked collection {0}; membership rule removal did not complete' -f $refId)
                    $changed = $true
                    break
                }
            }
        }
    }
}

function Invoke-AuditorPlanAdminRemoval {
    param($Item, [switch]$StripAdminScopes, $StrippedPairs, $Counts)
    $id = [string]$Item.CollectionID
        if ($StripAdminScopes -and $Item.AdminCount -gt 0) {
            foreach ($admin in @($Item.AdminUsers)) {
                $adminLabel = if (-not [string]::IsNullOrWhiteSpace([string]$admin.LogonName)) { [string]$admin.LogonName } else { 'AdminID ' + [string]$admin.AdminID }
                $pairKey = $id + '|' + $adminLabel
                if ($StrippedPairs.Contains($pairKey)) { continue }
                try {
                    Write-AuditorLog -Stage -Message ('Removing collection {0} from admin {1}.' -f $id, $adminLabel)
                    if (-not [string]::IsNullOrWhiteSpace([string]$admin.LogonName)) {
                        Remove-CMCollectionFromAdministrativeUser -CollectionId $id -UserName ([string]$admin.LogonName) -Force -ErrorAction Stop
                    }
                    else {
                        Remove-CMCollectionFromAdministrativeUser -CollectionId $id -UserId ([int]$admin.AdminID) -Force -ErrorAction Stop
                    }
                    [void]$StrippedPairs.Add($pairKey)
                    $Counts.Removed++
                    Write-AuditorLog ('Removed collection {1} ({2}) from administrative user {0}.' -f $adminLabel, $Item.Name, $id)
                }
                catch {
                    $Counts.Failed++
                    Write-AuditorLog ('WARNING: Failed to remove collection {1} ({2}) from administrative user {0}: {3}' -f $adminLabel, $Item.Name, $id, (Get-AuditorExceptionMessage -Exception $_.Exception))
                }
            }
        }


}

function Invoke-CollectionDeletePlan {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Plan,
        [switch]$StripAdminScopes,
        [switch]$DryRun,
        [int]$MaxRounds = 3
    )
    if ($MaxRounds -lt 1) { $MaxRounds = 1 }

    $deleted = 0
    $dryRunCount = 0
    $blocked = 0
    $failed = 0
    $adminsStripped = 0
    $adminStripFailed = 0
    $deploymentsRemoved = 0
    $roundsUsed = 0

    $pending = New-Object 'System.Collections.Generic.List[object]'
    foreach ($item in $Plan) {
        $warning = [string](Get-AuditorRowValue -Row $item -Name 'Warnings')
        if ($item.CanDelete -and $warning) {
            Write-AuditorLog ('WARNING {0} ({1}): {2}' -f $item.Name, $item.CollectionID, $warning)
        }
        if (-not $item.CanDelete) {
            $blocked++
            $item.Status = 'Blocked'
            Write-AuditorLog ('SKIP {0} ({1}): {2}' -f $item.Name, $item.CollectionID, $item.BlockersText)
        }
        else {
            $pending.Add($item)
        }
    }

    if ($DryRun) {
        foreach ($item in $pending) {
            foreach ($rule in @(Get-AuditorPlanRuleRemoval -Item $item)) {
                if ($null -eq $rule) { continue }
                $rule.Status = 'WhatIf'
                $parameter = if ([int]$rule.RelationshipType -eq 2) { 'IncludeCollectionId' } else { 'ExcludeCollectionId' }
                Write-AuditorLog ('What if: Performing the operation "{0}" on target "{1} ({2})". {3} -CollectionId {2} -{4} {5} -Force' -f $rule.Description, $rule.CollectionName, $rule.CollectionID, $rule.Command, $parameter, $rule.ReferencedCollectionID)
            }
            if (@(Get-AuditorPlanRuleRemoval -Item $item).Count -gt 0) { ConvertTo-AuditorRuleRemovalText -Item $item }
        }
        foreach ($item in $pending) {
            $dryRunCount++
            $item.Status = 'WhatIf'
            if ($StripAdminScopes -and $item.AdminCount -gt 0) {
                Write-AuditorLog ('What if: Performing the operation "Remove collection from {0} administrative user(s)" on target "{1} ({2})". Administrative users: {3}' -f $item.AdminCount, $item.Name, $item.CollectionID, $item.AdminSummary)
            }
            if ($item.DeploymentCount -gt 0) {
                Write-AuditorLog ('What if: Deleting {0} ({1}) would also remove {2} deployment(s): {3}' -f $item.Name, $item.CollectionID, $item.DeploymentCount, $item.DeploymentSummary)
            }
            Write-AuditorLog ('What if: Performing the operation "Delete collection" on target "{0} ({1})".' -f $item.Name, $item.CollectionID)
        }
        Write-AuditorLog ('Delete WhatIf complete: {0} would be deleted, {1} blocked/skipped.' -f $dryRunCount, $blocked)
        return [pscustomobject]@{
            Deleted = 0
            DryRun = $dryRunCount
            Blocked = $blocked
            Failed = 0
            AdminsStripped = 0
            AdminStripFailed = 0
            DeploymentsRemoved = 0
            Rounds = 0
            Plan = $Plan
        }
    }

    $hasRuleRemovals = $false
    foreach ($item in $pending) {
        if (@(Get-AuditorPlanRuleRemoval -Item $item).Count -gt 0) { $hasRuleRemovals = $true }
    }
    if ($hasRuleRemovals) {
        $ruleBlocked = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([System.StringComparer]::OrdinalIgnoreCase)

        foreach ($item in $pending) {
            Invoke-AuditorRuleBlockPropagation -Pending $pending -RuleBlocked $ruleBlocked
            $id = [string]$item.CollectionID
            if ($ruleBlocked.Contains($id)) { continue }
            $itemRuleFailed = $false
            foreach ($rule in @(Get-AuditorPlanRuleRemoval -Item $item)) {
                if ($null -eq $rule) { continue }
                try {
                    Write-AuditorLog -Stage -Message ([string]$rule.Description + '.')
                    switch -CaseSensitive ([string]$rule.Command) {
                        'Remove-CMDeviceCollectionIncludeMembershipRule' {
                            Remove-CMDeviceCollectionIncludeMembershipRule -CollectionId ([string]$rule.CollectionID) -IncludeCollectionId $id -Force -ErrorAction Stop
                        }
                        'Remove-CMDeviceCollectionExcludeMembershipRule' {
                            Remove-CMDeviceCollectionExcludeMembershipRule -CollectionId ([string]$rule.CollectionID) -ExcludeCollectionId $id -Force -ErrorAction Stop
                        }
                        'Remove-CMUserCollectionIncludeMembershipRule' {
                            Remove-CMUserCollectionIncludeMembershipRule -CollectionId ([string]$rule.CollectionID) -IncludeCollectionId $id -Force -ErrorAction Stop
                        }
                        'Remove-CMUserCollectionExcludeMembershipRule' {
                            Remove-CMUserCollectionExcludeMembershipRule -CollectionId ([string]$rule.CollectionID) -ExcludeCollectionId $id -Force -ErrorAction Stop
                        }
                        default { throw ('Unknown membership rule command: {0}' -f $rule.Command) }
                    }
                    $rule.Status = 'Removed'
                    Write-AuditorLog ('Removed: {0}.' -f $rule.Description)
                }
                catch {
                    $itemRuleFailed = $true
                    $rule.Status = 'Failed'
                    $rule.Error = Get-AuditorExceptionMessage -Exception $_.Exception
                    Write-AuditorLog ('ERROR: Failed to {0}: {1}' -f ($rule.Description.Substring(0, 1).ToLowerInvariant() + $rule.Description.Substring(1)), $rule.Error)
                }
            }
            if ($itemRuleFailed) {
                [void]$ruleBlocked.Add($id)
                Invoke-AuditorRuleBlock -Item $item -Reason 'Failed to remove one or more membership rules from referencing collections'
            }
            elseif (@(Get-AuditorPlanRuleRemoval -Item $item).Count -gt 0) {
                ConvertTo-AuditorRuleRemovalText -Item $item
            }
        }
        Invoke-AuditorRuleBlockPropagation -Pending $pending -RuleBlocked $ruleBlocked
        $remaining = New-Object 'System.Collections.Generic.List[object]'
        foreach ($item in $pending) {
            if ($ruleBlocked.Contains([string]$item.CollectionID)) { $blocked++ }
            else { $remaining.Add($item) }
        }
        $pending = $remaining
    }

    $strippedPairs = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([System.StringComparer]::OrdinalIgnoreCase)

    $adminCounts = @{ Removed = 0; Failed = 0 }
    if ($hasRuleRemovals) {
        foreach ($item in $pending) {
            Invoke-AuditorPlanAdminRemoval -Item $item -StripAdminScopes:$StripAdminScopes -StrippedPairs $strippedPairs -Counts $adminCounts
        }
    }

    for ($round = 1; $round -le $MaxRounds -and $pending.Count -gt 0; $round++) {
        $roundsUsed = $round
        Write-AuditorLog -Stage -Message ('Delete round {0} of {1}: {2} collection(s) remaining.' -f $round, $MaxRounds, $pending.Count)
        $nextPending = New-Object 'System.Collections.Generic.List[object]'
        $progressInRound = 0

        foreach ($item in $pending) {
            $id = [string]$item.CollectionID
            if (-not $hasRuleRemovals) {
                Invoke-AuditorPlanAdminRemoval -Item $item -StripAdminScopes:$StripAdminScopes -StrippedPairs $strippedPairs -Counts $adminCounts
            }

            if ($item.DeploymentCount -gt 0) {
                Write-AuditorLog ('Deleting {0} ({1}) will remove {2} targeted deployment(s): {3}' -f $item.Name, $id, $item.DeploymentCount, $item.DeploymentSummary)
            }

            try {
                Write-AuditorLog -Stage -Message ('Deleting collection {0} ({1}).' -f $item.Name, $id)
                Remove-CMCollection -Id $id -Force -ErrorAction Stop
                $item.Status = 'Deleted'
                $deleted++
                $deploymentsRemoved += [int]$item.DeploymentCount
                $progressInRound++
                Write-AuditorLog ('Deleted {0} ({1}).' -f $item.Name, $id)
            }
            catch {
                $err = Get-AuditorExceptionMessage -Exception $_.Exception
                $item.Status = ('Failed (round {0}): {1}' -f $round, $err)
                Write-AuditorLog ('ERROR deleting {0} ({1}) in round {2}: {3}' -f $item.Name, $id, $round, $err)
                $nextPending.Add($item)
            }
        }

        $pending = $nextPending
        if ($pending.Count -gt 0 -and $progressInRound -eq 0) {
            Write-AuditorLog ('Stopping retry rounds after round {0} because no remaining collections could be deleted.' -f $round)
            break
        }
    }

    $failed = $pending.Count
    $adminsStripped = $adminCounts.Removed
    $adminStripFailed = $adminCounts.Failed
    Write-AuditorLog ('Delete summary: Deleted={0}, AdminsStripped={1}, AdminStripFailed={2}, DeploymentsRemoved={3}, Blocked={4}, Failed={5}, Rounds={6}.' -f $deleted, $adminsStripped, $adminStripFailed, $deploymentsRemoved, $blocked, $failed, $roundsUsed)

    return [pscustomobject]@{
        Deleted = $deleted
        DryRun = 0
        Blocked = $blocked
        Failed = $failed
        AdminsStripped = $adminsStripped
        AdminStripFailed = $adminStripFailed
        DeploymentsRemoved = $deploymentsRemoved
        Rounds = $roundsUsed
        Plan = $Plan
    }
}

function Export-AuditCsv {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Rows,
        [Parameter(Mandatory)][string]$Path
    )
    $exportRows = @($Rows | ForEach-Object {
            [pscustomobject]@{
                CollectionID = $_.CollectionID
                Name = $_.Name
                Type = $_.CollectionType
                FolderPath = $_.FolderPath
                MemberCount = $_.MemberCount
                RefreshType = $_.RefreshTypeText
                LastActivityTime = $_.LastActivityTime
                LastRefreshTime = [string](Get-AuditorRowValue -Row $_ -Name 'LastRefreshTime')
                LastChangeTime = [string](Get-AuditorRowValue -Row $_ -Name 'LastChangeTime')
                LimitingCollection = $_.LimitingCollection
                LimitingCollectionID = $_.LimitToCollectionID
                DeploymentCount = $_.DeploymentCount
                AdminUserCount = $_.AdminUserCount
                ReferencingCollectionCount = $_.DependentCount
                MaintenanceWindowCount = Get-AuditorInt -Row $_ -Name 'MaintenanceWindowCount'
                IsBuiltIn = $_.IsBuiltIn
                IsEmpty = $_.IsEmpty
                IsIncremental = $_.IsIncremental
                NoDeployments = $_.NoDeployments
                NotReferencedByCollections = $_.NoDependents
                NoAdminRefs = $_.NoAdminRefs
                LooksOrphaned = $_.LooksOrphaned
                Flags = $_.FlagsText
                UnknownFields = Get-AuditorText $_ 'UnknownFields'
            }
        })
    foreach ($exportRow in $exportRows) {
        if ($null -eq $exportRow) { continue }
        if ($exportRow.UnknownFields -match 'MemberCount') {
            $exportRow.MemberCount = 'Unknown'
            $exportRow.IsEmpty = 'Unknown'
        }
        if ($exportRow.UnknownFields -match 'LimitToCollectionID') {
            $exportRow.LimitingCollectionID = 'Unknown'
        }
        if ([string]$exportRow.Flags -match 'Unknown \(References\)') {
            $exportRow.NotReferencedByCollections = 'Unknown'
        }
        if ([string]$exportRow.Flags -match 'Unknown \(Cleanup candidate\)') {
            $exportRow.LooksOrphaned = 'Unknown'
        }
    }
    $fsPath = 'Microsoft.PowerShell.Core\FileSystem::' + $Path
    $exportRows | Export-Csv -LiteralPath $fsPath -NoTypeInformation -Encoding UTF8
}

function Export-DeletePlanCsv {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Plan,
        [Parameter(Mandatory)][string]$Path
    )
    $exportRows = @($Plan | ForEach-Object {
            [pscustomobject]@{
                Order = $_.Order
                CollectionID = $_.CollectionID
                Name = $_.Name
                Type = $_.CollectionType
                Source = $_.Source
                CanDelete = $_.CanDelete
                AdminCount = $_.AdminCount
                Admins = $_.AdminSummary
                DeploymentCount = $_.DeploymentCount
                DeploymentsRemoved = $_.DeploymentSummary
                Blockers = $_.BlockersText
                Warnings = [string](Get-AuditorRowValue -Row $_ -Name 'Warnings')
                MaintenanceWindowCount = Get-AuditorInt -Row $_ -Name 'MaintenanceWindowCount'
                MembershipRulesToRemove = Get-AuditorText $_ 'MembershipRuleRemovalsText'
                Status = $_.Status
            }
        })
    $fsPath = 'Microsoft.PowerShell.Core\FileSystem::' + $Path
    $exportRows | Export-Csv -LiteralPath $fsPath -NoTypeInformation -Encoding UTF8
}

function Import-CmModule {
    if (Get-Module -Name ConfigurationManager) {
        Write-AuditorLog 'Configuration Manager module is already loaded.'
        return
    }
    if (-not $env:SMS_ADMIN_UI_PATH) {
        throw 'SMS_ADMIN_UI_PATH is not set. Run from a system with the ConfigMgr console installed.'
    }
    $psd1Path = (Split-Path $env:SMS_ADMIN_UI_PATH -Parent).TrimEnd('\') + '\ConfigurationManager.psd1'
    Write-AuditorLog -Stage -Message ('Importing Configuration Manager module from {0}.' -f $psd1Path)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    Import-Module $psd1Path -ErrorAction Stop
    Write-AuditorLog ('Configuration Manager module imported in {0:N1} s.' -f $watch.Elapsed.TotalSeconds)
}

function Get-CmSiteDrives {
    return @(Get-PSDrive -PSProvider CMSite -ErrorAction SilentlyContinue | Where-Object { $null -ne $_ })
}

function Write-ProviderDiscovery {
    param(
        [Parameter(Mandatory)][string]$Message,
        [switch]$Stage
    )
    $context = Get-Variable -Name auditorContext -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    if ($null -eq $context) {
        Write-Verbose $Message
        return
    }
    Write-AuditorLog -Message $Message -Stage:$Stage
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
            Write-AuditorDiscoveryFailure ("Site code lookup on {0} failed: {1}" -f $ProviderMachineName, $_.Exception.Message)
        }
    }
    throw 'The site code could not be discovered. Enter the site code or SMS Provider and try again.'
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
            Write-AuditorDiscoveryFailure ("Get-CMSiteRole did not return the SQL Server: {0}" -f $_.Exception.Message)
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
            Write-AuditorDiscoveryFailure ("Site definition lookup on {0} failed: {1}" -f $ProviderMachineName, $_.Exception.Message)
        }
    }

    if ($needSql -or [string]::IsNullOrWhiteSpace($sql)) {
        throw 'The SQL Server could not be discovered. Enter the SQL Server or SMS Provider and try again.'
    }
    if ([string]::IsNullOrWhiteSpace($database)) {
        $database = 'CM_' + $SiteCode
    }
    return [pscustomobject]@{ SqlServer = $sql.Trim(); DatabaseName = $database.Trim() }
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
    Write-AuditorLog -Stage -Message ('Connecting to ConfigMgr site {0} through {1}.' -f $SiteCode, (Get-DriveRoot -Drive $drive))
    Set-Location -Path "$($SiteCode):\" -ErrorAction Stop
    Write-AuditorLog ('Connected to ConfigMgr site {0}.' -f $SiteCode)
}

function Initialize-AuditorRowTypes {
    if (-not ('CollectionAuditorRow' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;

public class CollectionAuditorRow : INotifyPropertyChanged {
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
    public string CollectionID { get; set; }
    public string Name { get; set; }
    public string CollectionType { get; set; }
    public int CollectionTypeCode { get; set; }
    public string FolderPath { get; set; }
    public int? MemberCount { get; set; }
    public string MemberCountText { get { return MemberCount.HasValue ? MemberCount.Value.ToString() : "Unknown"; } }
    public string UnknownFields { get; set; }
    public int RefreshTypeCode { get; set; }
    public string RefreshTypeText { get; set; }
    public string LastActivityTime { get; set; }
    public string LastRefreshTime { get; set; }
    public string LastChangeTime { get; set; }
    public int MaintenanceWindowCount { get; set; }
    public string LimitToCollectionID { get; set; }
    public string LimitToCollectionName { get; set; }
    public string LimitingCollection { get; set; }
    public int DeploymentCount { get; set; }
    public int AdminUserCount { get; set; }
    public int DependentCount { get; set; }
    public bool IsBuiltIn { get; set; }
    public bool IsEmpty { get; set; }
    public bool IsIncremental { get; set; }
    public bool IsScheduledWithoutRules { get; set; }
    public string ScheduledWithoutRulesDetails { get; set; }
    public bool IsManualQuery { get; set; }
    public string ManualQueryDetails { get; set; }
    public bool HasQueryRulesForManualFlag { get; set; }
    public bool NoDeployments { get; set; }
    public bool NoDependents { get; set; }
    public bool NoAdminRefs { get; set; }
    public bool LooksOrphaned { get; set; }
    public string FlagsText { get; set; }
    public string FlagsToolTip { get; set; }
    public string RefreshTypeToolTip { get; set; }
    public event PropertyChangedEventHandler PropertyChanged;
}

public class CollectionAuditorPlanRow : INotifyPropertyChanged {
    private string _status;
    public int Order { get; set; }
    public string CollectionID { get; set; }
    public string Name { get; set; }
    public string CollectionType { get; set; }
    public string Source { get; set; }
    public bool CanDelete { get; set; }
    public int AdminCount { get; set; }
    public string AdminSummary { get; set; }
    public int DeploymentCount { get; set; }
    public string DeploymentSummary { get; set; }
    public string BlockersText { get; set; }
    public string Warnings { get; set; }
    public string MembershipRuleRemovalsText { get; set; }
    public object[] MembershipRuleRemovals { get; set; }
    public int MaintenanceWindowCount { get; set; }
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
    public object[] AdminUsers { get; set; }
    public object[] Deployments { get; set; }
    public string[] Blockers { get; set; }
    public event PropertyChangedEventHandler PropertyChanged;
}

public class CollectionAuditorAdminRow {
    public string CollectionID { get; set; }
    public int AdminID { get; set; }
    public string LogonName { get; set; }
    public string RoleName { get; set; }
}

public class CollectionAuditorDeploymentRow {
    public string CollectionID { get; set; }
    public string SoftwareName { get; set; }
    public string FeatureTypeText { get; set; }
    public string IntentText { get; set; }
    public string DeploymentTime { get; set; }
    public string DeploymentID { get; set; }
}

public class CollectionAuditorDependentRow {
    public string SourceCollectionID { get; set; }
    public string DependentCollectionID { get; set; }
    public string DependentCollectionName { get; set; }
    public int RelationshipType { get; set; }
    public string RelationshipTypeText { get; set; }
}

public class CollectionAuditorWindowRow {
    public string CollectionID { get; set; }
    public string Name { get; set; }
    public string Description { get; set; }
    public string StartTime { get; set; }
    public string Duration { get; set; }
    public string Enabled { get; set; }
}

public class CollectionAuditorSettingRow {
    public string Name { get; set; }
    public string Value { get; set; }
}

public class CollectionAuditorQueryRow {
    public string CollectionID { get; set; }
    public string RuleName { get; set; }
    public string QueryExpression { get; set; }
}
'@
    }
}

function ConvertTo-AuditorRowList {
    param([AllowEmptyCollection()][object[]]$Rows)
    Initialize-AuditorRowTypes
    $list = New-Object 'System.Collections.Generic.List[CollectionAuditorRow]'
    foreach ($r in @($Rows)) {
        if ($null -eq $r) { continue }
        $item = New-Object CollectionAuditorRow
        $item.Selected = [bool]$r.Selected
        $item.CollectionID = [string]$r.CollectionID
        $item.Name = [string]$r.Name
        $item.CollectionType = [string]$r.CollectionType
        $item.CollectionTypeCode = [int]$r.CollectionTypeCode
        $item.FolderPath = [string]$r.FolderPath
        $item.UnknownFields = Get-AuditorText $r 'UnknownFields'
        if ($null -eq $r.MemberCount) { $item.MemberCount = $null }
        else { $item.MemberCount = [int]$r.MemberCount }
        $item.RefreshTypeCode = [int]$r.RefreshTypeCode
        $item.RefreshTypeText = [string]$r.RefreshTypeText
        $item.LastActivityTime = [string]$r.LastActivityTime
        $item.LastRefreshTime = [string](Get-AuditorRowValue -Row $r -Name 'LastRefreshTime')
        $item.LastChangeTime = [string](Get-AuditorRowValue -Row $r -Name 'LastChangeTime')
        $item.MaintenanceWindowCount = Get-AuditorInt -Row $r -Name 'MaintenanceWindowCount'
        $item.LimitToCollectionID = [string]$r.LimitToCollectionID
        $item.LimitToCollectionName = [string]$r.LimitToCollectionName
        $item.LimitingCollection = [string]$r.LimitingCollection
        $item.DeploymentCount = [int]$r.DeploymentCount
        $item.AdminUserCount = [int]$r.AdminUserCount
        $item.DependentCount = [int]$r.DependentCount
        $item.IsBuiltIn = [bool]$r.IsBuiltIn
        $item.IsEmpty = [bool]$r.IsEmpty
        $item.IsIncremental = [bool]$r.IsIncremental
        $item.IsScheduledWithoutRules = [bool](Get-AuditorRowValue -Row $r -Name 'IsScheduledWithoutRules')
        $item.ScheduledWithoutRulesDetails = Get-AuditorText $r 'ScheduledWithoutRulesDetails'
        $item.IsManualQuery = [bool](Get-AuditorRowValue -Row $r -Name 'IsManualQuery')
        $item.ManualQueryDetails = Get-AuditorText $r 'ManualQueryDetails'
        $item.HasQueryRulesForManualFlag = [bool](Get-AuditorRowValue -Row $r -Name 'HasQueryRulesForManualFlag')
        $item.NoDeployments = [bool]$r.NoDeployments
        $item.NoDependents = [bool]$r.NoDependents
        $item.NoAdminRefs = [bool]$r.NoAdminRefs
        $item.LooksOrphaned = [bool]$r.LooksOrphaned
        $item.FlagsText = [string]$r.FlagsText
        $item.FlagsToolTip = Get-AuditorText $r 'FlagsToolTip'
        $item.RefreshTypeToolTip = Get-AuditorText $r 'RefreshTypeToolTip'
        $list.Add($item)
    }
    return , $list
}

function ConvertTo-AuditorPlanRowList {
    param([AllowEmptyCollection()][object[]]$Plan)
    Initialize-AuditorRowTypes
    $list = New-Object 'System.Collections.Generic.List[CollectionAuditorPlanRow]'
    foreach ($p in @($Plan)) {
        if ($null -eq $p) { continue }
        $item = New-Object CollectionAuditorPlanRow
        $item.Order = [int]$p.Order
        $item.CollectionID = [string]$p.CollectionID
        $item.Name = [string]$p.Name
        $item.CollectionType = [string]$p.CollectionType
        $item.Source = [string]$p.Source
        $item.CanDelete = [bool]$p.CanDelete
        $item.AdminCount = [int]$p.AdminCount
        $item.AdminSummary = [string]$p.AdminSummary
        $item.DeploymentCount = [int]$p.DeploymentCount
        $item.DeploymentSummary = [string]$p.DeploymentSummary
        $item.BlockersText = [string]$p.BlockersText
        $item.Warnings = [string](Get-AuditorRowValue -Row $p -Name 'Warnings')
        $item.MaintenanceWindowCount = Get-AuditorInt -Row $p -Name 'MaintenanceWindowCount'
        $item.MembershipRuleRemovalsText = Get-AuditorText $p 'MembershipRuleRemovalsText'
        $item.MembershipRuleRemovals = [object[]]@(Get-AuditorPlanRuleRemoval -Item $p)
        $item.Status = [string]$p.Status
        $item.AdminUsers = @($p.AdminUsers)
        $item.Deployments = @($p.Deployments)
        $item.Blockers = [string[]]@($p.Blockers)
        $list.Add($item)
    }
    return , $list
}

function Get-AuditorSelectAllState {
    param([AllowEmptyCollection()][object[]]$VisibleRows)
    $total = 0
    $selected = 0
    foreach ($r in @($VisibleRows)) {
        if ($null -eq $r -or [bool]$r.IsBuiltIn) { continue }
        $total++
        if ([bool]$r.Selected) { $selected++ }
    }
    if ($total -eq 0 -or $selected -eq 0) { return $false }
    if ($selected -eq $total) { return $true }
    return $null
}

function Get-AuditorRefreshRemovalPlan {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Rows)
    $changes = New-Object 'System.Collections.Generic.List[object]'
    $skipped = New-Object 'System.Collections.Generic.List[object]'
    foreach ($row in $Rows) {
        if ($null -eq $row) { continue }
        $id = [string]$row.CollectionID
        $name = [string]$row.Name
        $type = Get-AuditorText $row 'CollectionType'
        $refreshText = Get-AuditorText $row 'RefreshTypeCode'
        $refresh = -1
        [void][int]::TryParse($refreshText, [ref]$refresh)
        $reason = ''
        if ([bool]$row.IsBuiltIn -or $id.StartsWith('SMS', [System.StringComparison]::OrdinalIgnoreCase)) {
            $reason = 'Built-in collection'
        }
        elseif ($type -eq 'User') {
            $reason = 'User collection'
        }
        elseif ($type -ne 'Device') {
            $reason = 'Collection type is unknown'
        }
        elseif ((Get-AuditorText $row 'UnknownFields') -match 'CollectionID') {
            $reason = 'Collection ID is unresolved'
        }
        elseif ($refresh -notin @(4, 6)) {
            $reason = 'Does not use incremental updates'
        }
        if ($reason) {
            $skipped.Add([pscustomobject]@{ CollectionID = $id; Name = $name; Reason = $reason })
            continue
        }
        if ($refresh -eq 6) {
            $newCode = 2
            $newType = 'Periodic'
            $resultText = 'Periodic (Scheduled updates; keeps existing schedule)'
        }
        else {
            $newCode = 1
            $newType = 'Manual'
            $resultText = 'Manual (no schedule)'
        }
        $changes.Add([pscustomobject]@{
                CollectionID = $id
                Name = $name
                CurrentRefreshType = $refresh
                CurrentRefreshTypeText = (ConvertTo-RefreshTypeText -RefreshType $refresh) + ' (' + $refresh + ')'
                NewRefreshType = $newCode
                NewRefreshTypeName = $newType
                ResultingRefreshType = $resultText
                Status = 'Planned'
                Error = ''
            })
    }
    return [pscustomobject]@{ Changes = $changes.ToArray(); Skipped = $skipped.ToArray() }
}

function Get-AuditorScheduleText {
    param($Collection)
    $schedule = Get-AuditorRowValue -Row $Collection -Name 'RefreshSchedule'
    $entries = New-Object 'System.Collections.Generic.List[string]'
    if ($null -eq $schedule) { return '' }
    foreach ($token in @($schedule)) {
        if ($null -eq $token) { continue }
        $fields = [ordered]@{}
        $properties = Get-AuditorRowValue -Row $token -Name 'Properties'
        if ($properties -is [System.Collections.IDictionary]) {
            foreach ($key in @($properties.Keys | Sort-Object)) {
                $property = $properties[$key]
                $value = $null
                foreach ($accessor in @('ObjectValue', 'StringValue')) {
                    $p = $property.PSObject.Properties[$accessor]
                    if ($null -ne $p) {
                        try { $value = $p.Value; break } catch { $value = $null }
                    }
                }
                $fields[[string]$key] = [string]$value
            }
        }
        foreach ($field in @('DayDuration','DaySpan','HourDuration','HourSpan','MinuteDuration','MinuteSpan','IsGMT','IsPeriodic','IsRecurFlag','StartTime','Day','DayOfWeek','ForNumberOfDays','MonthDay','WeekOrder')) {
            if (-not $fields.Contains($field)) {
                $v = Get-AuditorRowValue -Row $token -Name $field
                if ($null -ne $v) { $fields[$field] = [string]$v }
            }
        }
        if ($fields.Count -eq 0) {
            $entries.Add([string]$token)
        }
        else {
            $parts = New-Object 'System.Collections.Generic.List[string]'
            foreach ($key in @($fields.Keys | Sort-Object)) { $parts.Add($key + '=' + $fields[$key]) }
            $entries.Add(($parts -join ','))
        }
    }
    return ($entries.ToArray() -join ';')
}

function Get-AuditorProviderDeviceCollection {
    param([Parameter(Mandatory)][string]$Id)
    $found = @(Get-CMDeviceCollection -Id $Id -ErrorAction Stop | Where-Object { $null -ne $_ })
    if ($found.Count -ne 1) { throw ('Device collection {0} was not found.' -f $Id) }
    $collection = $found[0]
    $get = $collection.PSObject.Methods['Get']
    if ($null -ne $get -and $collection.PSObject.Methods['Put']) {
        $collection.Get()
    }
    return $collection
}

function Invoke-AuditorRefreshRemoval {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Plan,
        [AllowEmptyCollection()][object[]]$Skipped = @(),
        [switch]$DryRun
    )
    $changed = 0
    $dry = 0
    $failed = 0
    foreach ($item in $Plan) {
        if ($null -eq $item) { continue }
        $id = [string]$item.CollectionID
        try {
            if ($id.StartsWith('SMS', [System.StringComparison]::OrdinalIgnoreCase)) {
                throw 'Built-in collection cannot be modified.'
            }
            $expected = switch ([int]$item.CurrentRefreshType) {
                6 { 2 }
                4 { 1 }
                default { throw ('Refresh type {0} does not use incremental updates.' -f $item.CurrentRefreshType) }
            }
            $name = if ($expected -eq 2) { 'Periodic' } else { 'Manual' }
            if ([int]$item.NewRefreshType -ne $expected -or [string]$item.NewRefreshTypeName -ne $name) {
                throw 'The planned refresh type does not match the current refresh type.'
            }
            if ($DryRun) {
                $item.Status = 'WhatIf'
                $dry++
                Write-AuditorLog ('What if: Performing the operation "Set-CMCollection -CollectionId {0} -RefreshType {1}" on target "{2} ({0})". {3} -> {4}.' -f $id, $name, $item.Name, $item.CurrentRefreshTypeText, $item.ResultingRefreshType)
                continue
            }

            $current = Get-AuditorProviderDeviceCollection -Id $id
            if ((Get-AuditorText $current 'CollectionType') -ne '2') { throw 'The collection is not a device collection.' }
            if ((Get-AuditorText $current 'RefreshType') -ne [string]$item.CurrentRefreshType) {
                throw ('Refresh type changed since the audit (now {0}); reload the audit.' -f (Get-AuditorText $current 'RefreshType'))
            }
            $beforeSchedule = Get-AuditorScheduleText -Collection $current
            $originalSchedules = Get-AuditorRowValue -Row $current -Name 'RefreshSchedule'

            Write-AuditorLog -Stage -Message ('Removing incremental updates from {0} ({1}).' -f $item.Name, $id)
            Set-CMCollection -CollectionId $id -RefreshType $name -ErrorAction Stop
            $item.Status = 'Changed'

            try {
                $after = Get-AuditorProviderDeviceCollection -Id $id
                if ((Get-AuditorText $after 'RefreshType') -ne [string]$expected) {
                    throw ('The collection now has refresh type {0}.' -f (Get-AuditorText $after 'RefreshType'))
                }
                if ($expected -eq 2) {
                    $afterSchedule = Get-AuditorScheduleText -Collection $after
                    if ($afterSchedule -ne $beforeSchedule) {
                        $afterProperty = $null
                        $afterProperties = Get-AuditorRowValue -Row $after -Name 'Properties'
                        if ($null -ne $afterProperties) {
                            $afterProperty = Get-AuditorRowValue -Row $afterProperties -Name 'RefreshSchedule'
                            if ($null -eq $afterProperty -and $afterProperties -isnot [System.Collections.IDictionary]) {
                                try { $afterProperty = $afterProperties['RefreshSchedule'] } catch { $afterProperty = $null }
                            }
                        }
                        $beforeProperties = Get-AuditorRowValue -Row $current -Name 'Properties'
                        $beforeProperty = $null
                        if ($null -ne $beforeProperties) {
                            try { $beforeProperty = $beforeProperties['RefreshSchedule'] } catch { $beforeProperty = $null }
                        }
                        if ($null -ne $afterProperty -and $null -ne $beforeProperty -and $null -ne $after.PSObject.Methods['Put']) {
                            $afterProperty.ObjectArrayValue = $beforeProperty.ObjectArrayValue
                            $after.Put()
                            $restored = Get-AuditorProviderDeviceCollection -Id $id
                            if ((Get-AuditorScheduleText -Collection $restored) -ne $beforeSchedule) {
                                throw 'The existing refresh schedule changed and could not be restored.'
                            }
                            Write-AuditorLog ('Restored the existing refresh schedule for {0} ({1}).' -f $item.Name, $id)
                        }
                        elseif ($null -ne $originalSchedules -and @($originalSchedules).Count -eq 1) {
                            Set-CMCollection -CollectionId $id -RefreshType Periodic -RefreshSchedule @($originalSchedules)[0] -ErrorAction Stop
                            $restored = Get-AuditorProviderDeviceCollection -Id $id
                            if ((Get-AuditorScheduleText -Collection $restored) -ne $beforeSchedule) {
                                throw 'The existing refresh schedule changed and could not be restored.'
                            }
                            Write-AuditorLog ('Restored the existing refresh schedule for {0} ({1}).' -f $item.Name, $id)
                        }
                        else {
                            throw 'The existing refresh schedule changed.'
                        }
                    }
                }
            }
            catch {
                $item.Status = 'Changed; verification failed'
                throw $_
            }
            $changed++
            Write-AuditorLog ('Changed {0} ({1}): {2} -> {3}.' -f $item.Name, $id, $item.CurrentRefreshTypeText, $item.ResultingRefreshType)
        }
        catch {
            $failed++
            if ($item.Status -ne 'Changed; verification failed') { $item.Status = 'Failed' }
            $item.Error = Get-AuditorExceptionMessage -Exception $_.Exception
            Write-AuditorLog ('ERROR removing incremental updates from {0} ({1}): {2}' -f $item.Name, $id, $item.Error)
        }
    }
    $skipCount = @(@($Skipped) | Where-Object { $null -ne $_ }).Count
    $summary = if ($DryRun) {
        ('Remove incremental updates WhatIf: {0} would change, {1} skipped, {2} failed.' -f $dry, $skipCount, $failed)
    }
    else {
        ('Remove incremental updates: {0} changed, {1} skipped, {2} failed.' -f $changed, $skipCount, $failed)
    }
    Write-AuditorLog $summary
    return [pscustomobject]@{
        Changed = $changed
        DryRun = $dry
        Failed = $failed
        Skipped = $skipCount
        Summary = $summary
        Plan = $Plan
    }
}

function ConvertTo-AuditorUpdatedRefresh {
    param([Parameter(Mandatory)]$AuditData, [AllowEmptyCollection()][object[]]$Plan = @())
    $updates = @{}
    foreach ($item in $Plan) {
        if ($null -ne $item -and [string]$item.Status -like 'Changed*') {
            $updates[[string]$item.CollectionID] = [int]$item.NewRefreshType
        }
    }
    foreach ($row in @($AuditData.Rows)) {
        if ($null -eq $row -or -not $updates.ContainsKey([string]$row.CollectionID)) { continue }
        $newType = [int]$updates[[string]$row.CollectionID]
        $row.RefreshTypeCode = $newType
        $row.RefreshTypeText = ConvertTo-RefreshTypeText -RefreshType $newType
        $row.IsIncremental = $false
        $row.RefreshTypeToolTip = Get-AuditorRefreshToolTip -RefreshType $newType
        $remaining = @(@(([string]$row.FlagsText) -split ', ') | Where-Object { $_ -and $_ -ne 'Incremental updates' })
        if ($newType -eq 1 -and [bool](Get-AuditorRowValue -Row $row -Name 'HasQueryRulesForManualFlag')) {
            $manualLabel = 'Query rules without incremental or scheduled updates'
            $row.IsManualQuery = $true
            $row.ManualQueryDetails = 'Yes'
            if (@($remaining) -notcontains $manualLabel) {
                $remaining = @($remaining) + @($manualLabel)
            }
        }
        $row.FlagsText = $remaining -join ', '
        $row.FlagsToolTip = Get-AuditorFlagToolTip -Flags ([string[]]$remaining)
    }
    $AuditData.IncrementalCount = @(@($AuditData.Rows) | Where-Object { $null -ne $_ -and $_.IsIncremental }).Count
}

function Get-AuditorScheduleRemovalPlan {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Rows)
    $changes = New-Object 'System.Collections.Generic.List[object]'
    $skipped = New-Object 'System.Collections.Generic.List[object]'
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($row in $Rows) {
        if ($null -eq $row) { continue }
        $id = [string]$row.CollectionID
        $type = Get-AuditorText $row 'CollectionType'
        $refresh = -1
        [void][int]::TryParse((Get-AuditorText $row 'RefreshTypeCode'), [ref]$refresh)
        $reason = ''
        if ([bool]$row.IsBuiltIn -or $id.StartsWith('SMS', [System.StringComparison]::OrdinalIgnoreCase)) {
            $reason = 'Built-in collection'
        }
        elseif ($type -notin @('Device', 'User')) {
            $reason = 'Collection type is unknown'
        }
        elseif (-not $id -or (Get-AuditorText $row 'UnknownFields') -match 'CollectionID') {
            $reason = 'Collection ID is unresolved'
        }
        elseif ($refresh -notin @(2, 6)) {
            $reason = 'Does not have scheduled full updates'
        }
        elseif (-not [bool](Get-AuditorRowValue -Row $row -Name 'IsScheduledWithoutRules')) {
            if ((Get-AuditorText $row 'ScheduledWithoutRulesDetails') -eq 'Unknown') {
                $reason = 'Membership rules could not be read'
            }
            else {
                $reason = 'Has query, include, or exclude membership rules'
            }
        }
        elseif (-not $seen.Add($id)) {
            $reason = 'Duplicate collection'
        }
        if ($reason) {
            $skipped.Add([pscustomobject]@{ CollectionID = $id; Name = [string]$row.Name; Reason = $reason })
            continue
        }
        if ($refresh -eq 6) {
            $newCode = 4
            $newType = 'Continuous'
            $resultText = 'Incremental only (4); keeps incremental updates'
        }
        else {
            $newCode = 1
            $newType = 'Manual'
            $resultText = 'Manual (1); no schedule'
        }
        $currentText = if ($refresh -eq 6) { 'Periodic + Incremental (6)' } else { 'Periodic (2)' }
        $changes.Add([pscustomobject]@{
                CollectionID = $id
                Name = [string]$row.Name
                CollectionType = $type
                CurrentRefreshType = $refresh
                CurrentRefreshTypeText = $currentText
                NewRefreshType = $newCode
                NewRefreshTypeName = $newType
                ResultingRefreshType = $resultText
                Status = 'Planned'
                Error = ''
                AppliedRefreshType = $null
            })
    }
    return [pscustomobject]@{ Changes = $changes.ToArray(); Skipped = $skipped.ToArray() }
}

function Get-AuditorProviderCollection {
    param([Parameter(Mandatory)][string]$Id)
    $found = @(Get-CMCollection -Id $Id -ErrorAction Stop | Where-Object { $null -ne $_ })
    if ($found.Count -ne 1) { throw ('Collection {0} was not found.' -f $Id) }
    $collection = $found[0]
    if ($null -ne $collection.PSObject.Methods['Get'] -and $null -ne $collection.PSObject.Methods['Put']) {
        $collection.Get()
    }
    $returnedId = Get-AuditorText $collection 'CollectionID'
    if ($returnedId -and $returnedId -ne $Id) {
        throw ('The SMS Provider returned collection {0} instead of {1}.' -f $returnedId, $Id)
    }
    return $collection
}

function Get-AuditorScheduleProperty {
    param($Collection)
    $properties = Get-AuditorRowValue -Row $Collection -Name 'Properties'
    if ($null -eq $properties) { return $null }
    if ($properties -is [System.Collections.IDictionary]) {
        if (@($properties.Keys) -contains 'RefreshSchedule') { return $properties['RefreshSchedule'] }
        return $null
    }
    try {
        $value = $properties['RefreshSchedule']
        if ($null -ne $value) { return $value }
    }
    catch {
        Write-Verbose ('The provider property could not be read by index: {0}' -f $_.Exception.Message)
    }
    return (Get-AuditorRowValue -Row $properties -Name 'RefreshSchedule')
}

function Get-AuditorScheduleState {
    param([Parameter(Mandatory)]$Collection)
    $property = Get-AuditorScheduleProperty -Collection $Collection
    $hasProperty = $null -ne $property
    if ($Collection -is [System.Collections.IDictionary]) {
        if ($Collection.Contains('RefreshSchedule')) { $hasProperty = $true }
    }
    elseif ($null -ne $Collection.PSObject.Properties['RefreshSchedule']) {
        $hasProperty = $true
    }
    if (-not $hasProperty) { throw 'The SMS Provider did not return the collection refresh schedule.' }
    if ($null -ne $property) {
        $stored = Get-AuditorRowValue -Row $property -Name 'ObjectArrayValue'
        if ($null -ne $stored -and @($stored).Count -gt 0) {
            return (Get-AuditorScheduleText -Collection @{ RefreshSchedule = @($stored) })
        }
    }
    return (Get-AuditorScheduleText -Collection $Collection)
}

function Get-AuditorProviderQueryRule {
    param([Parameter(Mandatory)]$Collection)
    $rules = Get-AuditorRowValue -Row $Collection -Name 'CollectionRules'
    if ($null -eq $rules) { return $false }
    foreach ($rule in @($rules)) {
        if ($null -eq $rule) { continue }
        if ($null -ne (Get-AuditorRowValue -Row $rule -Name 'QueryExpression')) { return $true }
        $properties = Get-AuditorRowValue -Row $rule -Name 'Properties'
        if ($null -eq $properties) { continue }
        if ($properties -is [System.Collections.IDictionary]) {
            if (@($properties.Keys) -contains 'QueryExpression') { return $true }
        }
        else {
            try {
                if ($null -ne $properties['QueryExpression']) { return $true }
            }
            catch {
                Write-Verbose ('The provider property could not be read by index: {0}' -f $_.Exception.Message)
            }
        }
    }
    return $false
}

function Invoke-AuditorScheduleRemoval {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Plan,
        [AllowEmptyCollection()][object[]]$Skipped = @(),
        [switch]$DryRun
    )
    $changed = 0
    $dry = 0
    $failed = 0
    $runtimeSkipped = 0
    foreach ($item in $Plan) {
        if ($null -eq $item) { continue }
        $id = [string]$item.CollectionID
        try {
            if ($id.StartsWith('SMS', [System.StringComparison]::OrdinalIgnoreCase)) {
                throw 'Built-in collection cannot be modified.'
            }
            $expected = switch ([int]$item.CurrentRefreshType) {
                2 { 1 }
                6 { 4 }
                default { throw ('Refresh type {0} does not have scheduled full updates.' -f $item.CurrentRefreshType) }
            }
            $name = if ($expected -eq 4) { 'Continuous' } else { 'Manual' }
            if ([int]$item.NewRefreshType -ne $expected -or [string]$item.NewRefreshTypeName -ne $name) {
                throw 'The planned refresh type does not match the current refresh type.'
            }
            if ($DryRun) {
                $item.Status = 'WhatIf'
                $dry++
                Write-AuditorLog ('What if: Performing the operation "Set-CMCollection -CollectionId {0} -RefreshType {1}" on target "{2} ({0})". {3} -> {4}.' -f $id, $name, $item.Name, $item.CurrentRefreshTypeText, $item.ResultingRefreshType)
                continue
            }

            $current = Get-AuditorProviderCollection -Id $id
            if ((Get-AuditorText $current 'IsBuiltIn') -in @('True', '1')) {
                throw 'Built-in collection cannot be modified.'
            }
            $typeCode = switch ([string]$item.CollectionType) {
                'User' { '1' }
                'Device' { '2' }
                default { throw 'Collection type is unknown.' }
            }
            if ((Get-AuditorText $current 'CollectionType') -ne $typeCode) {
                throw 'Collection type changed since the audit or could not be read; reload the audit.'
            }
            if ((Get-AuditorText $current 'RefreshType') -ne [string]$item.CurrentRefreshType) {
                throw ('Refresh type changed since the audit (now {0}); reload the audit.' -f (Get-AuditorText $current 'RefreshType'))
            }
            [void](Get-AuditorScheduleState -Collection $current)

            $hasRules = Get-AuditorProviderQueryRule -Collection $current
            if (-not $hasRules) {
                $liveRules = New-Object 'System.Collections.Generic.List[object]'
                foreach ($rule in @(Get-CMCollectionQueryMembershipRule -CollectionId $id -ErrorAction Stop)) {
                    if ($null -ne $rule) { $liveRules.Add($rule) }
                }
                foreach ($rule in @(Get-CMCollectionIncludeMembershipRule -CollectionId $id -ErrorAction Stop)) {
                    if ($null -ne $rule) { $liveRules.Add($rule) }
                }
                foreach ($rule in @(Get-CMCollectionExcludeMembershipRule -CollectionId $id -ErrorAction Stop)) {
                    if ($null -ne $rule) { $liveRules.Add($rule) }
                }
                $hasRules = ($liveRules.Count -gt 0)
            }
            if ($hasRules) {
                $item.Status = 'Skipped'
                $runtimeSkipped++
                Write-AuditorLog ('SKIP {0} ({1}): The collection now has query, include, or exclude membership rules; reload the audit.' -f $item.Name, $id)
                continue
            }

            Write-AuditorLog -Stage -Message ('Removing scheduled updates from {0} ({1}).' -f $item.Name, $id)
            Set-CMCollection -CollectionId $id -RefreshType $name -ErrorAction Stop
            $item.Status = 'Changed'

            try {
                $after = Get-AuditorProviderCollection -Id $id
                $actual = Get-AuditorText $after 'RefreshType'
                if ($actual -ne [string]$expected) {
                    throw ('The collection now has refresh type {0}; expected {1}.' -f $actual, $expected)
                }
                $item.AppliedRefreshType = $expected
                $remaining = Get-AuditorScheduleState -Collection $after
                if (-not [string]::IsNullOrEmpty($remaining)) {
                    # Set-CMCollection sets a schedule but has no parameter to clear one.
                    $property = Get-AuditorScheduleProperty -Collection $after
                    if ($null -eq $property -or $null -eq $after.PSObject.Methods['Put']) {
                        throw 'The refresh type changed, but the stored refresh schedule could not be cleared.'
                    }
                    $property.ObjectArrayValue = New-Object object[] 0
                    $after.Put()
                    $after = Get-AuditorProviderCollection -Id $id
                    $actual = Get-AuditorText $after 'RefreshType'
                    if ($actual -ne [string]$expected) {
                        $item.AppliedRefreshType = $null
                        throw ('After clearing the schedule, the collection has refresh type {0}; expected {1}.' -f $actual, $expected)
                    }
                    $remaining = Get-AuditorScheduleState -Collection $after
                    if (-not [string]::IsNullOrEmpty($remaining)) {
                        throw 'The refresh type changed, but the collection still has a refresh schedule.'
                    }
                }
            }
            catch {
                $item.Status = 'Changed; verification failed'
                throw $_
            }
            $changed++
            Write-AuditorLog ('Changed {0} ({1}): {2} -> {3}. Confirmed that the collection has no refresh schedule.' -f $item.Name, $id, $item.CurrentRefreshTypeText, $item.ResultingRefreshType)
        }
        catch {
            $failed++
            if ($item.Status -ne 'Changed; verification failed') { $item.Status = 'Failed' }
            $item.Error = Get-AuditorExceptionMessage -Exception $_.Exception
            Write-AuditorLog ('ERROR removing scheduled updates from {0} ({1}): {2}' -f $item.Name, $id, $item.Error)
        }
    }
    $skipCount = @(@($Skipped) | Where-Object { $null -ne $_ }).Count + $runtimeSkipped
    $summary = if ($DryRun) {
        ('Remove scheduled updates WhatIf: {0} would change, {1} skipped, {2} failed.' -f $dry, $skipCount, $failed)
    }
    else {
        ('Remove scheduled updates: {0} changed, {1} skipped, {2} failed.' -f $changed, $skipCount, $failed)
    }
    Write-AuditorLog $summary
    return [pscustomobject]@{
        Changed = $changed
        DryRun = $dry
        Failed = $failed
        Skipped = $skipCount
        Summary = $summary
        Plan = $Plan
    }
}

function ConvertTo-AuditorUpdatedSchedule {
    param([Parameter(Mandatory)]$AuditData, [AllowEmptyCollection()][object[]]$Plan = @())
    $updates = @{}
    foreach ($item in $Plan) {
        if ($null -eq $item) { continue }
        $applied = Get-AuditorRowValue -Row $item -Name 'AppliedRefreshType'
        if ($null -ne $applied) { $updates[[string]$item.CollectionID] = [int]$applied }
    }
    foreach ($row in @($AuditData.Rows)) {
        if ($null -eq $row -or -not $updates.ContainsKey([string]$row.CollectionID)) { continue }
        $newType = [int]$updates[[string]$row.CollectionID]
        $row.RefreshTypeCode = $newType
        $row.RefreshTypeText = ConvertTo-RefreshTypeText -RefreshType $newType
        $row.IsIncremental = ($newType -in @(4, 6))
        $row.IsScheduledWithoutRules = $false
        $row.ScheduledWithoutRulesDetails = 'No'
        $row.RefreshTypeToolTip = Get-AuditorRefreshToolTip -RefreshType $newType
        $remaining = @(@(([string]$row.FlagsText) -split ', ') | Where-Object { $_ -and $_ -ne 'Scheduled full update without query or include/exclude rules' })
        $row.FlagsText = $remaining -join ', '
        $row.FlagsToolTip = Get-AuditorFlagToolTip -Flags ([string[]]$remaining)
    }
    $AuditData.IncrementalCount = @(@($AuditData.Rows) | Where-Object { $null -ne $_ -and $_.IsIncremental }).Count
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

$xamlPath = $PSScriptRoot.TrimEnd('\') + '\CollectionAuditorWindow.xaml'
[xml]$xmlWindow = Get-Content -LiteralPath $xamlPath -Raw
$reader = New-Object -TypeName 'System.Xml.XmlNodeReader' -ArgumentList @($xmlWindow)
$window = [System.Windows.Markup.XamlReader]::Load($reader)

function Initialize-AuditorWindowSize {
    param([Parameter(Mandatory)]$TargetWindow)
    $area = [System.Windows.SystemParameters]::WorkArea
    if ($area.Width -le 0 -or $area.Height -le 0) { return }
    if ($TargetWindow.MinWidth -gt $area.Width) { $TargetWindow.MinWidth = $area.Width }
    if ($TargetWindow.MinHeight -gt $area.Height) { $TargetWindow.MinHeight = $area.Height }
    if ($TargetWindow.Width -gt $area.Width) { $TargetWindow.Width = $area.Width }
    if ($TargetWindow.Height -gt $area.Height) { $TargetWindow.Height = $area.Height }
}

$ui = @{}
foreach ($name in @(
        'BarProgress', 'TxtStatus', 'TxtSiteCode', 'TxtSqlServer', 'TxtDatabase', 'TxtProvider',
        'BtnLoadAudit', 'BtnCancel', 'TxtNameFilter', 'ChkFilterDevice', 'ChkFilterUser', 'BtnRemoveIncremental', 'BtnRemoveScheduled',
        'ChkHideBuiltIn', 'ChkFilterEmpty', 'ChkFilterIncremental', 'ChkFilterScheduledWithoutRules', 'ChkFilterManualQuery', 'ChkFilterNoDeployments',
        'ChkFilterNoDependents', 'ChkFilterNoAdmins', 'ChkFilterOrphaned',
        'BtnClearFilters', 'BtnSelectAll', 'BtnSelectNone', 'ChkSelectAllHeader',
        'ChkStripAdmins', 'ChkIncludeExternal', 'ChkRemoveMembershipRules', 'ChkDryRun', 'BtnPreviewDelete', 'BtnDeleteChecked',
        'BtnExportAudit', 'BtnExportPlan',
        'BorderIncrementalBanner', 'TxtAuditSummary', 'TxtIncrementalSummary',
        'GridAudit', 'TabBottom',
        'GridDetailAdmins', 'GridDetailDeployments', 'GridDetailDependents', 'GridDetailQueries',
        'GridDetailWindows', 'GridDetailSettings', 'TxtDetailLimitingCollection', 'TxtDetailScheduledWithoutRules', 'TxtDetailManualQuery',
        'GridPlan', 'TxtLog'
    )) {
    $ui[$name] = $window.FindName($name)
}

$script:auditData = $null
$script:auditRows = $null
$script:auditView = $null
$script:currentPlan = @()
$script:updatingHeaderCheck = $false
$script:filterState = @{
    Text = ''
    Type = 'All'
    HideBuiltIn = $true
    OnlyEmpty = $false
    OnlyIncremental = $false
    OnlyScheduledWithoutRules = $false
    OnlyManualQuery = $false
    OnlyNoDeploys = $false
    OnlyNoDeps = $false
    OnlyNoAdmins = $false
    OnlyOrphaned = $false
}
$script:work = $null
$script:cancelledWork = New-Object System.Collections.ArrayList
$script:logLock = New-Object object
$script:logPath = $env:TEMP.TrimEnd('\') + '\CollectionAuditorGui.log'

function Write-UiLog {
    param([AllowEmptyString()][string]$Message)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    $ui.TxtLog.AppendText($line + [Environment]::NewLine)
    $ui.TxtLog.ScrollToEnd()
    Add-AuditorLogFile -Path $script:logPath -Lock $script:logLock -Line $line
}

function Set-UiStatus {
    param([string]$Text)
    $ui.TxtStatus.Text = $Text
}

function Get-AuditorSessionConnection {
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

function Update-AuditBanner {
    if ($null -eq $script:auditData) {
        $ui.TxtAuditSummary.Text = 'Load a site database to audit collections.'
        $ui.TxtIncrementalSummary.Text = 'Incremental updates: 0 / 200 recommended max'
        return
    }
    $total = @($script:auditData.Rows).Count
    $shown = if ($null -ne $script:auditView) { @($script:auditView).Count } else { $total }
    $checked = @($script:auditData.Rows | Where-Object { $_.Selected }).Count
    $ui.TxtAuditSummary.Text = ('Showing {0} of {1} collections | {2} cleanup candidates | {3} checked' -f $shown, $total, $script:auditData.OrphanedCount, $checked)
    $auditWarnings = [string](Get-AuditorRowValue -Row $script:auditData -Name 'Warnings')
    if ($auditWarnings) {
        $ui.TxtAuditSummary.Text += ' | WARNING: ' + $auditWarnings
    }

    $inc = [int]$script:auditData.IncrementalCount
    $ui.TxtIncrementalSummary.Text = ('Incremental updates: {0} / 200 recommended max (Microsoft Learn)' -f $inc)
    if ($inc -gt 200) {
        $ui.BorderIncrementalBanner.Background = '#FFF4E5'
        $ui.BorderIncrementalBanner.BorderBrush = '#D97706'
    }
    else {
        $ui.BorderIncrementalBanner.Background = '#F3F6FA'
        $ui.BorderIncrementalBanner.BorderBrush = '#C8D4E3'
    }
}

function Update-SelectAllHeader {
    if ($null -eq $ui['ChkSelectAllHeader']) { return }
    $visible = if ($null -ne $script:auditView) { @($script:auditView) } else { @() }
    $script:updatingHeaderCheck = $true
    try {
        $ui.ChkSelectAllHeader.IsChecked = Get-AuditorSelectAllState -VisibleRows $visible
    }
    finally {
        $script:updatingHeaderCheck = $false
    }
}

function Update-AuditFilter {
    $debounceTimer = Get-Variable -Name filterDebounceTimer -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    if ($null -ne $debounceTimer) { $debounceTimer.Stop() }
    $script:filterState = @{
        Text = [string]$ui.TxtNameFilter.Text
        Device = [bool]$ui.ChkFilterDevice.IsChecked
        User = [bool]$ui.ChkFilterUser.IsChecked
        HideBuiltIn = [bool]$ui.ChkHideBuiltIn.IsChecked
        OnlyEmpty = [bool]$ui.ChkFilterEmpty.IsChecked
        OnlyIncremental = [bool]$ui.ChkFilterIncremental.IsChecked
        OnlyScheduledWithoutRules = [bool]$ui.ChkFilterScheduledWithoutRules.IsChecked
        OnlyManualQuery = [bool]$ui.ChkFilterManualQuery.IsChecked
        OnlyNoDeploys = [bool]$ui.ChkFilterNoDeployments.IsChecked
        OnlyNoDeps = [bool]$ui.ChkFilterNoDependents.IsChecked
        OnlyNoAdmins = [bool]$ui.ChkFilterNoAdmins.IsChecked
        OnlyOrphaned = [bool]$ui.ChkFilterOrphaned.IsChecked
    }
    if ($null -eq $script:auditView) {
        Update-SelectAllHeader
        return
    }
    $script:auditView.Filter = {
        param($item)
        if ($null -eq $item) { return $false }
        $f = $script:filterState
        if ($f.HideBuiltIn -and $item.IsBuiltIn) { return $false }
        $collectionType = [string]$item.CollectionType
        if (-not (($collectionType -eq 'Device' -and $f.Device) -or ($collectionType -eq 'User' -and $f.User))) { return $false }
        if ($f.OnlyEmpty -and -not $item.IsEmpty) { return $false }
        if ($f.OnlyIncremental -and -not $item.IsIncremental) { return $false }
        if ($f.OnlyScheduledWithoutRules -and -not $item.IsScheduledWithoutRules) { return $false }
        if ($f.OnlyManualQuery -and -not $item.IsManualQuery) { return $false }
        if ($f.OnlyNoDeploys -and -not $item.NoDeployments) { return $false }
        if ($f.OnlyNoDeps -and -not $item.NoDependents) { return $false }
        if ($f.OnlyNoAdmins -and -not $item.NoAdminRefs) { return $false }
        if ($f.OnlyOrphaned -and -not $item.LooksOrphaned) { return $false }
        if (-not [string]::IsNullOrWhiteSpace($f.Text)) {
            $matchName = ([string]$item.Name).IndexOf($f.Text, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
            $matchId = ([string]$item.CollectionID).IndexOf($f.Text, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
            $matchFolder = ([string]$item.FolderPath).IndexOf($f.Text, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
            if (-not ($matchName -or $matchId -or $matchFolder)) { return $false }
        }
        return $true
    }
    $script:auditView.Refresh()
    Update-AuditBanner
    Update-SelectAllHeader
}

function Show-SelectedCollectionDetails {
    $selected = $ui.GridAudit.SelectedItem
    if ($null -eq $selected -or $null -eq $script:auditData) {
        $ui.GridDetailAdmins.ItemsSource = $null
        $ui.GridDetailDeployments.ItemsSource = $null
        $ui.GridDetailDependents.ItemsSource = $null
        $ui.GridDetailQueries.ItemsSource = $null
        $ui.GridDetailWindows.ItemsSource = $null
        $ui.GridDetailSettings.ItemsSource = $null
        $ui.TxtDetailLimitingCollection.Text = ''
        $ui.TxtDetailScheduledWithoutRules.Text = ''
        $ui.TxtDetailManualQuery.Text = ''
        return
    }
    Initialize-AuditorRowTypes
    $id = [string]$selected.CollectionID
    $admList = New-Object 'System.Collections.Generic.List[CollectionAuditorAdminRow]'
    if ($script:auditData.AdminsByCollection.ContainsKey($id)) {
        foreach ($x in @($script:auditData.AdminsByCollection[$id])) {
            $r = New-Object CollectionAuditorAdminRow
            $r.CollectionID = [string]$x.CollectionID; $r.AdminID = [int]$x.AdminID; $r.LogonName = [string]$x.LogonName; $r.RoleName = [string]$x.RoleName
            $admList.Add($r)
        }
    }
    $depList = New-Object 'System.Collections.Generic.List[CollectionAuditorDeploymentRow]'
    if ($script:auditData.DeploymentsByCollection.ContainsKey($id)) {
        foreach ($x in @($script:auditData.DeploymentsByCollection[$id])) {
            $r = New-Object CollectionAuditorDeploymentRow
            $r.CollectionID = [string]$x.CollectionID; $r.SoftwareName = [string]$x.SoftwareName; $r.FeatureTypeText = [string]$x.FeatureTypeText; $r.IntentText = [string]$x.IntentText; $r.DeploymentTime = [string]$x.DeploymentTime; $r.DeploymentID = [string]$x.DeploymentID
            $depList.Add($r)
        }
    }
    $chList = New-Object 'System.Collections.Generic.List[CollectionAuditorDependentRow]'
    if ($script:auditData.DependentsBySource.ContainsKey($id)) {
        foreach ($x in @($script:auditData.DependentsBySource[$id])) {
            $r = New-Object CollectionAuditorDependentRow
            $r.SourceCollectionID = [string]$x.SourceCollectionID; $r.DependentCollectionID = [string]$x.DependentCollectionID; $r.DependentCollectionName = [string]$x.DependentCollectionName; $r.RelationshipType = [int]$x.RelationshipType; $r.RelationshipTypeText = [string]$x.RelationshipTypeText
            $chList.Add($r)
        }
    }
    $qList = New-Object 'System.Collections.Generic.List[CollectionAuditorQueryRow]'
    if ($script:auditData.QueriesByCollection.ContainsKey($id)) {
        foreach ($x in @($script:auditData.QueriesByCollection[$id])) {
            $r = New-Object CollectionAuditorQueryRow
            $r.CollectionID = [string]$x.CollectionID; $r.RuleName = [string]$x.RuleName; $r.QueryExpression = [string]$x.QueryExpression
            $qList.Add($r)
        }
    }
    $ui.GridDetailAdmins.ItemsSource = $admList
    $ui.GridDetailDeployments.ItemsSource = $depList
    $ui.GridDetailDependents.ItemsSource = $chList
    $ui.GridDetailQueries.ItemsSource = $qList

    $limit = [string]$selected.LimitToCollectionID
    $limitText = 'None'
    if ([string]$selected.LimitingCollection -eq 'Unknown') {
        $limitText = 'Unknown'
    }
    elseif ($limit) {
        $limitText = $limit
        if (-not [string]::IsNullOrWhiteSpace([string]$selected.LimitToCollectionName)) {
            $limitText = ('{0} ({1})' -f $selected.LimitToCollectionName, $limit)
        }
    }
    $ui.TxtDetailLimitingCollection.Text = 'Limiting collection: ' + $limitText
    $scheduledDetail = Get-AuditorText $selected 'ScheduledWithoutRulesDetails'
    if (-not $scheduledDetail) {
        $scheduledDetail = if ([bool](Get-AuditorRowValue -Row $selected -Name 'IsScheduledWithoutRules')) { 'Yes' } else { 'No' }
    }
    $scheduledDetailLabel = 'Scheduled full update without query or include/exclude rules'
    $ui.TxtDetailScheduledWithoutRules.Text = $scheduledDetailLabel + ': ' + $scheduledDetail
    $manualDetail = Get-AuditorText $selected 'ManualQueryDetails'
    if (-not $manualDetail) {
        $manualDetail = if ([bool](Get-AuditorRowValue -Row $selected -Name 'IsManualQuery')) { 'Yes' } else { 'No' }
    }
    $manualDetailLabel = 'Query rules without incremental or scheduled updates'
    $ui.TxtDetailManualQuery.Text = $manualDetailLabel + ': ' + $manualDetail

    $wList = New-Object 'System.Collections.Generic.List[CollectionAuditorWindowRow]'
    $allWindows = Get-AuditorRowValue -Row $script:auditData -Name 'MaintenanceWindowsByCollection'
    if ($null -ne $allWindows -and $allWindows.ContainsKey($id)) {
        foreach ($x in @($allWindows[$id])) {
            $r = New-Object CollectionAuditorWindowRow
            $r.CollectionID = $id
            $r.Name = [string]$x.Name
            $r.Description = [string]$x.Description
            $r.StartTime = [string]$x.StartTime
            $r.Duration = [string]$x.Duration
            $r.Enabled = [string]$x.Enabled
            $wList.Add($r)
        }
    }
    $sList = New-Object 'System.Collections.Generic.List[CollectionAuditorSettingRow]'
    $initialSettings = @(
        @('Last refresh', [string]$selected.LastRefreshTime),
        @('Last change', [string]$selected.LastChangeTime),
        @('Built-in', $(if ($selected.IsBuiltIn) { 'Yes' } else { 'No' })),
        @('Scheduled full update without query or include/exclude rules', $scheduledDetail),
        @('Query rules without incremental or scheduled updates', $manualDetail)
    )
    foreach ($entry in $initialSettings) {
        $r = New-Object CollectionAuditorSettingRow
        $r.Name = [string]$entry[0]; $r.Value = [string]$entry[1]
        $sList.Add($r)
    }
    foreach ($entry in @(
            @('Maintenance windows', (Get-AuditorRowValue -Row $script:auditData -Name 'MaintenanceWindowsAvailable')),
            @('Collection settings', (Get-AuditorRowValue -Row $script:auditData -Name 'SettingsAvailable'))
        )) {
        if ($null -ne $entry[1] -and -not [bool]$entry[1]) {
            $r = New-Object CollectionAuditorSettingRow
            $r.Name = [string]$entry[0]; $r.Value = 'Unavailable (see Log tab)'
            $sList.Add($r)
        }
    }
    $allSettings = Get-AuditorRowValue -Row $script:auditData -Name 'SettingsByCollection'
    if ($null -ne $allSettings -and $allSettings.ContainsKey($id)) {
        foreach ($x in @($allSettings[$id])) {
            $r = New-Object CollectionAuditorSettingRow
            $r.Name = [string]$x.Name; $r.Value = [string]$x.Value
            $sList.Add($r)
        }
    }
    $ui.GridDetailWindows.ItemsSource = $wList
    $ui.GridDetailSettings.ItemsSource = $sList
}

$script:worker = {
    param($State, $ScriptPath, $Job)
    try {
        . $ScriptPath
        $script:auditorContext = $State
        $kind = [string]$Job.Kind
        Write-AuditorLog -Stage -Message ('{0} worker started.' -f $kind)

        if ($kind -eq 'Prefill') {
            $prefill = @{ SiteCode = ''; Provider = ''; SqlServer = ''; DatabaseName = '' }
            $importWatch = [System.Diagnostics.Stopwatch]::StartNew()
            try {
                if (Get-Module -Name ConfigurationManager) {
                    Write-AuditorLog -Stage -Message 'Loading the Configuration Manager module for startup discovery.'
                }
                Import-CmModule
            }
            catch {
                Write-AuditorLog ('Configuration Manager module was not loaded at startup: {0}. Checking the saved console connection.' -f $_.Exception.Message)
            }
            Write-AuditorLog ('Startup Configuration Manager module import finished in {0:N1} s.' -f $importWatch.Elapsed.TotalSeconds)

            $provider = Get-AuditorJobValue -Job $Job -Key 'Provider'
            $sessionSite = Get-AuditorJobValue -Job $Job -Key 'SessionSiteCode'
            $sessionProvider = Get-AuditorJobValue -Job $Job -Key 'SessionProvider'
            $drive = Get-DiscoveryDrive
            $driveSite = ''
            $driveProvider = ''
            if ($null -ne $drive) {
                $driveSite = [string]$drive.Name
                $driveProvider = Get-DriveRoot -Drive $drive
                Write-AuditorLog ('Configuration Manager site drive: {0}; SMS Provider: {1}.' -f $driveSite, $driveProvider)
            }
            $site = ''
            if ($provider) {
                Write-AuditorLog ('Using the SMS Provider entered in the window: {0}' -f $provider)
                if ($sessionSite -and (-not $sessionProvider -or $sessionProvider -eq $provider)) { $site = $sessionSite }
                elseif ($driveSite -and (-not $driveProvider -or $driveProvider -eq $provider)) { $site = $driveSite }
            }
            elseif ($sessionSite -or $sessionProvider) {
                $site = $sessionSite
                $provider = $sessionProvider
                Write-AuditorLog ('Using the main session site drive. Site code: {0}; SMS Provider: {1}.' -f $site, $provider)
                if (-not $provider -and $driveProvider -and (-not $site -or $site -eq $driveSite)) {
                    $provider = $driveProvider
                }
            }
            elseif ($driveSite) {
                $site = $driveSite
                $provider = $driveProvider
            }

            if (-not $provider) {
                Write-AuditorLog -Stage -Message 'Discovering the SMS Provider.'
                $provider = [string](Get-DiscoveredProvider -ProviderMachineName '' -SqlServer '')
            }
            $prefill.Provider = [string]$provider
            try {
                if ($site) {
                    Write-AuditorLog ('Using site code {0} from the ConfigMgr site drive.' -f $site)
                }
                else {
                    Write-AuditorLog -Stage -Message 'Discovering the site code.'
                    $site = Get-DiscoveredSiteCode -SiteCode '' -ProviderMachineName $provider
                }
                $prefill.SiteCode = [string]$site
                if ($provider) {
                    Write-AuditorLog -Stage -Message ('Discovering SQL Server and database for site {0}.' -f $site)
                    $settings = Get-DiscoveredSqlSettings -SqlServer '' -DatabaseName '' -DatabaseSpecified $false -SiteCode $site -ProviderMachineName $provider
                    $prefill.SqlServer = [string]$settings.SqlServer
                    $prefill.DatabaseName = [string]$settings.DatabaseName
                    Write-AuditorLog ('SQL Server: {0}; database: {1}.' -f $prefill.SqlServer, $prefill.DatabaseName)
                }
            }
            catch {
                if ($provider) {
                    Write-AuditorLog ('WARNING: Connection fields were not fully prefilled: {0}' -f $_.Exception.Message)
                }
                else {
                    Write-AuditorLog 'Startup discovery could not find the site without an SMS Provider. Enter the SMS Provider in the Provider field.'
                }
            }
            $State.Result = $prefill
        }
        else {
            $site = Get-AuditorJobValue -Job $Job -Key 'SiteCode'
            $sql = Get-AuditorJobValue -Job $Job -Key 'SqlServer'
            $database = Get-AuditorJobValue -Job $Job -Key 'DatabaseName'
            $provider = Get-AuditorJobValue -Job $Job -Key 'Provider'
            $providerDiscoveryAttempted = $false

            if ($kind -eq 'Audit') {
                if ($site -and $sql -and $database) {
                    Write-AuditorLog 'Site code, SQL Server and database are filled. Skipping connection discovery.'
                    $Job.SiteCode = $site.ToUpperInvariant()
                    $Job.SqlServer = $sql
                    $Job.DatabaseName = $database
                }
                else {
                    if (-not $provider) {
                        Write-AuditorLog -Stage -Message 'Discovering the SMS Provider.'
                        $providerDiscoveryAttempted = $true
                        $provider = [string](Get-DiscoveredProvider -ProviderMachineName '' -SqlServer $sql -SessionProvider (Get-AuditorJobValue -Job $Job -Key 'SessionProvider') -SkipModuleImport)
                    }
                    if ($provider) { Write-AuditorLog ('SMS Provider: {0}' -f $provider) }
                    if (-not $site) {
                        $sessionSite = Get-AuditorJobValue -Job $Job -Key 'SessionSiteCode'
                        $sessionProvider = Get-AuditorJobValue -Job $Job -Key 'SessionProvider'
                        if ($sessionSite -and (-not $provider -or -not $sessionProvider -or $provider -eq $sessionProvider)) {
                            $site = $sessionSite
                            Write-AuditorLog ('Using site code {0} from the main session site drive.' -f $site)
                        }
                        else {
                            Write-AuditorLog -Stage -Message 'Discovering the site code.'
                        }
                    }
                    $Job.SiteCode = Get-DiscoveredSiteCode -SiteCode $site -ProviderMachineName $provider
                    Write-AuditorLog ('Site code: {0}' -f $Job.SiteCode)
                    if (-not $sql -or -not $database) {
                        Write-AuditorLog -Stage -Message 'Discovering SQL Server and database.'
                    }
                    $settings = Get-DiscoveredSqlSettings -SqlServer $sql -DatabaseName $database -DatabaseSpecified ([bool]$database) -SiteCode ([string]$Job.SiteCode) -ProviderMachineName $provider
                    $Job.SqlServer = $settings.SqlServer
                    $Job.DatabaseName = $settings.DatabaseName
                    Write-AuditorLog ('SQL Server: {0}; database: {1}.' -f $Job.SqlServer, $Job.DatabaseName)
                }

                if (-not $provider -and -not $providerDiscoveryAttempted) {
                    $provider = [string](Get-DiscoveredProvider -ProviderMachineName '' -SqlServer (Get-AuditorJobValue -Job $Job -Key 'SqlServer') -SessionProvider (Get-AuditorJobValue -Job $Job -Key 'SessionProvider') -SkipModuleImport)
                }
                $Job.Provider = [string]$provider
                $State.Connection = @{
                    SiteCode = Get-AuditorJobValue -Job $Job -Key 'SiteCode'
                    SqlServer = Get-AuditorJobValue -Job $Job -Key 'SqlServer'
                    DatabaseName = Get-AuditorJobValue -Job $Job -Key 'DatabaseName'
                    Provider = $provider
                }

                $State.Result = Read-FullCollectionAudit -SqlServer $Job.SqlServer -DatabaseName $Job.DatabaseName
            }
            elseif ($kind -in @('Delete', 'Refresh')) {
                if (-not $provider) {
                    Write-AuditorLog -Stage -Message 'Discovering the SMS Provider.'
                    $provider = [string](Get-DiscoveredProvider -ProviderMachineName '' -SqlServer $sql -SessionProvider (Get-AuditorJobValue -Job $Job -Key 'SessionProvider'))
                }
                if (-not $site) {
                    $site = Get-DiscoveredSiteCode -SiteCode '' -ProviderMachineName $provider
                }
                $Job.SiteCode = $site.ToUpperInvariant()
                $Job.Provider = [string]$provider
                $State.Connection = @{
                    SiteCode = $Job.SiteCode
                    SqlServer = $sql
                    DatabaseName = $database
                    Provider = $Job.Provider
                }
                if (-not [bool]$Job.DryRun) {
                    Connect-CmDrive -SiteCode $Job.SiteCode -Provider $Job.Provider
                }
                if ($kind -eq 'Refresh') {
                    if ($Job.ContainsKey('RemoveScheduled') -and [bool]$Job.RemoveScheduled) {
                        $State.Result = Invoke-AuditorScheduleRemoval -Plan @($Job.Plan) -Skipped @($Job.Skipped) -DryRun:([bool]$Job.DryRun)
                    }
                    else {
                        $State.Result = Invoke-AuditorRefreshRemoval -Plan @($Job.Plan) -Skipped @($Job.Skipped) -DryRun:([bool]$Job.DryRun)
                    }
                }
                else {
                    $State.Result = Invoke-CollectionDeletePlan -Plan $Job.Plan -StripAdminScopes:([bool]$Job.StripAdminScopes) -DryRun:([bool]$Job.DryRun)
                }
            }
        }
        Write-AuditorLog ('{0} worker finished.' -f $Job.Kind)
    }
    catch {
        $State.ErrorMsg = Get-AuditorExceptionMessage -Exception $_.Exception
        Write-AuditorLog ('ERROR in {0}: {1}' -f $Job.Kind, $State.ErrorMsg)
    }
    finally {
        $State.Done = $true
    }
}

function Set-AuditorBusy {
    param([bool]$Busy)
    foreach ($name in @('BtnLoadAudit', 'BtnPreviewDelete', 'BtnDeleteChecked', 'BtnRemoveIncremental', 'BtnRemoveScheduled', 'BtnExportAudit', 'BtnExportPlan')) {
        $ui[$name].IsEnabled = -not $Busy
    }
    $ui.BtnCancel.IsEnabled = $Busy
    $ui.BarProgress.Visibility = if ($Busy) { 'Visible' } else { 'Hidden' }
}

function Show-AuditorWorkLog {
    param([Parameter(Mandatory)]$Work)
    $lines = @(Receive-AuditorLog -Work $Work)
    if ($lines.Count -eq 0) { return }
    $ui.TxtLog.AppendText(($lines -join [Environment]::NewLine) + [Environment]::NewLine)
    $ui.TxtLog.ScrollToEnd()
}

function Close-AuditorRunspace {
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

function Update-AuditorCleanup {
    for ($i = $script:cancelledWork.Count - 1; $i -ge 0; $i--) {
        $old = $script:cancelledWork[$i]
        $stopped = $false
        if ($null -ne $old.StopHandle) { $stopped = [bool]$old.StopHandle.IsCompleted }
        if ($stopped -or ([bool]$old.Handle.IsCompleted)) {
            if ([bool]$old.Handle.IsCompleted -and ($null -eq $old.StopHandle -or $stopped)) {
                Show-AuditorWorkLog -Work $old
                $script:cancelledWork.RemoveAt($i)
                Close-AuditorRunspace -Work $old
            }
        }
    }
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
    if ([string]$Job.Kind -in @('Delete', 'Refresh')) {
        foreach ($old in @($script:cancelledWork)) {
            if ([string]$old.Job.Kind -in @('Delete', 'Refresh')) {
                Write-UiLog 'The cancelled delete run is still stopping. Wait for it to stop before starting another delete.'
                return
            }
        }
    }

    $mainSession = Get-AuditorSessionConnection
    if (-not (Get-AuditorJobValue -Job $Job -Key 'SessionSiteCode') -and -not (Get-AuditorJobValue -Job $Job -Key 'SessionProvider')) {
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
    Set-AuditorBusy -Busy $true
    Set-UiStatus -Text ('Running {0}...' -f $Job.Kind)
    $script:timer.Start()
}

function Stop-UiWork {
    if ($null -eq $script:work) { return }
    $work = $script:work
    $script:work = $null
    $work.State.Cancelled = $true
    Show-AuditorWorkLog -Work $work
    Write-UiLog ('Cancelling {0} (step: {1})...' -f $work.Job.Kind, $work.State.Step)
    try {
        $work.StopHandle = $work.PowerShell.BeginStop($null, $null)
    }
    catch {
        Write-UiLog ('Cancel requested, but stop signaled an error: {0}' -f $_.Exception.Message)
    }
    [void]$script:cancelledWork.Add($work)
    if ([string]$work.Job.Kind -eq 'Refresh' -and -not [bool]$work.Job.DryRun) {
        Write-UiLog 'Load Audit to read the current refresh types from the site.'
    }
    Set-AuditorBusy -Busy $false
    Set-UiStatus -Text ('Cancelled {0}.' -f $work.Job.Kind)
}

function Set-AuditorFilledField {
    param([string]$Name, [AllowEmptyString()][AllowNull()][string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return }
    if ([string]::IsNullOrWhiteSpace($ui[$Name].Text)) {
        $ui[$Name].Text = $Value.Trim()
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
        Show-AuditorWorkLog -Work $work
        try { $work.PowerShell.Dispose() } catch { Write-Verbose $_.Exception.Message }
        try { $work.Runspace.Dispose() } catch { Write-Verbose $_.Exception.Message }
    }
    catch {
        if (-not $state.ErrorMsg) { $state.ErrorMsg = $_.Exception.Message }
    }

    Set-UiStatus -Text 'Ready.'
    try {
        if ($null -ne $state.Connection) {
            Set-AuditorFilledField -Name 'TxtSiteCode' -Value $state.Connection.SiteCode
            Set-AuditorFilledField -Name 'TxtSqlServer' -Value $state.Connection.SqlServer
            Set-AuditorFilledField -Name 'TxtDatabase' -Value $state.Connection.DatabaseName
            Set-AuditorFilledField -Name 'TxtProvider' -Value $state.Connection.Provider
        }
        if ($state.ErrorMsg) {
            if ([string]$work.Job.Kind -eq 'Refresh' -and -not [bool]$work.Job.DryRun) {
                Write-UiLog 'Load Audit to read the current refresh types from the site.'
            }
            Write-UiLog ('Stopped: {0}' -f $state.ErrorMsg)
            Set-UiStatus -Text ('Stopped: {0}' -f $state.ErrorMsg)
            return
        }

        switch ([string]$work.Job.Kind) {
            'Prefill' {
                $result = $state.Result
                Set-AuditorFilledField -Name 'TxtSiteCode' -Value $result.SiteCode
                Set-AuditorFilledField -Name 'TxtSqlServer' -Value $result.SqlServer
                Set-AuditorFilledField -Name 'TxtDatabase' -Value $result.DatabaseName
                Set-AuditorFilledField -Name 'TxtProvider' -Value $result.Provider
                Set-UiStatus -Text 'Ready.'
            }
            'Audit' {
                $ui.GridAudit.ItemsSource = $null
                foreach ($col in $ui.GridAudit.Columns) { $col.SortDirection = $null }
                $script:auditData = $state.Result
                $typedRows = ConvertTo-AuditorRowList -Rows @($script:auditData.Rows)
                foreach ($r in $typedRows) {
                    $r.add_PropertyChanged({
                            if (-not $script:updatingHeaderCheck) {
                                Update-AuditBanner
                                Update-SelectAllHeader
                            }
                        })
                }
                $script:auditRows = $typedRows
                $script:auditData.Rows = $typedRows
                $script:auditView = [System.Windows.Data.CollectionViewSource]::GetDefaultView($script:auditRows)
                $ui.GridAudit.ItemsSource = $script:auditView
                Update-AuditFilter
                Show-SelectedCollectionDetails
                $elapsed = $state.Watch.Elapsed.TotalSeconds
                Set-UiStatus -Text ('Loaded {0} collections in {1:N1} s.' -f $script:auditRows.Count, $elapsed)
                Write-UiLog ('Loaded {0} collections ({1} with incremental updates, {2} cleanup candidates) in {3:N1} s.' -f $script:auditRows.Count, $script:auditData.IncrementalCount, $script:auditData.OrphanedCount, $elapsed)
            }
            'Refresh' {
                $summary = $state.Result
                if ($work.Job.ContainsKey('RemoveScheduled') -and [bool]$work.Job.RemoveScheduled) {
                    ConvertTo-AuditorUpdatedSchedule -AuditData $script:auditData -Plan @($summary.Plan)
                }
                else {
                    ConvertTo-AuditorUpdatedRefresh -AuditData $script:auditData -Plan @($summary.Plan)
                }
                Update-AuditFilter
                Show-SelectedCollectionDetails
                Set-UiStatus -Text ([string]$summary.Summary)
                if ([int]$summary.Failed -gt 0) {
                    Write-UiLog 'Some collections failed. Load Audit to read the current refresh types from the site.'
                }
            }
            'Delete' {
                $summary = $state.Result
                $script:currentPlan = ConvertTo-AuditorPlanRowList -Plan @($summary.Plan)
                $ui.GridPlan.ItemsSource = $null
                foreach ($col in $ui.GridPlan.Columns) { $col.SortDirection = $null }
                $ui.GridPlan.ItemsSource = [System.Windows.Data.CollectionViewSource]::GetDefaultView($script:currentPlan)
                $ui.TabBottom.SelectedIndex = 1
                if ($summary.DryRun -gt 0) {
                    Set-UiStatus -Text ('WhatIf finished: {0} would delete, {1} blocked.' -f $summary.DryRun, $summary.Blocked)
                }
                else {
                    Set-UiStatus -Text ('Delete finished: {0} deleted, {1} blocked, {2} failed.' -f $summary.Deleted, $summary.Blocked, $summary.Failed)
                }
            }
        }
    }
    catch {
        Write-UiLog ('Could not show the result: {0}' -f $_.Exception.Message)
        Set-UiStatus -Text ('Error: {0}' -f $_.Exception.Message)
    }
    finally {
        Set-AuditorBusy -Busy $false
    }
}

$script:timer = New-Object -TypeName 'System.Windows.Threading.DispatcherTimer'
$script:timer.Interval = [TimeSpan]::FromMilliseconds(200)
$script:timer.Add_Tick({
        try {
            Update-AuditorCleanup
            if ($null -eq $script:work) {
                if ($script:cancelledWork.Count -eq 0) { $script:timer.Stop() }
                return
            }
            Show-AuditorWorkLog -Work $script:work
            $state = $script:work.State
            $elapsed = $state.Watch.Elapsed.TotalSeconds
            $stepElapsed = $elapsed - [double]$state.StepStarted
            Set-UiStatus -Text ('{0} ({1:N0} s) - {2}' -f $script:work.Job.Kind, $elapsed, $state.Step)
            if ($stepElapsed -ge 60.0 -and ($script:work.WarnedStep -ne [int]$state.StepNumber -or ($elapsed - [double]$script:work.LastWarning) -ge 60.0)) {
                $script:work.WarnedStep = [int]$state.StepNumber
                $script:work.LastWarning = $elapsed
                Write-UiLog ('WARNING: Step still running after {0:N0} s: {1}. Use Cancel to stop.' -f $stepElapsed, $state.Step)
            }
            if ([bool]$state.Done -or [bool]$script:work.Handle.IsCompleted) {
                Complete-UiWork
            }
        }
        catch {
            Write-UiLog ('Timer update failed: {0}' -f $_.Exception.Message)
        }
    })

function Get-CheckedCollectionIds {
    if ($null -eq $script:auditData) { return @() }
    return @($script:auditData.Rows | Where-Object { $_.Selected } | ForEach-Object { [string]$_.CollectionID })
}

$ui.BtnLoadAudit.Add_Click({
        Start-UiWork -Job @{
            Kind = 'Audit'
            SiteCode = $ui.TxtSiteCode.Text.Trim()
            SqlServer = $ui.TxtSqlServer.Text.Trim()
            DatabaseName = $ui.TxtDatabase.Text.Trim()
            Provider = $ui.TxtProvider.Text.Trim()
        }
    })

$ui.BtnCancel.Add_Click({ Stop-UiWork })

foreach ($filterBox in @('ChkHideBuiltIn', 'ChkFilterEmpty', 'ChkFilterIncremental', 'ChkFilterScheduledWithoutRules', 'ChkFilterManualQuery', 'ChkFilterNoDeployments', 'ChkFilterNoDependents', 'ChkFilterNoAdmins', 'ChkFilterOrphaned')) {
    $ui[$filterBox].Add_Checked({ Update-AuditFilter })
    $ui[$filterBox].Add_Unchecked({ Update-AuditFilter })
}
$script:filterDebounceTimer = New-Object -TypeName 'System.Windows.Threading.DispatcherTimer'
$script:filterDebounceTimer.Interval = [TimeSpan]::FromMilliseconds(350)
$script:filterDebounceTimer.Add_Tick({
        $script:filterDebounceTimer.Stop()
        Update-AuditFilter
    })
$ui.TxtNameFilter.Add_TextChanged({
        $script:filterDebounceTimer.Stop()
        $script:filterDebounceTimer.Start()
    })
$ui.TxtNameFilter.Add_KeyDown({
        $e = $args[1]
        if ($e.Key -eq [System.Windows.Input.Key]::Enter) {
            Update-AuditFilter
            $e.Handled = $true
        }
    })
foreach ($typeFilter in @('ChkFilterDevice', 'ChkFilterUser')) {
    $ui[$typeFilter].Add_Checked({ Update-AuditFilter })
    $ui[$typeFilter].Add_Unchecked({ Update-AuditFilter })
}

$ui.BtnClearFilters.Add_Click({
        $script:filterDebounceTimer.Stop()
        $ui.TxtNameFilter.Text = ''
        $ui.ChkFilterDevice.IsChecked = $true
        $ui.ChkFilterUser.IsChecked = $true
        $ui.ChkHideBuiltIn.IsChecked = $true
        foreach ($filterBox in @('ChkFilterEmpty', 'ChkFilterIncremental', 'ChkFilterScheduledWithoutRules', 'ChkFilterManualQuery', 'ChkFilterNoDeployments', 'ChkFilterNoDependents', 'ChkFilterNoAdmins', 'ChkFilterOrphaned')) {
            $ui[$filterBox].IsChecked = $false
        }
        Update-AuditFilter
    })

function Show-AuditorRefreshRemovalPreview {
    param([switch]$Scheduled)
    $action = if ($Scheduled) { 'Remove scheduled updates' } else { 'Remove incremental updates' }
        if ($null -eq $script:auditData) {
            Write-UiLog ('Load the audit before {0}.' -f $action.Substring(0, 1).ToLowerInvariant().Replace('remove ', 'removing '))
            return
        }
        if ($null -ne $script:work) {
            Write-UiLog ('Wait for the current operation to finish before using {0}.' -f $action)
            return
        }
        $rows = @($script:auditData.Rows | Where-Object { $_.Selected })
        if ($rows.Count -eq 0) {
            $collectionWord = if ($Scheduled) { 'collection' } else { 'device collection' }
            Write-UiLog ('Check at least one {0} before using {1}.' -f $collectionWord, $action)
            return
        }
        $plan = if ($Scheduled) { Get-AuditorScheduleRemovalPlan -Rows $rows } else { Get-AuditorRefreshRemovalPlan -Rows $rows }
        foreach ($skip in @($plan.Skipped)) {
            if ($null -eq $skip) { continue }
            Write-UiLog ('SKIP {0} ({1}): {2}.' -f $skip.Name, $skip.CollectionID, $skip.Reason)
        }
        if (@($plan.Changes).Count -eq 0) {
            if ($Scheduled) { Write-UiLog 'No checked collections are flagged as Scheduled full update without query or include/exclude rules.' }
            else { Write-UiLog 'No checked device collections have incremental updates that can be removed.' }
            $noneText = if ($Scheduled) { 'No checked collections to change. See the Log tab for skipped collections.' } else { 'No checked device collections to change. See the Log tab for skipped collections.' }
            Set-UiStatus -Text $noneText
            return
        }

        $dryRun = [bool]$ui.ChkDryRun.IsChecked
        $previewXaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Remove incremental updates" Width="1100" Height="550" MinWidth="760" MinHeight="380"
        WindowStartupLocation="CenterOwner" FontFamily="Segoe UI" FontSize="13">
  <DockPanel Margin="10">
    <TextBlock x:Name="TxtPreview" DockPanel.Dock="Top" TextWrapping="Wrap" Margin="0,0,0,8"/>
    <WrapPanel DockPanel.Dock="Bottom" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,8,0,0">
      <Button x:Name="BtnApply" MinWidth="90" Padding="10,4" Margin="0,0,6,0"/>
      <Button x:Name="BtnCancelPreview" Content="Cancel" IsCancel="True" MinWidth="90" Padding="10,4"/>
    </WrapPanel>
    <DataGrid x:Name="GridPreview" AutoGenerateColumns="False" IsReadOnly="True" CanUserAddRows="False" HorizontalScrollBarVisibility="Auto" VerticalScrollBarVisibility="Auto" FrozenColumnCount="2">
      <DataGrid.Columns>
        <DataGridTextColumn Header="Collection ID" Binding="{Binding CollectionID}" Width="110" MinWidth="110"/>
        <DataGridTextColumn Header="Name" Binding="{Binding Name}" Width="*" MinWidth="280"/>
        <DataGridTextColumn Header="Current refresh type" Binding="{Binding CurrentRefreshTypeText}" Width="250" MinWidth="250"/>
        <DataGridTextColumn Header="Resulting refresh type" Binding="{Binding ResultingRefreshType}" Width="320" MinWidth="320"/>
      </DataGrid.Columns>
    </DataGrid>
  </DockPanel>
</Window>
"@
        $dialog = [System.Windows.Markup.XamlReader]::Parse($previewXaml)
        $dialog.Owner = $window
        $dialog.Title = $action
        Initialize-AuditorWindowSize -TargetWindow $dialog
        $mode = if ($dryRun) { 'WHATIF (no changes will be made)' } else { 'LIVE (changes via ConfigMgr provider)' }
        $previewPattern = if ($Scheduled) { '{0}. Device and user collections to change: {1}. Skipped: {2} (see Log tab).' } else { '{0}. Device collections to change: {1}. Skipped: {2} (see Log tab).' }
        $dialog.FindName('TxtPreview').Text = ($previewPattern -f $mode, @($plan.Changes).Count, @($plan.Skipped).Count)
        $dialog.FindName('GridPreview').ItemsSource = @($plan.Changes)
        $apply = $dialog.FindName('BtnApply')
        $apply.Content = if ($dryRun) { 'Run WhatIf' } else { 'Apply' }
        $script:refreshPreviewDialog = $dialog
        $apply.Add_Click({ $script:refreshPreviewDialog.DialogResult = $true })
        $accepted = $dialog.ShowDialog()
        $script:refreshPreviewDialog = $null
        if ($accepted -ne $true) {
            Write-UiLog ('{0} cancelled at preview.' -f $action)
            return
        }

        Start-UiWork -Job @{
            Kind = 'Refresh'
            RemoveScheduled = [bool]$Scheduled
            SiteCode = $ui.TxtSiteCode.Text.Trim()
            SqlServer = $ui.TxtSqlServer.Text.Trim()
            DatabaseName = $ui.TxtDatabase.Text.Trim()
            Provider = $ui.TxtProvider.Text.Trim()
            Plan = @($plan.Changes)
            Skipped = @($plan.Skipped)
            DryRun = $dryRun
        }
}

$ui.BtnRemoveIncremental.Add_Click({ Show-AuditorRefreshRemovalPreview })
$ui.BtnRemoveScheduled.Add_Click({ Show-AuditorRefreshRemovalPreview -Scheduled })

$ui.BtnSelectAll.Add_Click({
        if ($null -eq $script:auditView) { return }
        $script:updatingHeaderCheck = $true
        try {
            foreach ($row in @($script:auditView)) {
                if (-not $row.IsBuiltIn) { $row.Selected = $true }
            }
        }
        finally {
            $script:updatingHeaderCheck = $false
        }
        Update-AuditBanner
        Update-SelectAllHeader
    })

$ui.BtnSelectNone.Add_Click({
        if ($null -eq $script:auditData) { return }
        $script:updatingHeaderCheck = $true
        try {
            foreach ($row in @($script:auditData.Rows)) { $row.Selected = $false }
        }
        finally {
            $script:updatingHeaderCheck = $false
        }
        Update-AuditBanner
        Update-SelectAllHeader
    })

$ui.ChkSelectAllHeader.Add_Click({
        if ($script:updatingHeaderCheck -or $null -eq $script:auditView) { return }
        $check = ([bool]$ui.ChkSelectAllHeader.IsChecked)
        $script:updatingHeaderCheck = $true
        try {
            foreach ($row in @($script:auditView)) {
                if (-not $row.IsBuiltIn) { $row.Selected = $check }
            }
        }
        finally {
            $script:updatingHeaderCheck = $false
        }
        Update-AuditBanner
        Update-SelectAllHeader
    })

$ui.GridAudit.Add_SelectionChanged({ Show-SelectedCollectionDetails })
$ui.GridAudit.Add_CurrentCellChanged({ Update-AuditBanner })

$ui.BtnPreviewDelete.Add_Click({
        if ($null -eq $script:auditData) {
            Write-UiLog 'Load the audit before previewing a delete plan.'
            return
        }
        $ids = @(Get-CheckedCollectionIds)
        if ($ids.Count -eq 0) {
            Write-UiLog 'Check at least one collection before previewing a delete plan.'
            return
        }
        $planParams = @{
            AuditData = $script:auditData
            SelectedIds = $ids
            IncludeExternalDependents = ([bool]$ui.ChkIncludeExternal.IsChecked)
            StripAdminScopes = ([bool]$ui.ChkStripAdmins.IsChecked)
            RemoveMembershipRules = ([bool]$ui.ChkRemoveMembershipRules.IsChecked)
        }
        $script:currentPlan = @(New-CollectionDeletePlan @planParams)
        $script:currentPlan = ConvertTo-AuditorPlanRowList -Plan $script:currentPlan
        $ui.GridPlan.ItemsSource = $null
        foreach ($col in $ui.GridPlan.Columns) { $col.SortDirection = $null }
        $ui.GridPlan.ItemsSource = [System.Windows.Data.CollectionViewSource]::GetDefaultView($script:currentPlan)
        $ui.TabBottom.SelectedIndex = 1
        $readyCount = @($script:currentPlan | Where-Object { $_.CanDelete }).Count
        $blockedCount = @($script:currentPlan | Where-Object { -not $_.CanDelete }).Count
        foreach ($planItem in $script:currentPlan) {
            if ($planItem.Warnings) {
                Write-UiLog ('WARNING {0} ({1}): {2}' -f $planItem.Name, $planItem.CollectionID, $planItem.Warnings)
            }
        }
        Write-UiLog ('Delete plan built: {0} ready to delete, {1} blocked.' -f $readyCount, $blockedCount)
        Set-UiStatus -Text ('Delete plan: {0} ready, {1} blocked.' -f $readyCount, $blockedCount)
    })

$ui.BtnDeleteChecked.Add_Click({
        if ($null -eq $script:auditData) {
            Write-UiLog 'Load the audit before deleting collections.'
            return
        }
        $ids = @(Get-CheckedCollectionIds)
        if ($ids.Count -eq 0) {
            Write-UiLog 'Check at least one collection to delete.'
            return
        }
        $strip = [bool]$ui.ChkStripAdmins.IsChecked
        $includeExt = [bool]$ui.ChkIncludeExternal.IsChecked
        $removeRules = [bool]$ui.ChkRemoveMembershipRules.IsChecked
        $dryRun = [bool]$ui.ChkDryRun.IsChecked

        $planParams = @{
            AuditData = $script:auditData
            SelectedIds = $ids
            IncludeExternalDependents = $includeExt
            StripAdminScopes = $strip
            RemoveMembershipRules = $removeRules
        }
        $plan = @(New-CollectionDeletePlan @planParams)
        $script:currentPlan = ConvertTo-AuditorPlanRowList -Plan $plan
        $ui.GridPlan.ItemsSource = $null
        foreach ($col in $ui.GridPlan.Columns) { $col.SortDirection = $null }
        $ui.GridPlan.ItemsSource = [System.Windows.Data.CollectionViewSource]::GetDefaultView($script:currentPlan)
        $ui.TabBottom.SelectedIndex = 1

        $deletable = @($plan | Where-Object { $_.CanDelete })
        $blocked = @($plan | Where-Object { -not $_.CanDelete })
        $autoAdded = @($deletable | Where-Object { $_.Source -eq 'Auto-added referencing collection' })
        $adminCount = 0
        $deployCount = 0
        $windowCount = 0
        $warningCount = 0
        foreach ($item in $deletable) {
            $windowCount += [int]$item.MaintenanceWindowCount
            if ($item.Warnings) { $warningCount++ }
            if ($strip) { $adminCount += [int]$item.AdminCount }
            $deployCount += [int]$item.DeploymentCount
        }

        if ($deletable.Count -eq 0) {
            [void][System.Windows.MessageBox]::Show(
                ('All {0} selected collection(s) are blocked. Check the Delete Plan tab for blockers.' -f $blocked.Count),
                'Nothing to Delete',
                [System.Windows.MessageBoxButton]::OK,
                [System.Windows.MessageBoxImage]::Warning
            )
            return
        }

        $ruleConfirmLines = New-Object 'System.Collections.Generic.List[string]'
        if ($removeRules) {
            $includeRuleCount = 0
            $excludeRuleCount = 0
            $excludeWarningCount = 0
            foreach ($item in $deletable) {
                foreach ($rule in @(Get-AuditorPlanRuleRemoval -Item $item)) {
                    if ($null -eq $rule) { continue }
                    if ([int]$rule.RelationshipType -eq 2) { $includeRuleCount++ }
                    if ([int]$rule.RelationshipType -eq 3) { $excludeRuleCount++ }
                    if ($rule.IsWarning) { $excludeWarningCount++ }
                }
            }
            $ruleConfirmLines.Add(('Include membership rules to remove: {0}' -f $includeRuleCount))
            $ruleConfirmLines.Add(('Exclude membership rules to remove: {0}' -f $excludeRuleCount))
            if ($excludeWarningCount -gt 0) {
                $ruleConfirmLines.Add(('Warning: exclude membership rules to remove for collections with members or unknown member count: {0}' -f $excludeWarningCount))
            }
        }

        $modeText = if ($dryRun) { 'WHATIF (no changes will be made)' } else { 'LIVE DELETE (permanent changes via ConfigMgr provider)' }
        $promptLines = @(
            ('Mode: {0}' -f $modeText),
            '',
            ('Collections to delete          : {0}' -f $deletable.Count),
            ('Auto-added collections using this as limiting collection or in include/exclude membership rules: {0}' -f $autoAdded.Count),
            ('Blocked / skipped              : {0}' -f $blocked.Count),
            ('Administrative users to remove the collections from: {0}' -f $adminCount),
            ('Targeted deployments removed   : {0}' -f $deployCount),
            ('Maintenance windows removed    : {0}' -f $windowCount),
            ('Collections with warnings      : {0} (see Delete Plan)' -f $warningCount)
        )
        foreach ($line in $ruleConfirmLines) { $promptLines += $line }
        $promptLines += ''
        $promptLines += 'Proceed?'
        $prompt = $promptLines -join [Environment]::NewLine

        $icon = if ($dryRun -and $warningCount -eq 0) { [System.Windows.MessageBoxImage]::Information } else { [System.Windows.MessageBoxImage]::Warning }
        $answer = [System.Windows.MessageBox]::Show($prompt, 'Confirm Collection Delete', [System.Windows.MessageBoxButton]::YesNo, $icon)
        if ($answer -ne [System.Windows.MessageBoxResult]::Yes) {
            Write-UiLog 'Delete cancelled at confirmation dialog.'
            return
        }

        Start-UiWork -Job @{
            Kind = 'Delete'
            SiteCode = $ui.TxtSiteCode.Text.Trim()
            SqlServer = $ui.TxtSqlServer.Text.Trim()
            DatabaseName = $ui.TxtDatabase.Text.Trim()
            Provider = $ui.TxtProvider.Text.Trim()
            Plan = $plan
            StripAdminScopes = $strip
            DryRun = $dryRun
        }
    })

$ui.BtnExportAudit.Add_Click({
        if ($null -eq $script:auditData) {
            Write-UiLog 'Load the audit before exporting.'
            return
        }
        $dialog = New-Object Microsoft.Win32.SaveFileDialog
        $dialog.Filter = 'CSV files (*.csv)|*.csv|All files (*.*)|*.*'
        $dialog.FileName = 'collection-audit.csv'
        if ($dialog.ShowDialog() -eq $true) {
            try {
                $rowsToExport = if ($null -ne $script:auditView) { @($script:auditView) } else { @($script:auditData.Rows) }
                Export-AuditCsv -Rows $rowsToExport -Path $dialog.FileName
                Write-UiLog ('Exported {0} audit rows to {1}.' -f $rowsToExport.Count, $dialog.FileName)
            }
            catch {
                Write-UiLog ('Export failed: {0}' -f $_.Exception.Message)
            }
        }
    })

$ui.BtnExportPlan.Add_Click({
        if (@($script:currentPlan).Count -eq 0) {
            Write-UiLog 'Preview or run a delete plan before exporting.'
            return
        }
        $dialog = New-Object Microsoft.Win32.SaveFileDialog
        $dialog.Filter = 'CSV files (*.csv)|*.csv|All files (*.*)|*.*'
        $dialog.FileName = 'collection-delete-plan.csv'
        if ($dialog.ShowDialog() -eq $true) {
            try {
                Export-DeletePlanCsv -Plan $script:currentPlan -Path $dialog.FileName
                Write-UiLog ('Exported {0} delete plan rows to {1}.' -f @($script:currentPlan).Count, $dialog.FileName)
            }
            catch {
                Write-UiLog ('Export failed: {0}' -f $_.Exception.Message)
            }
        }
    })

$window.Add_ContentRendered({
        try {
            $session = Get-AuditorSessionConnection
            if ($null -eq $script:work) {
                Start-UiWork -Job @{
                    Kind = 'Prefill'
                    Provider = $ui.TxtProvider.Text.Trim()
                    SessionSiteCode = [string]$session.SiteCode
                    SessionProvider = [string]$session.Provider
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

Initialize-AuditorWindowSize -TargetWindow $window
[void]$window.ShowDialog()
