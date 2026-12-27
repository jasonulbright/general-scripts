<#
.SYNOPSIS
    Reduces the raw benchmark timings to summary CSV files.

.DESCRIPTION
    Reads raw-*.csv in the result folder and writes summary-*.csv. It takes no measurement. The computed columns are
    medians, quartiles, ratios of medians, and break-even values from measured medians.

.PARAMETER ResultPath
    The folder with the raw CSV files. The default is the results folder of the experiment.

.EXAMPLE
    .\bench\New-FuseSummary.ps1

.NOTES
    Version: 1.0.20261226.0
#>
#Requires -Version 7.0
[CmdletBinding()]
[OutputType([void])]
param (
    [ValidateNotNullOrEmpty()]
    [string]$ResultPath = (Join-Path -Path $PSScriptRoot -ChildPath '../results')
)

$ErrorActionPreference = 'Stop'
. (Join-Path -Path $PSScriptRoot -ChildPath 'FuseBench.Common.ps1')
$ResultPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ResultPath)

$scriptblockRead = {
    param ([string]$Filter)
    foreach ($objFile in (Get-ChildItem -LiteralPath $ResultPath -Filter $Filter -File)) {
        Import-Csv -LiteralPath $objFile.FullName
    }
}
$scriptblockSave = {
    param ([object[]]$Row, [string]$Name)
    $Row | Export-Csv -LiteralPath (Join-Path -Path $ResultPath -ChildPath $Name) -Encoding utf8NoBOM
}

$arrFamilySummary = @()
$arrRows = @(& $scriptblockRead 'raw-tiny.csv') + @(& $scriptblockRead 'raw-families-*.csv')
if ($arrRows.Count -gt 0) {
    $arrFamilySummary = @(Get-FuseSummary -Row $arrRows -Key 'Family', 'Case', 'Size' | Sort-Object -Property Family, Case, { [int]$_.Size })
    & $scriptblockSave $arrFamilySummary 'summary-families.csv'
}
foreach ($hashtableSection in @(
        @{ Name = 'selectivity'; Key = @('Case', 'Percent', 'Size') }
        @{ Name = 'shapes'; Key = @('Shape', 'Case', 'Size') }
        @{ Name = 'fallback'; Key = @('Kind', 'Case', 'Size') }
    )) {
    $arrRows = @(& $scriptblockRead "raw-$($hashtableSection.Name).csv")
    if ($arrRows.Count -gt 0) {
        & $scriptblockSave @(Get-FuseSummary -Row $arrRows -Key $hashtableSection.Key) "summary-$($hashtableSection.Name).csv"
    }
}

$arrCompileSummary = @()
$arrRows = @(& $scriptblockRead 'raw-compile.csv')
if ($arrRows.Count -gt 0) {
    $arrCompileSummary = @($arrRows | Group-Object -Property Case | ForEach-Object -Process {
            [pscustomobject]@{
                Case = $_.Name
                Runs = $_.Count
                FirstCompileMs = [Math]::Round((Get-FuseMedian -Value $_.Group.FirstCompileMs), 1)
                LaterCompileMs = [Math]::Round((Get-FuseMedian -Value $_.Group.LaterCompileMs), 1)
                CachedLookupMs = [Math]::Round((Get-FuseMedian -Value $_.Group.CachedLookupMs), 4)
                LoadMs = [Math]::Round((Get-FuseMedian -Value $_.Group.LoadMs), 1)
            }
        })
    & $scriptblockSave $arrCompileSummary 'summary-compile.csv'
}

$arrRows = @(& $scriptblockRead 'raw-oneshot.csv')
if ($arrRows.Count -gt 0) {
    $arrOneShot = @($arrRows | Group-Object -Property Case, Size | ForEach-Object -Process {
            $arrStockRows = @($_.Group | Where-Object -Property Engine -EQ -Value 'stock')
            $arrFusedRows = @($_.Group | Where-Object -Property Engine -EQ -Value 'fused')
            $dblStock = Get-FuseMedian -Value $arrStockRows.CallMs
            $dblFused = Get-FuseMedian -Value ([double[]]@($arrFusedRows | ForEach-Object -Process { [double]$_.CallMs + [double]$_.LoadMs }))
            [pscustomobject]@{
                Case = $_.Group[0].Case
                Size = [int]$_.Group[0].Size
                Runs = $arrStockRows.Count
                StockMs = [Math]::Round($dblStock, 1)
                FusedWithLoadAndCompileMs = [Math]::Round($dblFused, 1)
                Speedup = [Math]::Round($dblStock / $dblFused, 3)
                SameOutputCount = ($arrStockRows[0].OutputCount -eq $arrFusedRows[0].OutputCount)
            }
        } | Sort-Object -Property Case, Size)
    & $scriptblockSave $arrOneShot 'summary-oneshot.csv'
}

$arrRows = @(& $scriptblockRead 'raw-memory.csv')
if ($arrRows.Count -gt 0) {
    $arrMemory = @($arrRows | Group-Object -Property Case, Engine | ForEach-Object -Process {
            [pscustomobject]@{
                Case = $_.Group[0].Case
                Size = [int]$_.Group[0].Size
                Engine = $_.Group[0].Engine
                Runs = $_.Count
                AllocatedMB = [Math]::Round((Get-FuseMedian -Value $_.Group.AllocatedMB), 1)
                WorkingSetBeforeMB = [Math]::Round((Get-FuseMedian -Value $_.Group.WorkingSetBeforeMB), 0)
                PeakBeforeMB = [Math]::Round((Get-FuseMedian -Value $_.Group.PeakBeforeMB), 0)
                PeakAfterMB = [Math]::Round((Get-FuseMedian -Value $_.Group.PeakAfterMB), 0)
            }
        })
    & $scriptblockSave $arrMemory 'summary-memory.csv'
}

# Break-even is the point on the straight line between two measured sizes at which the fused time is equal to the
# stock time. WarmObjects ignores the compile. The OneRunObjects columns add one compile to the fused time.
$scriptblockCrossing = {
    param ([object[]]$Point, [double]$FixedCost)
    $dblPreviousSize = 0.0
    $dblPreviousGain = 0.0
    $boolFirst = $true
    foreach ($objPoint in $Point) {
        $dblGain = [double]$objPoint.StockMedianMs - [double]$objPoint.FusedMedianMs - $FixedCost
        if ($dblGain -ge 0) {
            if ($boolFirst) {
                return "<=$($objPoint.Size)"
            }
            $dblShare = (-$dblPreviousGain) / ($dblGain - $dblPreviousGain)
            return [string][Math]::Ceiling($dblPreviousSize + ([double]$objPoint.Size - $dblPreviousSize) * $dblShare)
        }
        $dblPreviousSize = [double]$objPoint.Size
        $dblPreviousGain = $dblGain
        $boolFirst = $false
    }
    return ">$([int]$dblPreviousSize)"
}
$scriptblockRuns = {
    param ([object[]]$Point, [int]$Size, [double]$Compile)
    $objPoint = $Point | Where-Object -FilterScript { [int]$_.Size -eq $Size }
    if ($null -eq $objPoint) {
        return ''
    }
    $dblGain = [double]$objPoint.StockMedianMs - [double]$objPoint.FusedMedianMs
    if ($dblGain -le 0) {
        return 'never'
    }
    return [string][Math]::Ceiling($Compile / $dblGain)
}
if ($arrFamilySummary.Count -gt 0 -and $arrCompileSummary.Count -gt 0) {
    $arrBreakEven = @(foreach ($objCompile in $arrCompileSummary) {
            $arrPoints = @($arrFamilySummary | Where-Object -Property Case -EQ -Value $objCompile.Case | Sort-Object -Property { [int]$_.Size })
            if ($arrPoints.Count -eq 0) {
                continue
            }
            [pscustomobject]@{
                Family = $arrPoints[0].Family
                Case = $objCompile.Case
                FirstCompileMs = $objCompile.FirstCompileMs
                LaterCompileMs = $objCompile.LaterCompileMs
                WarmObjects = & $scriptblockCrossing $arrPoints 0
                OneRunObjectsFirstCompile = & $scriptblockCrossing $arrPoints $objCompile.FirstCompileMs
                OneRunObjectsLaterCompile = & $scriptblockCrossing $arrPoints $objCompile.LaterCompileMs
                RunsAt1000 = & $scriptblockRuns $arrPoints 1000 $objCompile.FirstCompileMs
                RunsAt10000 = & $scriptblockRuns $arrPoints 10000 $objCompile.FirstCompileMs
                RunsAt100000 = & $scriptblockRuns $arrPoints 100000 $objCompile.FirstCompileMs
            }
        })
    & $scriptblockSave @($arrBreakEven | Sort-Object -Property Family, Case) 'summary-breakeven.csv'
}
Write-Host ("Summary written to {0}" -f $ResultPath)
