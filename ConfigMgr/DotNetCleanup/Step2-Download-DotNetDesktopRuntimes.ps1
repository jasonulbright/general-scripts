#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
[Parameter(Mandatory)]
[string]$SqlServer,

[string]$DatabaseName = 'CM_DB',

[string]$NameFilter = 'Microsoft Windows Desktop Runtime - %',

[int[]]$MajorVersions = @(5, 6, 7, 8, 9, 10),

[string]$DestinationRoot = 'C:\temp\dotnet',

[string]$TargetsJsonPath,

[switch]$SkipDownload,

[switch]$Overwrite
)

Set-StrictMode -Version Latest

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

$connString = "Server=$SqlServer;Database=$DatabaseName;Integrated Security=True;TrustServerCertificate=True;"
$rawNames = [System.Collections.Generic.List[string]]::new()

$conn = [System.Data.SqlClient.SqlConnection]::new($connString)
try {
$cmd = $conn.CreateCommand()
$cmd.CommandText = $sql
$param = $cmd.Parameters.Add('@NameFilter',
[System.Data.SqlDbType]::NVarChar, 256)
$param.Value = $NameFilter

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
$TargetsJsonPath = Join-Path -Path $DestinationRoot -ChildPath 'cm-dotnet-targets.json'
}

if ($PSCmdlet.ShouldProcess($DestinationRoot, 'Create destination folder')) {
New-Item -Path $DestinationRoot -ItemType Directory -Force | Out-Null
}
$targetsDir = Split-Path -Path $TargetsJsonPath -Parent
if ($targetsDir -and -not (Test-Path -LiteralPath $targetsDir)) {
if ($PSCmdlet.ShouldProcess($targetsDir, 'Create folder for targets JSON')) {
New-Item -Path $targetsDir -ItemType Directory -Force | Out-Null
}
}
if ($PSCmdlet.ShouldProcess($TargetsJsonPath, 'Write targets JSON')) {
ConvertTo-JsonArray -Items $uniqueTargets | Set-Content -LiteralPath $TargetsJsonPath -Encoding UTF8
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
$targetDir = Join-Path -Path $DestinationRoot -ChildPath "$($target.Version)-$($target.Bitness)"
$targetFile = Join-Path -Path $targetDir -ChildPath $fileName

$downloaded = $false
if (-not (Test-Path -LiteralPath $targetFile) -or $Overwrite) {
if ($PSCmdlet.ShouldProcess($targetFile, "Download .NET $($target.Version) ($($target.Bitness))")) {
New-Item -Path $targetDir -ItemType Directory -Force | Out-Null
Invoke-WebRequest -Uri $url -OutFile $targetFile -UseBasicParsing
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

$manifestPath = Join-Path -Path $DestinationRoot -ChildPath 'catalog.json'
if ($PSCmdlet.ShouldProcess($manifestPath, 'Write catalog.json')) {
ConvertTo-JsonArray -Items $manifest.ToArray() | Set-Content -LiteralPath $manifestPath -Encoding UTF8
Write-Verbose "Wrote manifest ($($manifest.Count) entries) to $manifestPath"
}

$manifest
