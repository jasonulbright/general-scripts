<#
.SYNOPSIS
    Example E: one report for each site in a loop, compared with one single report.

.DESCRIPTION
    Runs the same pipeline text once per site. The site is a variable, not part of the text, so PSFuse compiles once.
    The times include the load of Fuse.ps1 and the compile. Each trial starts a new pwsh process, because a compile
    is only cold once per process.

.PARAMETER RowCount
    The number of objects in the collection.

.PARAMETER SiteCount
    The number of sites, which is the number of runs in the loop.

.PARAMETER Trial
    The number of new processes for each engine.

.PARAMETER ResultPath
    The folder for examples.csv. Without it the script only prints the result.

.PARAMETER Engine
    Used by the script itself: runs one trial of this engine in the current process and writes the times as JSON.

.EXAMPLE
    .\examples\Invoke-RepeatedReport.ps1 -SiteCount 100

.NOTES
    Version: 1.0.20261226.0
#>
#Requires -Version 7.0
[CmdletBinding()]
[OutputType([void])]
param (
    [ValidateRange(100, 1000000)]
    [int]$RowCount = 10000,

    [ValidateRange(2, 1000)]
    [int]$SiteCount = 50,

    [ValidateRange(1, 20)]
    [int]$Trial = 5,

    [string]$ResultPath = '',

    [ValidateSet('', 'stock', 'fused')]
    [string]$Engine = ''
)

$ErrorActionPreference = 'Stop'
$strPipeline = 'Where-Object { $_.Site -eq $site -and $_.Age -gt 30 } | Group-Object -Property Owner | Sort-Object -Property Count, Name -Descending | ForEach-Object { "$($_.Name): $($_.Count)" }'

if ($Engine -ne '') {
    $arrItems = @(for ($intRow = 1; $intRow -le $RowCount; $intRow++) {
            [pscustomobject]@{ Site = "S$($intRow % $SiteCount)"; Age = ($intRow * 7) % 90; Owner = "Team$($intRow % 23)" }
        })
    $objStockBlock = [scriptblock]::Create('param($data, $site) $data | ' + $strPipeline)
    $intLines = 0
    $dblFirst = 0.0
    $objWatch = [System.Diagnostics.Stopwatch]::StartNew()
    if ($Engine -eq 'fused') {
        . (Join-Path -Path $PSScriptRoot -ChildPath '../src/Fuse.ps1')
    }
    for ($intSite = 0; $intSite -lt $SiteCount; $intSite++) {
        $strSite = "S$intSite"
        $objOutput = if ($Engine -eq 'fused') {
            Invoke-Fused -InputObject $arrItems -Pipeline $strPipeline -Variables @{ site = $strSite }
        } else {
            & $objStockBlock $arrItems $strSite
        }
        $intLines += @($objOutput).Count
        if ($intSite -eq 0) {
            $dblFirst = $objWatch.Elapsed.TotalMilliseconds
        }
    }
    [pscustomobject]@{ First = $dblFirst; All = $objWatch.Elapsed.TotalMilliseconds; Lines = $intLines } | ConvertTo-Json -Compress
    return
}

. (Join-Path -Path $PSScriptRoot -ChildPath 'FuseExample.Common.ps1')
$hashtableTimes = @{ stock = @(); fused = @() }
foreach ($intTrial in 1..$Trial) {
    foreach ($strEngine in 'stock', 'fused') {
        $strLine = & ([Environment]::ProcessPath) -NoProfile -File $PSCommandPath -RowCount $RowCount -SiteCount $SiteCount -Engine $strEngine |
            Select-Object -Last 1
        if ($LASTEXITCODE -ne 0) {
            throw ("The trial of the engine {0} failed." -f $strEngine)
        }
        $hashtableTimes[$strEngine] = $hashtableTimes[$strEngine] + ($strLine | ConvertFrom-Json)
    }
}

$arrRows = foreach ($strColumn in 'First', 'All') {
    $dblStock = Get-FuseMedian -Value $hashtableTimes.stock.$strColumn
    $dblFused = Get-FuseMedian -Value $hashtableTimes.fused.$strColumn
    [pscustomobject]@{
        Example = 'E Repeated report'
        Step = $(if ($strColumn -eq 'First') { '1 run, compile included' } else { "$SiteCount runs, compile included" })
        Size = $RowCount
        Runs = $Trial
        LoadMs = 0
        StockMs = [Math]::Round($dblStock, 1)
        FusedMs = [Math]::Round($dblFused, 1)
        CompileMs = 0
        Speedup = [Math]::Round($dblStock / $dblFused, 2)
        Engine = 'fused'
        Same = $hashtableTimes.stock[0].Lines -eq $hashtableTimes.fused[0].Lines
        OutputCount = $hashtableTimes.stock[0].Lines
    }
}
Save-FuseExample -Row $arrRows -ResultPath $ResultPath
