<#
.SYNOPSIS
    Example B: compliance reports over a device inventory and a software inventory.

.DESCRIPTION
    Creates synthetic inventory objects with the columns that a ConfigMgr export has, and runs four reports on them.
    It does not connect to a site or to a device.

.PARAMETER DeviceCount
    The number of devices. Each device has five software rows.

.PARAMETER Step
    The number of one pipeline of the example. Zero runs all pipelines on the same data in one process.

.PARAMETER ResultPath
    The folder for examples.csv. Without it the script only prints the result.

.EXAMPLE
    .\examples\Get-InventoryReport.ps1 -DeviceCount 20000

.NOTES
    Version: 1.0.20261226.0
#>
#Requires -Version 7.0
[CmdletBinding()]
[OutputType([void])]
param (
    [ValidateRange(10, 1000000)]
    [int]$DeviceCount = 60000,

    [ValidateRange(0, 10)]
    [int]$Step = 0,

    [string]$ResultPath = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path -Path $PSScriptRoot -ChildPath 'FuseExample.Common.ps1')

$arrBuilds = @(19045, 22621, 22631, 26100, 26100, 26200)
$arrProducts = @('Browser', 'Reader', 'Archive Tool', 'Runtime', 'VPN Client')
$objWatch = [System.Diagnostics.Stopwatch]::StartNew()
$scriptblockDevices = {
    for ($intDevice = 1; $intDevice -le $DeviceCount; $intDevice++) {
        [pscustomobject]@{
            Name = 'PC{0:D6}' -f $intDevice
            Site = "Site-$($intDevice % 40)"
            Build = $arrBuilds[$intDevice % 6]
            FreeGB = ($intDevice * 13) % 400
            DaysSinceContact = ($intDevice * 7) % 90
            Encrypted = ($intDevice % 11) -ne 0
        }
    }
}
$arrDevices = @(& $scriptblockDevices)
$arrSoftware = @(for ($intRow = 1; $intRow -le $DeviceCount * 5; $intRow++) {
        [pscustomobject]@{
            Device = 'PC{0:D6}' -f (1 + $intRow % $DeviceCount)
            Site = "Site-$($intRow % 40)"
            Product = $arrProducts[$intRow % 5]
            Major = 100 + ($intRow * 17) % 45
        }
    })
$dblLoad = $objWatch.Elapsed.TotalMilliseconds
$arrDevicesFused = @(& $scriptblockDevices)
$arrDevicesStock = @(& $scriptblockDevices)

$arrRows = @(
    if ($Step -in 0, 1) {
        Measure-FuseExample -Example 'B Inventory' -Step 'old builds by site' -InputObject $arrDevices -LoadMs $dblLoad -Variables @{ minimumBuild = 22631 } -Pipeline @'
Where-Object { $_.Build -lt $minimumBuild } | Group-Object -Property Site, Build -NoElement | ForEach-Object { "$($_.Name): $($_.Count) devices" }
'@
    }
    if ($Step -in 0, 2) {
        Measure-FuseExample -Example 'B Inventory' -Step 'stale or not encrypted' -InputObject $arrDevicesFused -StockInputObject $arrDevicesStock -LoadMs $dblLoad -Variables @{ maximumAge = 30 } -Pipeline @'
Where-Object { $_.DaysSinceContact -gt $maximumAge -or -not $_.Encrypted } | Select-Object -Property Name, Site, DaysSinceContact, Encrypted
'@
    }
    if ($Step -in 0, 3) {
        Measure-FuseExample -Example 'B Inventory' -Step 'free disk space figures' -InputObject $arrDevices -LoadMs $dblLoad -Pipeline @'
Where-Object { $_.FreeGB -lt 50 } | Measure-Object -Property FreeGB -Average -Minimum -Maximum
'@
    }
    if ($Step -in 0, 4) {
        Measure-FuseExample -Example 'B Inventory' -Step 'outdated software' -InputObject $arrSoftware -LoadMs $dblLoad -Variables @{ product = 'Browser'; minimumMajor = 130 } -Pipeline @'
Where-Object { $_.Product -eq $product -and $_.Major -lt $minimumMajor } | Group-Object -Property Site | Sort-Object -Property Count, Name -Descending | Select-Object -First 10 -Property Name, Count
'@
    }
)

Save-FuseExample -Row $arrRows -ResultPath $ResultPath
