#Requires -Version 5.1

[CmdletBinding(SupportsShouldProcess)]
param(
[Parameter(Mandatory)]
[string]$SiteCode,

[Parameter(Mandatory)]
[string]$SqlServer,

[string]$DatabaseName = 'CM_DB',

[string]$LimitingCollectionName = 'All Systems',

[string]$CollectionFolderPath = 'Device Collections\Inventory\.NET Runtimes',

[int]$RefreshDays = 7,

[string]$NameFilter = 'Microsoft Windows Desktop Runtime - %'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$created = 0
$skipped = 0
$declined = 0
$failed = 0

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

$connString = "Server=$SqlServer;Database=$DatabaseName;Integrated Security=True;TrustServerCertificate=True;"
$runtimes = [System.Collections.Generic.List[string]]::new()

$conn = [System.Data.SqlClient.SqlConnection]::new($connString)
try {
$cmd = $conn.CreateCommand()
$cmd.CommandText = $sqlQuery
$param = $cmd.Parameters.Add('@NameFilter',
[System.Data.SqlDbType]::NVarChar, 256)
$param.Value = $NameFilter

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

if ($runtimes.Count -eq 0) {
Write-Warning "No matching .NET runtime ARPDisplayName rows returned for filter '$NameFilter'."
return
}

# 2. Load ConfigurationManager module and switch to CMSite drive
if (-not (Get-Module -Name ConfigurationManager)) {
if (-not $env:SMS_ADMIN_UI_PATH) {
throw "SMS_ADMIN_UI_PATH is not set. Run from a system with the ConfigMgr console installed."
}
$psd1Path = Join-Path (Split-Path $env:SMS_ADMIN_UI_PATH -Parent) 'ConfigurationManager.psd1'
Import-Module $psd1Path
}

$originalLocation = Get-Location
$siteDrive = "${SiteCode}:"
if (-not (Get-PSDrive -Name $SiteCode -ErrorAction SilentlyContinue)) {
New-PSDrive -Name $SiteCode -PSProvider CMSite -Root $SqlServer | Out-Null
}

try {
Set-Location $siteDrive

# Ensure target console folder exists (System Center Dudes folder pattern)
$folderRoot = "$siteDrive\$CollectionFolderPath"
if (-not (Test-Path -Path $folderRoot)) {
$parts = $CollectionFolderPath -split '\\'
$current = $siteDrive
for ($i = 0; $i -lt $parts.Count; $i++) {
$parent = $current
$current = "$current\$($parts[$i])"
if (-not (Test-Path -Path $current)) {
if ($PSCmdlet.ShouldProcess($current, 'Create console folder')) {
New-Item -Path $parent -Name $parts[$i] | Out-Null
}
}

}
}

$schedule = New-CMSchedule -RecurInterval Days -RecurCount $RefreshDays

foreach ($arpName in $runtimes) {
$collectionName = "SW - $arpName"
$escapedArpName = $arpName.Replace('"', '\"')

$wqlQuery = @"
select
SMS_R_SYSTEM.ResourceID,SMS_R_SYSTEM.ResourceType,SMS_R_SYSTEM.Name,SMS_R_SYSTEM.SMSUniqueIdentifier,SMS_R_SYSTEM.ResourceDomainORWorkgroup,SMS_R_SYSTEM.Client
from SMS_R_System inner join SMS_G_System_INSTALLED_SOFTWARE on
SMS_G_System_INSTALLED_SOFTWARE.ResourceID = SMS_R_System.ResourceId where
SMS_G_System_INSTALLED_SOFTWARE.ARPDisplayName = "$escapedArpName"
"@

$existing = @(Get-CMDeviceCollection -Name $collectionName -ErrorAction SilentlyContinue | Where-Object { $null -ne $_ })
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
