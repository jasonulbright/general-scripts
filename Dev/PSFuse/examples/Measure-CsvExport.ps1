<#
.SYNOPSIS
    Example A: summarizes a large CSV export with PSFuse and with the stock engine.

.DESCRIPTION
    Writes a synthetic web request export to a temporary file, loads it with Import-Csv and runs three reports on it.

    Import-Csv returns every column as a string. PSFuse cannot add strings as numbers, so a sum over a CSV column
    falls back to the stock engine. The last two steps show that case, and the same sum after a conversion to [int].

.PARAMETER RowCount
    The number of rows in the export.

.PARAMETER Step
    The number of one pipeline of the example. Zero runs all pipelines on the same data in one process.

.PARAMETER ResultPath
    The folder for examples.csv. Without it the script only prints the result.

.EXAMPLE
    .\examples\Measure-CsvExport.ps1

.NOTES
    Version: 1.0.20261226.0
#>
#Requires -Version 7.0
[CmdletBinding()]
[OutputType([void])]
param (
    [ValidateRange(100, 5000000)]
    [int]$RowCount = 500000,

    [ValidateRange(0, 10)]
    [int]$Step = 0,

    [string]$ResultPath = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path -Path $PSScriptRoot -ChildPath 'FuseExample.Common.ps1')

$strExport = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ("psfuse-example-{0}.csv" -f [guid]::NewGuid())
try {
    $arrStatus = @(200, 200, 200, 200, 304, 200, 404, 200, 200, 500, 200, 301, 503)
    $objWriter = [System.IO.StreamWriter]::new($strExport)
    try {
        $objWriter.WriteLine('Time,Server,Path,Status,Bytes')
        for ($intRow = 1; $intRow -le $RowCount; $intRow++) {
            $objWriter.WriteLine("2026-01-01T00:00:00,web$($intRow % 12),/app/page$(($intRow * 7919L) % 400),$($arrStatus[$intRow % 13]),$(($intRow * 31) % 90000)")
        }
    } finally {
        $objWriter.Dispose()
    }

    $objWatch = [System.Diagnostics.Stopwatch]::StartNew()
    $arrRequests = @(Import-Csv -LiteralPath $strExport)
    $dblLoad = $objWatch.Elapsed.TotalMilliseconds
} finally {
    if (Test-Path -LiteralPath $strExport) {
        Remove-Item -LiteralPath $strExport
    }
}

$arrRows = @(
    # The number is on the left, so PowerShell converts the string column to a number for the comparison.
    if ($Step -in 0, 1) {
        Measure-FuseExample -Example 'A CSV export' -Step 'errors by server' -InputObject $arrRequests -LoadMs $dblLoad -Pipeline @'
Where-Object { 500 -le $_.Status } | Group-Object -Property Server | Sort-Object -Property Count -Descending | ForEach-Object { "$($_.Name): $($_.Count) errors" }
'@
    }
    if ($Step -in 0, 2) {
        Measure-FuseExample -Example 'A CSV export' -Step 'top 10 missing pages' -InputObject $arrRequests -LoadMs $dblLoad -Pipeline @'
Where-Object { $_.Status -eq "404" } | Group-Object -Property Path -NoElement | Sort-Object -Property Count, Name -Descending | Select-Object -First 10 -Property Name, Count
'@
    }
    if ($Step -in 0, 3) {
        Measure-FuseExample -Example 'A CSV export' -Step 'sum of a string column' -InputObject $arrRequests -LoadMs $dblLoad -Pipeline @'
Where-Object { $_.Status -eq "200" } | Measure-Object -Property Bytes -Sum -Maximum
'@
    }
)

$objWatch.Restart()
foreach ($objRequest in $arrRequests) {
    $objRequest.Bytes = [int]$objRequest.Bytes
}
$dblConvert = $dblLoad + $objWatch.Elapsed.TotalMilliseconds
if ($Step -in 0, 4) {
    $arrRows = $arrRows + (Measure-FuseExample -Example 'A CSV export' -Step 'sum after [int] conversion' -InputObject $arrRequests -LoadMs $dblConvert -Pipeline @'
Where-Object { $_.Status -eq "200" } | Measure-Object -Property Bytes -Sum -Maximum
'@)
}

Save-FuseExample -Row $arrRows -ResultPath $ResultPath
