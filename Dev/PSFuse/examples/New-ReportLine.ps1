<#
.SYNOPSIS
    Example D: builds text lines for a report from a large collection.

.DESCRIPTION
    Creates synthetic order objects and builds one text line per object: a delimited line, an HTML table row and a
    line with a calculated value.

.PARAMETER RowCount
    The number of objects.

.PARAMETER Step
    The number of one pipeline of the example. Zero runs all pipelines on the same data in one process.

.PARAMETER ResultPath
    The folder for examples.csv. Without it the script only prints the result.

.EXAMPLE
    .\examples\New-ReportLine.ps1

.NOTES
    Version: 1.0.20261226.0
#>
#Requires -Version 7.0
[CmdletBinding()]
[OutputType([void])]
param (
    [ValidateRange(100, 5000000)]
    [int]$RowCount = 200000,

    [ValidateRange(0, 10)]
    [int]$Step = 0,

    [string]$ResultPath = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path -Path $PSScriptRoot -ChildPath 'FuseExample.Common.ps1')

$objWatch = [System.Diagnostics.Stopwatch]::StartNew()
$arrOrders = @(for ($intRow = 1; $intRow -le $RowCount; $intRow++) {
        [pscustomobject]@{
            Number = $intRow
            Customer = "Customer $($intRow % 900)"
            Region = "R$($intRow % 8)"
            Quantity = 1 + $intRow % 20
            Price = 5 + ($intRow % 300) / 4
        }
    })
$dblLoad = $objWatch.Elapsed.TotalMilliseconds

$arrRows = @(
    if ($Step -in 0, 1) {
        Measure-FuseExample -Example 'D Report lines' -Step 'delimited lines' -InputObject $arrOrders -LoadMs $dblLoad -Pipeline @'
ForEach-Object { "$($_.Number);$($_.Customer);$($_.Region);$($_.Quantity);$($_.Price)" }
'@
    }
    if ($Step -in 0, 2) {
        Measure-FuseExample -Example 'D Report lines' -Step 'HTML rows, filtered' -InputObject $arrOrders -LoadMs $dblLoad -Variables @{ region = 'R3' } -Pipeline @'
Where-Object { $_.Region -eq $region } | ForEach-Object { "<tr><td>$($_.Number)</td><td>$($_.Customer)</td><td>$($_.Quantity)</td></tr>" }
'@
    }
    if ($Step -in 0, 3) {
        Measure-FuseExample -Example 'D Report lines' -Step 'line with calculation' -InputObject $arrOrders -LoadMs $dblLoad -Pipeline @'
Where-Object { $_.Quantity * $_.Price -gt 500 } | ForEach-Object { "$($_.Number): $($_.Customer.ToUpper()) total $($_.Quantity * $_.Price)" }
'@
    }
)

Save-FuseExample -Row $arrRows -ResultPath $ResultPath
