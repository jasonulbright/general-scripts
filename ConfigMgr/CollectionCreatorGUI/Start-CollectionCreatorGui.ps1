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
param()

Set-StrictMode -Version Latest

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
INNER JOIN v_GS_COMPUTER_SYSTEM cs
ON cs.ResourceID = sw.ResourceID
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
INNER JOIN v_GS_COMPUTER_SYSTEM cs
ON cs.ResourceID = sw.ResourceID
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
        [Parameter(Mandatory)][string]$NameFilter
    )

    $connString = "Server=$SqlServer;Database=$DatabaseName;Integrated Security=True;TrustServerCertificate=True;"
    $rows = New-Object 'System.Collections.Generic.List[object]'
    $includeVersion = $true
    $conn = [System.Data.SqlClient.SqlConnection]::new($connString)
    try {
        $conn.Open()
        $reader = $null
        try {
            $cmd = $conn.CreateCommand()
            $cmd.CommandText = Get-DiscoverySql -IncludeProductVersion
            $param = $cmd.Parameters.Add('@NameFilter', [System.Data.SqlDbType]::NVarChar, 256)
            $param.Value = $NameFilter
            $reader = $cmd.ExecuteReader()
        }
        catch {
            $includeVersion = $false
            if ($null -ne $reader) { $reader.Close() }
            $cmd = $conn.CreateCommand()
            $cmd.CommandText = Get-DiscoverySql
            $param = $cmd.Parameters.Add('@NameFilter', [System.Data.SqlDbType]::NVarChar, 256)
            $param.Value = $NameFilter
            $reader = $cmd.ExecuteReader()
        }
        try {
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
            }
        }
        finally {
            $reader.Close()
        }
    }
    finally {
        $conn.Dispose()
    }
    return $rows.ToArray()
}

function Import-CmModule {
    if (Get-Module -Name ConfigurationManager) { return }
    if (-not $env:SMS_ADMIN_UI_PATH) {
        throw 'SMS_ADMIN_UI_PATH is not set. Run from a system with the ConfigMgr console installed.'
    }
    $psd1Path = (Split-Path $env:SMS_ADMIN_UI_PATH -Parent).TrimEnd('\') + '\ConfigurationManager.psd1'
    Import-Module $psd1Path -ErrorAction Stop
}

function Connect-CmDrive {
    param(
        [Parameter(Mandatory)][string]$SiteCode,
        [Parameter(Mandatory)][string]$Provider
    )
    Import-CmModule
    if (-not (Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction SilentlyContinue)) {
        New-PSDrive -Name $SiteCode -PSProvider CMSite -Root $Provider -Scope Global -ErrorAction Stop | Out-Null
    }
    Set-Location -Path "$($SiteCode):\" -ErrorAction Stop
}

function Get-CmCollectionNames {
    param([ValidateSet('Device', 'Any')][string]$Kind = 'Device')
    if ($Kind -eq 'Device') {
        return @(Get-CMDeviceCollection -ErrorAction Stop | ForEach-Object { [string]$_.Name } | Sort-Object -Unique)
    }
    return @(Get-CMCollection -ErrorAction Stop | ForEach-Object { [string]$_.Name } | Sort-Object -Unique)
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
    $CollectionFolderPath = ConvertTo-DeviceCollectionFolderPath -Path $CollectionFolderPath
    $folderRoot = "$($SiteCode):\$CollectionFolderPath"
    if ([string]::IsNullOrWhiteSpace($CollectionFolderPath)) { return "$($SiteCode):\" }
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
                $log.Add(('Skipped {0}: {1}' -f $plan.Name, $plan.Problem))
                continue
            }
            $exists = Test-CmCollectionExists -Name $plan.Name
            $plan.Exists = $exists
            if ($exists) {
                $plan.Status = 'Already exists'
                $log.Add(('Already exists, skipped: {0}' -f $plan.Name))
                continue
            }
            if ($DryRun) {
                $plan.Status = 'Dry run'
                $log.Add(('Dry run, would create: {0}' -f $plan.Name))
                continue
            }
            $col = New-CMDeviceCollection -Name $plan.Name -LimitingCollectionName $LimitingCollectionName -RefreshType Periodic -RefreshSchedule $schedule -Comment ('Created by Collection creator for {0}' -f $plan.Name) -ErrorAction Stop
            Add-CMDeviceCollectionQueryMembershipRule -CollectionName $plan.Name -RuleName $plan.Name -QueryExpression $plan.Wql -ErrorAction Stop
            if ($CollectionFolderPath -and (Test-Path -Path $folderRoot)) {
                Move-CMObject -FolderPath $folderRoot -InputObject $col -ErrorAction Stop | Out-Null
            }
            $plan.Status = 'Created'
            $log.Add(('Created: {0}' -f $plan.Name))
        }
        catch {
            $plan.Status = 'Failed'
            $log.Add(('Failed {0}: {1}' -f $plan.Name, $_.Exception.Message))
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
                $log.Add(('Skipped {0}: {1}' -f $plan.Name, $plan.Problem))
                continue
            }
            if (-not (Test-CmCollectionExists -Name $plan.Name)) {
                $plan.Status = 'Missing'
                $log.Add(('No existing collection to refresh: {0}' -f $plan.Name))
                continue
            }
            $plan.Exists = $true
            if ($DryRun) {
                $plan.Status = 'Dry run'
                $log.Add(('Dry run, would refresh the query rule: {0}' -f $plan.Name))
                continue
            }
            $rules = @(Get-CMDeviceCollectionQueryMembershipRule -CollectionName $plan.Name -ErrorAction Stop | Where-Object { $null -ne $_ })
            foreach ($rule in $rules) {
                Remove-CMDeviceCollectionQueryMembershipRule -CollectionName $plan.Name -RuleName ([string]$rule.RuleName) -Force -ErrorAction Stop
            }
            Add-CMDeviceCollectionQueryMembershipRule -CollectionName $plan.Name -RuleName $plan.Name -QueryExpression $plan.Wql -ErrorAction Stop
            $plan.Status = 'Rule refreshed'
            $log.Add(('Refreshed query rule: {0}' -f $plan.Name))
        }
        catch {
            $plan.Status = 'Failed'
            $log.Add(('Failed to refresh {0}: {1}' -f $plan.Name, $_.Exception.Message))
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
        return ('Dry run, would deploy {0} as Required install to {1}, deadline {2}' -f $ApplicationName, $CollectionName, $Deadline)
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

function Get-DiscoveredProvider {
    param(
        [AllowEmptyString()][string]$ProviderMachineName,
        [AllowEmptyString()][string]$SqlServer
    )
    if (-not [string]::IsNullOrWhiteSpace($ProviderMachineName)) { return $ProviderMachineName.Trim() }
    foreach ($name in @('APP_PACKAGER_CM_PROVIDER', 'SUITE_CM_PROVIDER')) {
        $value = [Environment]::GetEnvironmentVariable($name)
        if (-not [string]::IsNullOrWhiteSpace($value)) { return $value.Trim() }
    }
    $drives = @(Get-CmSiteDrives)
    if ($drives.Count -eq 1 -and -not [string]::IsNullOrWhiteSpace([string]$drives[0].Root)) {
        return ([string]$drives[0].Root).TrimEnd('\')
    }
    if (-not [string]::IsNullOrWhiteSpace($SqlServer)) { return $SqlServer.Trim() }
    return $env:COMPUTERNAME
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
        try {
            $locations = @(Get-CimInstance -ComputerName $ProviderMachineName -Namespace 'root\sms' -ClassName 'SMS_ProviderLocation' -ErrorAction Stop)
            $local = @($locations | Where-Object { $_.ProviderForLocalSite -eq $true })
            if ($local.Count -eq 0) { $local = $locations }
            $codes = @($local | ForEach-Object { [string]$_.SiteCode } | Where-Object { $_ -match '^[A-Za-z0-9]{3}$' } | Select-Object -Unique)
            if ($codes.Count -ge 1) { return $codes[0].ToUpperInvariant() }
        }
        catch {
            Write-Verbose ("Site code lookup on {0} failed: {1}" -f $ProviderMachineName, $_.Exception.Message)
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
            Write-Verbose ("Get-CMSiteRole did not return the SQL Server: {0}" -f $_.Exception.Message)
        }
        finally {
            Set-Location -LiteralPath $previous.Path -ErrorAction SilentlyContinue
        }
    }

    if (($needSql -or $needDatabase) -and -not [string]::IsNullOrWhiteSpace($ProviderMachineName) -and -not [string]::IsNullOrWhiteSpace($SiteCode)) {
        try {
            $definitions = @(Get-CimInstance -ComputerName $ProviderMachineName -Namespace ('root\sms\site_' + $SiteCode) -ClassName 'SMS_SCI_SiteDefinition' -ErrorAction Stop)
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
            Write-Verbose ("Site definition lookup failed: {0}" -f $_.Exception.Message)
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

if ($MyInvocation.InvocationName -eq '.') { return }

if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    $exe = (Get-Process -Id $PID).Path
    Start-Process -FilePath $exe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', ('"{0}"' -f $PSCommandPath))
    return
}

Add-Type -AssemblyName 'PresentationFramework', 'PresentationCore', 'WindowsBase', 'System.Xaml'

$xamlPath = $PSScriptRoot.TrimEnd('\') + '\CollectionCreatorWindow.xaml'
[xml]$xmlWindow = Get-Content -LiteralPath $xamlPath -Raw
$reader = New-Object -TypeName 'System.Xml.XmlNodeReader' -ArgumentList @($xmlWindow)
$window = [System.Windows.Markup.XamlReader]::Load($reader)

$ui = @{}
foreach ($name in @(
        'BarProgress', 'TxtStatus', 'TxtSiteCode', 'TxtSqlServer', 'TxtDatabase', 'TxtProvider', 'TxtDiscoverFilter', 'BtnDiscover',
        'RbAllVersions', 'RbPerVersion', 'CmbComparison', 'CmbLimiting', 'TxtFolder', 'TxtRefreshDays', 'ChkDryRun',
        'BtnPreview', 'BtnCreate', 'BtnRefreshRules', 'BtnExport', 'TxtAppPattern', 'TxtDeadlineTime', 'DpDeadline', 'BtnDeploy',
        'BtnSelectAll', 'BtnSelectNone', 'TxtNameFilter', 'TxtVersionFilter', 'GridApps', 'GridPreview', 'TxtWqlPreview', 'TxtLog'
    )) {
    $ui[$name] = $window.FindName($name)
}

$script:discovered = @()
$script:plans = @()
$script:view = $null
$script:work = $null
$script:logPath = $env:TEMP.TrimEnd('\') + '\CollectionCreatorGui.log'

function Write-UiLog {
    param([string]$Message)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    $ui.TxtLog.AppendText($line + [Environment]::NewLine)
    $ui.TxtLog.ScrollToEnd()
    try { Add-Content -LiteralPath $script:logPath -Value $line -Encoding UTF8 } catch { Write-Verbose $_.Exception.Message }
}

function Set-UiStatus {
    param([string]$Text)
    $ui.TxtStatus.Text = $Text
}

function Get-ProviderName {
    return (Get-DiscoveredProvider -ProviderMachineName $ui.TxtProvider.Text.Trim() -SqlServer $ui.TxtSqlServer.Text.Trim())
}

function Get-SelectedRows {
    return @($script:discovered | Where-Object { $_.Selected })
}

function Update-GridFilter {
    if ($null -eq $script:view) { return }
    $nameFilter = $ui.TxtNameFilter.Text
    $versionFilter = $ui.TxtVersionFilter.Text
    $script:view.Filter = {
        param($item)
        if ($null -eq $item) { return $false }
        $nameOk = [string]::IsNullOrWhiteSpace($nameFilter) -or ([string]$item.ArpDisplayName).IndexOf($nameFilter, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or ([string]$item.AppName).IndexOf($nameFilter, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        $versionOk = [string]::IsNullOrWhiteSpace($versionFilter) -or ([string]$item.Version).IndexOf($versionFilter, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        return ($nameOk -and $versionOk)
    }
    $script:view.Refresh()
}

function Get-FilteredRows {
    if ($null -eq $script:view) { return @() }
    return @($script:view)
}

function Show-Plans {
    param($Plans)
    $script:plans = @($Plans)
    $ui.GridPreview.ItemsSource = $null
    $ui.GridPreview.ItemsSource = $script:plans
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
        $State.Step = [string]$Job.Kind
        try { Import-CmModule } catch { $State.Log.Add(('Configuration Manager module was not loaded: {0}' -f $_.Exception.Message)) }
        $provider = Get-DiscoveredProvider -ProviderMachineName ([string]$Job.Provider) -SqlServer ([string]$Job.SqlServer)
        $Job.SiteCode = Get-DiscoveredSiteCode -SiteCode ([string]$Job.SiteCode) -ProviderMachineName $provider
        $Job.Provider = $provider
        if ([string]$Job.Kind -eq 'Discover') {
            $databaseSpecified = -not [string]::IsNullOrWhiteSpace([string]$Job.DatabaseName)
            $sqlSettings = Get-DiscoveredSqlSettings -SqlServer ([string]$Job.SqlServer) -DatabaseName ([string]$Job.DatabaseName) -DatabaseSpecified $databaseSpecified -SiteCode ([string]$Job.SiteCode) -ProviderMachineName $provider
            $Job.SqlServer = $sqlSettings.SqlServer
            $Job.DatabaseName = $sqlSettings.DatabaseName
        }
        switch ([string]$Job.Kind) {
            'Discover' {
                $rows = @(Read-DiscoveredSoftware -SqlServer $Job.SqlServer -DatabaseName $Job.DatabaseName -NameFilter $Job.NameFilter)
                $collections = @()
                try {
                    Connect-CmDrive -SiteCode $Job.SiteCode -Provider $Job.Provider
                    $collections = @(Get-CmCollectionNames -Kind Device)
                }
                catch {
                    $State.Log.Add(('Collections were not listed: {0}' -f $_.Exception.Message))
                }
                $State.Result = [pscustomobject]@{ Rows = $rows; Collections = $collections }
            }
            'Preview' {
                $plans = @(New-CollectionPlan -Discovered $Job.Discovered -Selected $Job.Selected -Mode $Job.Mode -Comparison $Job.Comparison)
                try {
                    Connect-CmDrive -SiteCode $Job.SiteCode -Provider $Job.Provider
                    foreach ($plan in $plans) {
                        if ($plan.Problem) { continue }
                        $plan.Exists = Test-CmCollectionExists -Name $plan.Name
                        if ($plan.Exists) { $plan.Status = 'Already exists' }
                        if ($plan.Comparison -eq 'LT') {
                            $appName = Get-DeploymentApplicationName -AppName $plan.AppName -Version $plan.Version -Bitness $plan.Bitness -Pattern $Job.Pattern
                            $apps = @(Find-CmApplicationByName -Name $appName)
                            $plan | Add-Member -NotePropertyName MatchingApp -NotePropertyValue ($apps.Count -eq 1) -Force
                            $plan | Add-Member -NotePropertyName ApplicationName -NotePropertyValue $appName -Force
                            if ($apps.Count -eq 1) { $State.Log.Add(('Matching application: {0}' -f $appName)) }
                            else { $State.Log.Add(('No single application named {0}' -f $appName)) }
                        }
                    }
                }
                catch {
                    $State.Log.Add(('Existing collections were not checked: {0}' -f $_.Exception.Message))
                }
                $State.Result = $plans
            }
            'Create' {
                Connect-CmDrive -SiteCode $Job.SiteCode -Provider $Job.Provider
                $State.Result = New-PlannedCollections -Plans $Job.Plans -SiteCode $Job.SiteCode -LimitingCollectionName $Job.LimitingCollectionName -CollectionFolderPath $Job.CollectionFolderPath -RefreshDays $Job.RefreshDays -DryRun:$Job.DryRun
            }
            'Refresh' {
                Connect-CmDrive -SiteCode $Job.SiteCode -Provider $Job.Provider
                $State.Result = Update-PlannedCollectionRules -Plans $Job.Plans -DryRun:$Job.DryRun
            }
            'Deploy' {
                Connect-CmDrive -SiteCode $Job.SiteCode -Provider $Job.Provider
                $State.Result = New-RequiredInstallDeployment -ApplicationName $Job.ApplicationName -CollectionName $Job.CollectionName -Deadline $Job.Deadline -DryRun:$Job.DryRun
            }
        }
    }
    catch {
        $State.ErrorMsg = $_.Exception.Message
    }
    finally {
        $State.Done = $true
    }
}

function Start-UiWork {
    param([hashtable]$Job)
    if ($null -ne $script:work) {
        Write-UiLog 'A run is already in progress.'
        return
    }
    $state = [hashtable]::Synchronized(@{
            Step = 'Starting.'
            Log = [System.Collections.ArrayList]::Synchronized((New-Object -TypeName 'System.Collections.ArrayList'))
            Done = $false
            Result = $null
            ErrorMsg = $null
        })
    $runspace = [runspacefactory]::CreateRunspace()
    $runspace.ApartmentState = 'STA'
    $runspace.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $runspace
    [void]$ps.AddScript($script:worker.ToString()).AddArgument($state).AddArgument($PSCommandPath).AddArgument($Job)
    $handle = $ps.BeginInvoke()
    $script:work = @{
        State = $state
        PowerShell = $ps
        Runspace = $runspace
        Handle = $handle
        Job = $Job
    }
    $ui.BarProgress.Visibility = 'Visible'
    Set-UiStatus -Text ([string]$Job.Kind)
    $script:timer.Start()
}

function Complete-UiWork {
    $script:timer.Stop()
    $work = $script:work
    $script:work = $null
    try { [void]$work.PowerShell.EndInvoke($work.Handle) } catch { Write-Verbose $_.Exception.Message }
    $work.PowerShell.Dispose()
    $work.Runspace.Dispose()
    $ui.BarProgress.Visibility = 'Hidden'

    $state = $work.State
    foreach ($line in @($state.Log)) { Write-UiLog ([string]$line) }
    if ($state.ErrorMsg) {
        Write-UiLog ('Stopped: {0}' -f $state.ErrorMsg)
        Set-UiStatus -Text ('Stopped: {0}' -f $state.ErrorMsg)
        return
    }

    switch ([string]$work.Job.Kind) {
        'Discover' {
            $script:discovered = @($state.Result.Rows)
            $script:view = [System.Windows.Data.CollectionViewSource]::GetDefaultView($script:discovered)
            $ui.GridApps.ItemsSource = $script:view
            Update-GridFilter
            $names = @($state.Result.Collections)
            if ($names.Count -gt 0) {
                $current = $ui.CmbLimiting.Text
                $ui.CmbLimiting.ItemsSource = $names
                $ui.CmbLimiting.Text = $current
            }
            Set-UiStatus -Text ('Discovered {0} installed software names.' -f $script:discovered.Count)
            Write-UiLog ('Discovered {0} rows.' -f $script:discovered.Count)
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

$script:timer = New-Object -TypeName 'System.Windows.Threading.DispatcherTimer'
$script:timer.Interval = [TimeSpan]::FromMilliseconds(200)
$script:timer.Add_Tick({
        if ($null -eq $script:work) { $script:timer.Stop(); return }
        Set-UiStatus -Text ([string]$script:work.State.Step)
        if ([bool]$script:work.State.Done) { Complete-UiWork }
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
        Start-UiWork -Job @{
            Kind = 'Discover'
            SiteCode = $ui.TxtSiteCode.Text.Trim()
            SqlServer = $ui.TxtSqlServer.Text.Trim()
            DatabaseName = $ui.TxtDatabase.Text.Trim()
            Provider = Get-ProviderName
            NameFilter = $filter
        }
    })

$ui.TxtNameFilter.Add_TextChanged({ Update-GridFilter })
$ui.TxtVersionFilter.Add_TextChanged({ Update-GridFilter })

$ui.BtnSelectAll.Add_Click({
        foreach ($row in @(Get-FilteredRows)) { $row.Selected = $true }
        $ui.GridApps.Items.Refresh()
    })
$ui.BtnSelectNone.Add_Click({
        foreach ($row in @(Get-FilteredRows)) { $row.Selected = $false }
        $ui.GridApps.Items.Refresh()
    })

$ui.BtnPreview.Add_Click({
        $plans = New-CurrentPlans
        if ($null -eq $plans) { return }
        if (-not (Assert-ConnectionFields)) { return }
        Start-UiWork -Job @{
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
        Start-UiWork -Job @{
            Kind = 'Create'
            SiteCode = $ui.TxtSiteCode.Text.Trim()
            Provider = Get-ProviderName
            Plans = $script:plans
            LimitingCollectionName = $ui.CmbLimiting.Text.Trim()
            CollectionFolderPath = $ui.TxtFolder.Text.Trim()
            RefreshDays = $days
            DryRun = [bool]$ui.ChkDryRun.IsChecked
        }
    })

$ui.BtnRefreshRules.Add_Click({
        if ($script:plans.Count -eq 0) {
            [System.Windows.MessageBox]::Show('Preview the collections first.', 'Collection creator') | Out-Null
            return
        }
        Start-UiWork -Job @{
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
        Start-UiWork -Job @{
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
try {
    try { Import-CmModule } catch { Write-Verbose $_.Exception.Message }
    $prefillProvider = Get-DiscoveredProvider -ProviderMachineName $ui.TxtProvider.Text.Trim() -SqlServer ''
    if ([string]::IsNullOrWhiteSpace($ui.TxtProvider.Text)) { $ui.TxtProvider.Text = $prefillProvider }
    if ([string]::IsNullOrWhiteSpace($ui.TxtSiteCode.Text)) {
        $ui.TxtSiteCode.Text = Get-DiscoveredSiteCode -SiteCode '' -ProviderMachineName $prefillProvider
    }
    if (-not [string]::IsNullOrWhiteSpace($ui.TxtSiteCode.Text) -and ([string]::IsNullOrWhiteSpace($ui.TxtSqlServer.Text) -or [string]::IsNullOrWhiteSpace($ui.TxtDatabase.Text))) {
        $sqlSettings = Get-DiscoveredSqlSettings -SqlServer $ui.TxtSqlServer.Text.Trim() -DatabaseName $ui.TxtDatabase.Text.Trim() -DatabaseSpecified (-not [string]::IsNullOrWhiteSpace($ui.TxtDatabase.Text)) -SiteCode $ui.TxtSiteCode.Text.Trim() -ProviderMachineName $prefillProvider
        if ([string]::IsNullOrWhiteSpace($ui.TxtSqlServer.Text)) { $ui.TxtSqlServer.Text = $sqlSettings.SqlServer }
        if ([string]::IsNullOrWhiteSpace($ui.TxtDatabase.Text)) { $ui.TxtDatabase.Text = $sqlSettings.DatabaseName }
    }
}
catch {
    Write-UiLog ('Connection fields were not prefilled: {0}' -f $_.Exception.Message)
}
[void]$window.ShowDialog()
