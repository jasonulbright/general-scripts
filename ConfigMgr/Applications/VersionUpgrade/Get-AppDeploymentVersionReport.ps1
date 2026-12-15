<#
.SYNOPSIS
    Compares every deployed ConfigMgr application with the software that the site database has inventoried, and
    reports the data you need to build an upgrade deployment.
.DESCRIPTION
    Read-only and standalone: it needs no ConfigurationManager console module and no site drive.

    1. Deployed applications. Asks the SMS Provider (WMI, namespace root\SMS\site_<code>) for every current,
       enabled, non-expired application that has a deployment (SMS_ApplicationLatest, IsDeployed = 1). For each one it
       reads the application version (SoftwareVersion), the deployment types (SDMPackageXML) and the existing
       deployments (SMS_DeploymentSummary, FeatureType 1).
    2. Inventoried applications. Asks the site database (SQL Server) for the Add or Remove Programs inventory of every
       client: v_GS_ADD_REMOVE_PROGRAMS and v_GS_ADD_REMOVE_PROGRAMS_64, grouped by display name, publisher, version
       and product code, with the number of devices for each group.
    3. Comparison. Matches each deployed application to the inventoried application and computes the LOWEST installed
       version (a real version compare, not a text compare), the highest installed version, and how many installs are
       below the version that you deploy.

    Matching, in order: (1) a row of -NameMapPath, (2) the MSI product code of the deployment type against the product
    code of the inventory, (3) the display name after the publisher, the architecture and the version are removed from
    it. -LooseMatch also accepts a name that starts with the other name. The report says how each match was made.
    Names are an approximation. Check the match before you deploy, and use -NameMapPath for the ones that are wrong.

    For every application the report lists what a deployment needs: the deployed version, the lowest installed
    version, the install and uninstall command line, the content location, the detection data, the execution context,
    the existing deployments, and a WQL query for a collection of the devices that are below the deployed version.

    The counts are installs, not devices: a device that has the same product twice (for example 32-bit and 64-bit) is
    counted twice. Use -IncludeDevices for the names of the devices that are below the deployed version.
.PARAMETER SiteCode
    3-character site code.
.PARAMETER SMSProvider
    SMS Provider server host name. Also the SQL Server host name unless -SqlServer is given.
.PARAMETER SqlServer
    SQL Server of the site database, as host, host\instance or host,port. Default: the value of -SMSProvider.
.PARAMETER Database
    Site database name. Default: CM_<SiteCode>.
.PARAMETER NamePattern
    Wildcard on the application name. Default: * (all deployed applications).
.PARAMETER NameMapPath
    CSV with the columns ApplicationName and InventoryName. InventoryName is a wildcard that is matched against the
    Add or Remove Programs display name. Overrides the automatic match for that application.
.PARAMETER LooseMatch
    Also match when one normalized name starts with the other. Finds more, and finds wrong ones: check the result.
.PARAMETER IncludeDevices
    Adds the names of the devices that are below the deployed version. One more query per application.
.PARAMETER IncludeUnmatched
    Also writes the inventoried applications that no deployed application matched, to the file with the suffix
    -unmatched (needs -OutputPath) and as a count in the summary.
.PARAMETER OutputPath
    Folder for the CSV and the JSON file. Without it, the script writes the report to the console only.
.PARAMETER PassThru
    Returns the result objects to the pipeline.
.EXAMPLE
    .\Get-AppDeploymentVersionReport.ps1 -SiteCode 'PS1' -SMSProvider 'sccm01.contoso.com'
.EXAMPLE
    .\Get-AppDeploymentVersionReport.ps1 -SiteCode 'PS1' -SMSProvider 'sccm01.contoso.com' -SqlServer 'sql01\CM' `
        -NamePattern '*Chrome*' -IncludeDevices -OutputPath C:\Reports
.NOTES
    Needs: read access to the SMS Provider (Read-only Analyst or better) and db_datareader on the site database
    (the smsschm_users or a reporting role is enough). Windows PowerShell 5.1 or PowerShell 7 on Windows.
    Schema references: Software inventory views, Hardware inventory views, SMS_ApplicationLatest and
    SMS_DeploymentSummary on Microsoft Learn.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('\A[A-Za-z0-9]{3}\z')][string]$SiteCode,
    [Parameter(Mandatory)][string]$SMSProvider,
    [ValidatePattern('\A[A-Za-z0-9_.\\,-]+\z')][string]$SqlServer,
    [ValidatePattern('\A[A-Za-z0-9_]+\z')][string]$Database,
    [string]$NamePattern = '*',
    [string]$NameMapPath,
    [switch]$LooseMatch,
    [switch]$IncludeDevices,
    [switch]$IncludeUnmatched,
    [string]$OutputPath,
    [switch]$PassThru
)

$ErrorActionPreference = 'Stop'
if (-not $SqlServer) { $SqlServer = $SMSProvider }
if (-not $Database) { $Database = "CM_$SiteCode" }
if ($SqlServer -notmatch '\A[A-Za-z0-9_.\\,-]+\z') { throw "The SQL Server name '$SqlServer' has characters that are not allowed." }

# ---------------------------------------------------------------- helpers

function ConvertTo-VersionOrNull {
    # The first dotted number of the text as a 4-part version, so that 1.2 and 1.2.0.0 compare as equal.
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $m = [regex]::Match($Text, '\d+(\.\d+){0,3}')
    if (-not $m.Success) { return $null }
    $parts = @($m.Value -split '\.')
    while ($parts.Count -lt 4) { $parts += '0' }
    $v = $null
    if ([version]::TryParse(($parts -join '.'), [ref]$v)) { return $v }
    return $null
}

function Format-VersionText {
    param($Version, [string]$Raw)
    if ($Raw) { return $Raw }
    if ($Version) { return $Version.ToString() }
    return ''
}

function Get-NameKey {
    # Lower-case words of a display name without the architecture and the dotted versions. Returns the full key and, when
    # the name starts with the first word of the publisher, a second key without it ("Google Chrome" and "Chrome").
    param([string]$Name, [string]$Publisher)
    if ([string]::IsNullOrWhiteSpace($Name)) { return @() }
    $n = $Name.ToLowerInvariant()
    $n = $n -replace '\b(x64|x86|amd64|win64|win32|64-bit|32-bit|64 bit|32 bit)\b', ' '
    $n = $n -replace '\bv?\d+(\.\d+)+\b', ' '
    $n = $n -replace '[^a-z0-9]+', ' '
    $n = ($n -replace '\s+', ' ').Trim()
    if (-not $n) { return @() }
    $keys = @($n)
    if ($Publisher) {
        $p = (($Publisher.ToLowerInvariant() -replace '[^a-z0-9]+', ' ') -replace '\s+', ' ').Trim()
        $first = ($p -split ' ')[0]
        if ($first -and $n.StartsWith("$first ")) { $keys += $n.Substring($first.Length + 1) }
    }
    return $keys
}

function ConvertTo-WqlText {
    param([string]$Text)
    return ($Text -replace '\\', '\\\\' -replace '"', '\"')
}

function Invoke-SqlRows {
    param([Parameter(Mandatory)][string]$Query, [hashtable]$Parameters = @{})
    $cs = "Server=$SqlServer;Database=$Database;Integrated Security=SSPI;ApplicationIntent=ReadOnly;Application Name=Get-AppDeploymentVersionReport"
    $conn = New-Object System.Data.SqlClient.SqlConnection $cs
    try {
        $conn.Open()
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = $Query
        $cmd.CommandTimeout = 300
        foreach ($k in $Parameters.Keys) { [void]$cmd.Parameters.AddWithValue("@$k", $Parameters[$k]) }
        $reader = $cmd.ExecuteReader()
        $rows = New-Object System.Collections.Generic.List[object]
        while ($reader.Read()) {
            $row = [ordered]@{}
            for ($i = 0; $i -lt $reader.FieldCount; $i++) {
                $val = $reader.GetValue($i)
                if ($val -is [System.DBNull]) { $val = $null }
                $row[$reader.GetName($i)] = $val
            }
            $rows.Add([pscustomobject]$row)
        }
        $reader.Close()
        return , $rows
    }
    finally { $conn.Dispose() }
}

function Get-DeploymentTypeInfo {
    # Reads the digest XML of an application. The element names follow the digest that the console writes; a missing
    # element gives an empty value and is never an error.
    param([string]$Xml)
    $result = @()
    if ([string]::IsNullOrWhiteSpace($Xml)) { return $result }
    try { $doc = [xml]$Xml } catch { Write-Verbose "The application XML does not parse. $($_.Exception.Message)"; return $result }
    $text = {
        param($node, $xpath)
        $n = $node.SelectSingleNode($xpath)
        if ($n -and $n.InnerText) { return $n.InnerText.Trim() }
        return ''
    }
    foreach ($dt in $doc.SelectNodes("//*[local-name()='DeploymentType']")) {
        $arg = {
            param($action, $name)
            & $text $dt (".//*[local-name()='$action']//*[local-name()='Arg'][@Name='$name']")
        }
        $install = & $arg 'InstallAction' 'InstallCommandLine'
        if (-not $install) { $install = & $text $dt ".//*[local-name()='InstallCommandLine']" }
        $uninstall = & $arg 'UninstallAction' 'InstallCommandLine'
        if (-not $uninstall) { $uninstall = & $text $dt ".//*[local-name()='UninstallCommandLine']" }
        $installer = $dt.SelectSingleNode(".//*[local-name()='Installer']")
        $technology = ''
        if ($installer -and $installer.Attributes['Technology']) { $technology = $installer.Attributes['Technology'].Value }
        $settings = $dt.SelectNodes(".//*[local-name()='EnhancedDetectionMethod']//*[local-name()='SimpleSetting']")
        $productCode = & $text $dt ".//*[local-name()='ProductCode']"
        $detection = 'Not found in the application XML'
        if ($productCode) { $detection = "Windows Installer product code $productCode" }
        elseif ($settings -and $settings.Count -gt 0) { $detection = "Enhanced detection method, $($settings.Count) setting(s): check it in the console" }
        elseif ($dt.SelectSingleNode(".//*[local-name()='DetectAction']")) { $detection = 'Custom detection (script or other): check it in the console' }
        $result += [pscustomobject]@{
            Name             = & $text $dt "*[local-name()='Title']"
            Technology       = $technology
            InstallCommand   = $install
            UninstallCommand = $uninstall
            ContentLocation  = & $text $dt ".//*[local-name()='Contents']//*[local-name()='Location']"
            ExecutionContext = & $arg 'InstallAction' 'ExecutionContext'
            RebootBehavior   = & $arg 'InstallAction' 'PostInstallBehavior'
            MaxRuntimeMins   = & $arg 'InstallAction' 'MaxExecuteTime'
            ProductCode      = $productCode
            Detection        = $detection
        }
    }
    return $result
}

# ---------------------------------------------------------------- 1. deployed applications (SMS Provider)

$namespace = "root\SMS\site_$SiteCode"
Write-Host "Reading deployed applications from $SMSProvider ($namespace)..." -ForegroundColor Cyan
$session = New-CimSession -ComputerName $SMSProvider
try {
    $appQuery = 'SELECT * FROM SMS_ApplicationLatest WHERE IsDeployed = 1 AND IsExpired = 0 AND IsEnabled = 1 AND IsBundle = 0'
    $apps = @(Get-CimInstance -CimSession $session -Namespace $namespace -Query $appQuery |
            Where-Object { $_.LocalizedDisplayName -like $NamePattern } | Sort-Object LocalizedDisplayName)
    if ($apps.Count -eq 0) {
        Write-Host "No deployed application matches '$NamePattern'." -ForegroundColor Yellow
        return
    }
    $depSummary = @(Get-CimInstance -CimSession $session -Namespace $namespace -Query 'SELECT * FROM SMS_DeploymentSummary WHERE FeatureType = 1')

    $deployed = foreach ($app in $apps) {
        # SDMPackageXML is a lazy property: a query does not return it, a read by key does.
        $full = $app
        try { $full = Get-CimInstance -CimSession $session -InputObject $app -ErrorAction Stop } catch { Write-Verbose "No full read of $($app.LocalizedDisplayName). $($_.Exception.Message)" }
        $dts = @(Get-DeploymentTypeInfo -Xml $full.SDMPackageXML)

        $versionRaw = [string]$app.SoftwareVersion
        $versionSource = 'Application version field'
        $version = ConvertTo-VersionOrNull $versionRaw
        if (-not $version) {
            $fromName = [regex]::Match($app.LocalizedDisplayName, '\bv?(\d+(\.\d+)+)\b')
            if ($fromName.Success) { $versionRaw = $fromName.Groups[1].Value; $version = ConvertTo-VersionOrNull $versionRaw; $versionSource = 'Application name' }
            else { $versionSource = 'None: set the Software version of the application' }
        }

        $deps = @($depSummary | Where-Object { $_.ApplicationName -eq $app.LocalizedDisplayName } | ForEach-Object {
                $d = $_
                $intent = switch ([int]$d.DeploymentIntent) { 1 { 'Required' } 2 { 'Available' } 3 { 'Simulate' } default { "Intent $($d.DeploymentIntent)" } }
                $action = switch ([int]$d.DesiredConfigType) { 1 { 'Install' } 2 { 'Uninstall' } default { "Action $($d.DesiredConfigType)" } }
                [pscustomobject]@{ Intent = $intent; Action = $action; Collection = $d.CollectionName; CollectionID = $d.CollectionID; Targeted = [int]$d.NumberTargeted; Success = [int]$d.NumberSuccess; Errors = [int]$d.NumberErrors }
            })

        [pscustomobject]@{
            Name = $app.LocalizedDisplayName; Manufacturer = [string]$app.Manufacturer
            Version = $version; VersionText = $versionRaw; VersionSource = $versionSource
            CI_ID = $app.CI_ID; CI_UniqueID = $app.CI_UniqueID; PackageID = [string]$app.PackageID
            DeploymentTypes = $dts; Deployments = $deps
        }
    }
}
finally { if ($session) { Remove-CimSession $session } }

# ---------------------------------------------------------------- 2. inventoried applications (site database)

Write-Host "Reading inventoried applications from $SqlServer / $Database..." -ForegroundColor Cyan
$inventorySql = @'
SELECT Src, DisplayName0, Publisher0, Version0, ProdID0, COUNT(DISTINCT ResourceID) AS Installs
FROM (
    SELECT 'ARP' AS Src, ResourceID, DisplayName0, Publisher0, Version0, ProdID0 FROM v_GS_ADD_REMOVE_PROGRAMS
    UNION ALL
    SELECT 'ARP64' AS Src, ResourceID, DisplayName0, Publisher0, Version0, ProdID0 FROM v_GS_ADD_REMOVE_PROGRAMS_64
) AS A
WHERE DisplayName0 IS NOT NULL AND DisplayName0 <> ''
GROUP BY Src, DisplayName0, Publisher0, Version0, ProdID0
'@
$invRows = Invoke-SqlRows -Query $inventorySql
Write-Host ("  {0} distinct name/version rows." -f $invRows.Count)

$inventory = @{}   # normalized full key -> group
foreach ($r in $invRows) {
    $keys = @(Get-NameKey -Name $r.DisplayName0 -Publisher $r.Publisher0)
    if ($keys.Count -eq 0) { continue }
    $k = $keys[0]
    if (-not $inventory.ContainsKey($k)) {
        $inventory[$k] = [pscustomobject]@{ Key = $k; Keys = $keys; Rows = (New-Object System.Collections.Generic.List[object]); Matched = $false }
    }
    $inventory[$k].Rows.Add([pscustomobject]@{
            Src = $r.Src; DisplayName = $r.DisplayName0; Publisher = $r.Publisher0; VersionText = $r.Version0
            Version = (ConvertTo-VersionOrNull $r.Version0); ProdID = $r.ProdID0; Installs = [int]$r.Installs
        })
    foreach ($extra in $keys) { if ($inventory[$k].Keys -notcontains $extra) { $inventory[$k].Keys += $extra } }
}

$nameMap = @{}
if ($NameMapPath) {
    foreach ($m in (Import-Csv -LiteralPath $NameMapPath)) { if ($m.ApplicationName -and $m.InventoryName) { $nameMap[$m.ApplicationName] = $m.InventoryName } }
}

# ---------------------------------------------------------------- 3. compare

function Find-InventoryGroups {
    param($App)
    if ($nameMap.ContainsKey($App.Name)) {
        $pattern = $nameMap[$App.Name]
        $hit = @($inventory.Values | Where-Object { @($_.Rows | Where-Object { $_.DisplayName -like $pattern }).Count -gt 0 })
        return [pscustomobject]@{ Groups = $hit; Method = "NameMap ($pattern)" }
    }
    $codes = @($App.DeploymentTypes | Where-Object { $_.ProductCode } | ForEach-Object { $_.ProductCode.ToLowerInvariant() })
    if ($codes.Count -gt 0) {
        $hit = @($inventory.Values | Where-Object { @($_.Rows | Where-Object { $_.ProdID -and ($codes -contains ([string]$_.ProdID).ToLowerInvariant()) }).Count -gt 0 })
        if ($hit.Count -gt 0) { return [pscustomobject]@{ Groups = $hit; Method = 'MSI product code' } }
    }
    $appKeys = @(Get-NameKey -Name $App.Name -Publisher $App.Manufacturer)
    $hit = @($inventory.Values | Where-Object { $g = $_; @($appKeys | Where-Object { $g.Keys -contains $_ }).Count -gt 0 })
    if ($hit.Count -gt 0) { return [pscustomobject]@{ Groups = $hit; Method = 'Normalized name' } }
    if ($LooseMatch) {
        $hit = @($inventory.Values | Where-Object { $g = $_; @($appKeys | Where-Object { $a = $_; @($g.Keys | Where-Object { $_.StartsWith("$a ") -or $a.StartsWith("$_ ") }).Count -gt 0 }).Count -gt 0 })
        if ($hit.Count -gt 0) { return [pscustomobject]@{ Groups = $hit; Method = 'Loose name (prefix)' } }
    }
    return [pscustomobject]@{ Groups = @(); Method = 'None' }
}

$results = foreach ($app in $deployed) {
    $found = Find-InventoryGroups -App $app
    $rows = @($found.Groups | ForEach-Object { $_.Rows } | ForEach-Object { $_ })
    foreach ($g in $found.Groups) { $g.Matched = $true }
    $versioned = @($rows | Where-Object { $_.Version })
    $lowest = $null; $highest = $null
    if ($versioned.Count -gt 0) {
        $sorted = @($versioned | Sort-Object { $_.Version })
        $lowest = $sorted[0]; $highest = $sorted[-1]
    }
    $below = @(); $atOrAbove = @()
    if ($app.Version) {
        $below = @($versioned | Where-Object { $_.Version -lt $app.Version })
        $atOrAbove = @($versioned | Where-Object { $_.Version -ge $app.Version })
    }
    $belowInstalls = ($below | Measure-Object -Property Installs -Sum).Sum; if (-not $belowInstalls) { $belowInstalls = 0 }
    $currentInstalls = ($atOrAbove | Measure-Object -Property Installs -Sum).Sum; if (-not $currentInstalls) { $currentInstalls = 0 }
    $totalInstalls = ($rows | Measure-Object -Property Installs -Sum).Sum; if (-not $totalInstalls) { $totalInstalls = 0 }

    if ($rows.Count -eq 0) { $status = 'NOT INVENTORIED' }
    elseif (-not $app.Version) { $status = 'UNKNOWN DEPLOYED VERSION' }
    elseif ($belowInstalls -gt 0) { $status = 'UPGRADE NEEDED' }
    else { $status = 'CURRENT' }

    # A collection of the devices that are below the deployed version: exact display names and versions of those rows.
    $queries = @()
    foreach ($src in @('ARP', 'ARP64')) {
        $set = @($below | Where-Object { $_.Src -eq $src })
        if ($set.Count -eq 0) { continue }
        $cls = if ($src -eq 'ARP') { 'SMS_G_System_ADD_REMOVE_PROGRAMS' } else { 'SMS_G_System_ADD_REMOVE_PROGRAMS_64' }
        $names = ($set | ForEach-Object { '"' + (ConvertTo-WqlText $_.DisplayName) + '"' } | Select-Object -Unique) -join ', '
        $vers = ($set | ForEach-Object { '"' + (ConvertTo-WqlText ([string]$_.VersionText)) + '"' } | Select-Object -Unique) -join ', '
        $queries += "select SMS_R_System.ResourceId, SMS_R_System.ResourceType, SMS_R_System.Name, SMS_R_System.SMSUniqueIdentifier, SMS_R_System.ResourceDomainORWorkgroup, SMS_R_System.Client from SMS_R_System inner join $cls on $cls.ResourceId = SMS_R_System.ResourceId where $cls.DisplayName in ($names) and $cls.Version in ($vers)"
    }

    $devices = @()
    if ($IncludeDevices -and $below.Count -gt 0) {
        $devSql = @'
SELECT DISTINCT S.Netbios_Name0 AS Name
FROM (
    SELECT ResourceID, DisplayName0, Version0 FROM v_GS_ADD_REMOVE_PROGRAMS
    UNION ALL
    SELECT ResourceID, DisplayName0, Version0 FROM v_GS_ADD_REMOVE_PROGRAMS_64
) AS A
INNER JOIN v_R_System S ON S.ResourceID = A.ResourceID
WHERE A.DisplayName0 = @n AND A.Version0 = @v
'@
        $seen = New-Object System.Collections.Generic.HashSet[string]
        foreach ($b in ($below | Sort-Object DisplayName, VersionText -Unique)) {
            foreach ($d in (Invoke-SqlRows -Query $devSql -Parameters @{ n = $b.DisplayName; v = [string]$b.VersionText })) { [void]$seen.Add([string]$d.Name) }
        }
        $devices = @($seen | Sort-Object)
    }

    $breakdown = (($rows | Group-Object { "$($_.VersionText)" } | ForEach-Object {
                $n = ($_.Group | Measure-Object -Property Installs -Sum).Sum
                [pscustomobject]@{ V = $_.Name; Ver = (ConvertTo-VersionOrNull $_.Name); N = $n }
            } | Sort-Object { if ($_.Ver) { $_.Ver } else { [version]'0.0.0.0' } } | ForEach-Object { "$($_.V) ($($_.N))" }) -join '; ')

    $primary = @($app.DeploymentTypes)[0]
    [pscustomobject]@{
        Status                 = $status
        Application            = $app.Name
        Manufacturer           = $app.Manufacturer
        DeployedVersion        = $app.VersionText
        DeployedVersionSource  = $app.VersionSource
        LowestInstalledVersion = if ($lowest) { Format-VersionText $lowest.Version $lowest.VersionText } else { '' }
        HighestInstalledVersion = if ($highest) { Format-VersionText $highest.Version $highest.VersionText } else { '' }
        InstallsTotal          = $totalInstalls
        InstallsBelowDeployed  = $belowInstalls
        InstallsAtOrAbove      = $currentInstalls
        InstalledVersions      = $breakdown
        InventoryNames         = (($rows | ForEach-Object { $_.DisplayName } | Select-Object -Unique) -join '; ')
        MatchMethod            = $found.Method
        CI_ID                  = $app.CI_ID
        CI_UniqueID            = $app.CI_UniqueID
        PackageID              = $app.PackageID
        DeploymentTypeCount    = @($app.DeploymentTypes).Count
        Technology             = if ($primary) { $primary.Technology } else { '' }
        InstallCommand         = if ($primary) { $primary.InstallCommand } else { '' }
        UninstallCommand       = if ($primary) { $primary.UninstallCommand } else { '' }
        ContentLocation        = if ($primary) { $primary.ContentLocation } else { '' }
        ExecutionContext       = if ($primary) { $primary.ExecutionContext } else { '' }
        RebootBehavior         = if ($primary) { $primary.RebootBehavior } else { '' }
        MaxRuntimeMins         = if ($primary) { $primary.MaxRuntimeMins } else { '' }
        Detection              = if ($primary) { $primary.Detection } else { '' }
        DeploymentTypes        = @($app.DeploymentTypes)
        ExistingDeployments    = @($app.Deployments)
        CollectionQueries      = $queries
        DevicesBelowDeployed   = $devices
    }
}

# ---------------------------------------------------------------- report

$order = @{ 'UPGRADE NEEDED' = 0; 'UNKNOWN DEPLOYED VERSION' = 1; 'NOT INVENTORIED' = 2; 'CURRENT' = 3 }
$results = @($results | Sort-Object { $order[$_.Status] }, Application)

foreach ($r in $results) {
    $color = switch ($r.Status) { 'UPGRADE NEEDED' { 'Yellow' } 'CURRENT' { 'Green' } default { 'Gray' } }
    Write-Host ''
    Write-Host ("== {0}  [{1}]" -f $r.Application, $r.Status) -ForegroundColor $color
    Write-Host ("   Publisher         : {0}" -f $r.Manufacturer)
    Write-Host ("   Deployed version  : {0}   (source: {1})" -f $(if ($r.DeployedVersion) { $r.DeployedVersion } else { '-' }), $r.DeployedVersionSource)
    Write-Host ("   Lowest installed  : {0}   Highest: {1}" -f $(if ($r.LowestInstalledVersion) { $r.LowestInstalledVersion } else { '-' }), $(if ($r.HighestInstalledVersion) { $r.HighestInstalledVersion } else { '-' }))
    Write-Host ("   Installs          : {0} total, {1} below deployed version, {2} at or above" -f $r.InstallsTotal, $r.InstallsBelowDeployed, $r.InstallsAtOrAbove)
    if ($r.InstalledVersions) { Write-Host ("   Installed versions: {0}" -f $r.InstalledVersions) }
    Write-Host ("   Inventory match  : {0}  ({1})" -f $r.MatchMethod, $(if ($r.InventoryNames) { $r.InventoryNames } else { 'no inventoried application' }))
    Write-Host ("   Application       : CI_ID {0}   {1}   PackageID {2}" -f $r.CI_ID, $r.CI_UniqueID, $(if ($r.PackageID) { $r.PackageID } else { '-' }))
    foreach ($dt in $r.DeploymentTypes) {
        Write-Host ("   Deployment type   : {0}  [{1}]  context {2}  reboot {3}  max {4} min" -f $dt.Name, $dt.Technology, $(if ($dt.ExecutionContext) { $dt.ExecutionContext } else { '-' }), $(if ($dt.RebootBehavior) { $dt.RebootBehavior } else { '-' }), $(if ($dt.MaxRuntimeMins) { $dt.MaxRuntimeMins } else { '-' }))
        Write-Host ("       Install       : {0}" -f $dt.InstallCommand)
        Write-Host ("       Uninstall     : {0}" -f $dt.UninstallCommand)
        Write-Host ("       Content       : {0}" -f $dt.ContentLocation)
        Write-Host ("       Detection     : {0}" -f $dt.Detection)
    }
    if ($r.ExistingDeployments.Count -eq 0) { Write-Host '   Existing deploys  : none found in the summary' }
    foreach ($d in $r.ExistingDeployments) {
        Write-Host ("   Existing deploy   : {0} {1} -> {2} ({3}); targeted {4}, success {5}, errors {6}" -f $d.Intent, $d.Action, $d.Collection, $d.CollectionID, $d.Targeted, $d.Success, $d.Errors)
    }
    foreach ($q in $r.CollectionQueries) { Write-Host ("   Collection query  : {0}" -f $q) }
    if ($r.DevicesBelowDeployed.Count -gt 0) {
        Write-Host ("   Devices below     : {0}" -f ($r.DevicesBelowDeployed -join ', '))
    }
}

$unmatched = @($inventory.Values | Where-Object { -not $_.Matched })
Write-Host ''
Write-Host '---------------------------------------------------------------' -ForegroundColor Cyan
Write-Host ("Deployed applications: {0}   Upgrade needed: {1}   Current: {2}   Not inventoried: {3}   Unknown deployed version: {4}" -f `
    $results.Count, @($results | Where-Object Status -eq 'UPGRADE NEEDED').Count, @($results | Where-Object Status -eq 'CURRENT').Count, `
    @($results | Where-Object Status -eq 'NOT INVENTORIED').Count, @($results | Where-Object Status -eq 'UNKNOWN DEPLOYED VERSION').Count)
Write-Host ("Inventoried applications that no deployed application matched: {0}" -f $unmatched.Count)
Write-Host 'Counts are installs, not devices. Check each match and each detection method in the console before you deploy.'

if ($OutputPath) {
    if (-not (Test-Path -LiteralPath $OutputPath)) { New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $base = Join-Path $OutputPath "AppDeploymentVersionReport-$SiteCode-$stamp"
    $flat = $results | Select-Object Status, Application, Manufacturer, DeployedVersion, DeployedVersionSource, LowestInstalledVersion,
    HighestInstalledVersion, InstallsTotal, InstallsBelowDeployed, InstallsAtOrAbove, InstalledVersions, InventoryNames, MatchMethod,
    CI_ID, CI_UniqueID, PackageID, DeploymentTypeCount, Technology, InstallCommand, UninstallCommand, ContentLocation, ExecutionContext,
    RebootBehavior, MaxRuntimeMins, Detection,
    @{ n = 'ExistingDeployments'; e = { ($_.ExistingDeployments | ForEach-Object { "$($_.Intent) $($_.Action) -> $($_.Collection)" }) -join '; ' } },
    @{ n = 'CollectionQueries'; e = { $_.CollectionQueries -join ' | ' } },
    @{ n = 'DevicesBelowDeployed'; e = { $_.DevicesBelowDeployed -join ';' } }
    $flat | Export-Csv -LiteralPath "$base.csv" -NoTypeInformation -Encoding UTF8
    $results | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath "$base.json" -Encoding UTF8
    Write-Host "Wrote $base.csv and $base.json" -ForegroundColor Green
    if ($IncludeUnmatched) {
        $unmatched | ForEach-Object { foreach ($row in $_.Rows) { [pscustomobject]@{ DisplayName = $row.DisplayName; Publisher = $row.Publisher; Version = $row.VersionText; ProductCode = $row.ProdID; Installs = $row.Installs } } } |
            Export-Csv -LiteralPath "$base-unmatched.csv" -NoTypeInformation -Encoding UTF8
        Write-Host "Wrote $base-unmatched.csv" -ForegroundColor Green
    }
}
elseif ($IncludeUnmatched) { Write-Warning '-IncludeUnmatched writes a file and needs -OutputPath.' }

if ($PassThru) { $results }
