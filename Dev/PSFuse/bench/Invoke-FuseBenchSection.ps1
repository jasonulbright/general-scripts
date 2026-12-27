<#
.SYNOPSIS
    Runs one section of the PSFuse benchmark in the current process.

.DESCRIPTION
    Invoke-FuseBench.ps1 starts this script in a new pwsh process for each section. The script writes one row per
    timed run to raw-<section>.csv in the result folder. It measures each cell of 10,000 objects or more in one more
    new process with new input. A stock pipeline leaves data on its input objects, and in a shared process that makes
    the garbage collector slower for each later cell.

.PARAMETER Section
    The section name: families-<size>, tiny, selectivity, shapes or fallback.

.PARAMETER ResultPath
    The folder for the CSV files.

.PARAMETER Cell
    The number of one cell. The script then measures only this cell and writes raw-cell.csv. It uses this parameter
    to start itself.

.PARAMETER Quick
    Uses two repetitions per cell. Use it to check the scripts, not to publish numbers.

.EXAMPLE
    .\Invoke-FuseBenchSection.ps1 -Section 'families-1000' -ResultPath .\results

.NOTES
    Version: 1.0.20261226.0
#>
#Requires -Version 7.0
[CmdletBinding()]
[OutputType([void])]
param (
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^(families-\d+|tiny|selectivity|shapes|fallback)$')]
    [string]$Section,

    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$ResultPath,

    [ValidateRange(-1, [int]::MaxValue)]
    [int]$Cell = -1,

    [switch]$Quick
)

$ErrorActionPreference = 'Stop'
. (Join-Path -Path $PSScriptRoot -ChildPath 'FuseBench.Common.ps1')

$ResultPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ResultPath)
$hashtableSuite = Import-PowerShellDataFile -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath 'Suite.psd1')
$listRows = [System.Collections.Generic.List[pscustomobject]]::new()
$listRejectRows = [System.Collections.Generic.List[pscustomobject]]::new()

# Short runs have more relative noise and get more repetitions.
$scriptblockRepetition = {
    param ([int]$Size)
    if ($Quick) { return 2 }
    if ($Size -le 100) { return 51 }
    if ($Size -le 1000) { return 21 }
    if ($Size -le 10000) { return 11 }
    if ($Size -le 100000) { return 7 }
    return 5
}

#region Cells
$listCells = [System.Collections.Generic.List[hashtable]]::new()
if ($Section -like 'families-*' -or $Section -eq 'tiny') {
    $arrSizes = if ($Section -eq 'tiny') { @(1, 10, 100) } else { @([int]$Section.Split('-')[1]) }
    foreach ($intSize in $arrSizes) {
        $arrPipelines = @($hashtableSuite.Pipelines | Where-Object -FilterScript {
                ($Section -ne 'tiny' -or $_.Tiny) -and ($intSize -lt 1000000 -or $_.Large)
            })
        foreach ($hashtablePipeline in ($arrPipelines | Get-Random -Count $arrPipelines.Count -SetSeed 20261226)) {
            $listCells.Add(@{
                    Size = $intSize
                    Shape = 'object'
                    Text = $hashtablePipeline.Text
                    OwnInput = [bool]$hashtablePipeline.OwnInput
                    Label = [ordered]@{ Family = $hashtablePipeline.Family; Case = $hashtablePipeline.Name }
                })
        }
    }
}
if ($Section -eq 'selectivity') {
    foreach ($hashtablePipeline in $hashtableSuite.Selectivity.Pipelines) {
        foreach ($intPercent in $hashtableSuite.Selectivity.Percent) {
            $listCells.Add(@{
                    Size = 100000
                    Shape = 'object'
                    Text = $hashtablePipeline.Text.Replace('{0}', [string]$intPercent)
                    Label = [ordered]@{ Case = $hashtablePipeline.Name; Percent = $intPercent }
                })
        }
    }
}
if ($Section -eq 'shapes') {
    foreach ($hashtableShape in $hashtableSuite.Shapes) {
        $listCells.Add(@{
                Size = 100000
                Shape = $hashtableShape.Data
                Text = $hashtableShape.Text
                Label = [ordered]@{ Shape = $hashtableShape.Shape; Case = $hashtableShape.Name }
            })
    }
}
if ($Section -eq 'fallback') {
    foreach ($intSize in @(100, 10000, 100000)) {
        foreach ($strKind in @('Rejected', 'Bail')) {
            foreach ($hashtableCase in $hashtableSuite.Fallback[$strKind]) {
                $listCells.Add(@{
                        Size = $intSize
                        Shape = 'bail'
                        Text = $hashtableCase.Text
                        ExpectFallback = $true
                        Label = [ordered]@{ Kind = $strKind; Case = $hashtableCase.Name }
                    })
            }
        }
    }
}
#endregion Cells

for ($intCell = 0; $intCell -lt $listCells.Count; $intCell++) {
    if ($Cell -ge 0 -and $intCell -ne $Cell) {
        continue
    }
    $hashtableCell = $listCells[$intCell]
    if ($Cell -lt 0) {
        Write-Host ('  {0,9} {1}' -f $hashtableCell.Size, ($hashtableCell.Label.Values -join ', '))
    }
    if ($Cell -lt 0 -and $hashtableCell.Size -ge 10000) {
        $arrArguments = @('-NoProfile', '-File', $PSCommandPath, '-Section', $Section, '-ResultPath', $ResultPath, '-Cell', $intCell)
        if ($Quick) {
            $arrArguments = $arrArguments + '-Quick'
        }
        & ([Environment]::ProcessPath) $arrArguments
        if ($LASTEXITCODE -ne 0) {
            throw ("Cell {0} of {1} failed." -f $intCell, $Section)
        }
        $strCellFile = Join-Path -Path $ResultPath -ChildPath 'raw-cell.csv'
        foreach ($objRow in (Import-Csv -LiteralPath $strCellFile)) {
            $listRows.Add($objRow)
        }
        Remove-Item -LiteralPath $strCellFile
        continue
    }

    # The .NET runtime optimizes code only after many calls. Without this step the first timed runs are slower.
    $arrWarmUpData = New-FuseBenchData -Size 2000 -Shape $hashtableCell.Shape
    $objStockBlock = [scriptblock]::Create('param($data, $min, $dept) $data | ' + $hashtableCell.Text)
    $null = Get-FusedPlan $hashtableCell.Text
    $objWatch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($objWatch.ElapsedMilliseconds -lt 1500) {
        $null = & $objStockBlock $arrWarmUpData 40 'eng'
        $null = Invoke-Fused -InputObject $arrWarmUpData -Pipeline $hashtableCell.Text -Variables @{ min = 40; dept = 'eng' }
    }
    $arrWarmUpData = $null

    $hashtableParameters = @{
        Pipeline = $hashtableCell.Text
        InputObject = New-FuseBenchData -Size $hashtableCell.Size -Shape $hashtableCell.Shape
        Repetition = & $scriptblockRepetition $hashtableCell.Size
        Label = $hashtableCell.Label
        Random = [System.Random]::new(20261226 + $intCell)
        ExpectFallback = [bool]$hashtableCell.ExpectFallback
    }
    if ($hashtableCell.OwnInput) {
        $hashtableParameters.StockInputObject = New-FuseBenchData -Size $hashtableCell.Size
    }
    foreach ($objRow in (Measure-FusePair @hashtableParameters)) {
        $listRows.Add($objRow)
    }
}

if ($Section -eq 'fallback' -and $Cell -lt 0) {
    # Trailing spaces make a new cache key, so each call parses and rejects the text again.
    $objWatch = [System.Diagnostics.Stopwatch]::new()
    foreach ($hashtableCase in $hashtableSuite.Fallback.Rejected) {
        for ($intRun = 1; $intRun -le 30; $intRun++) {
            $strText = $hashtableCase.Text + (' ' * $intRun)
            $objWatch.Restart()
            $null = Get-FusedPlan $strText
            $objWatch.Stop()
            $listRejectRows.Add([pscustomobject]@{
                    Case = $hashtableCase.Name
                    Run = $intRun
                    RejectMs = [Math]::Round($objWatch.Elapsed.TotalMilliseconds, 4)
                })
        }
    }
    $listRejectRows | Export-Csv -LiteralPath (Join-Path -Path $ResultPath -ChildPath 'raw-reject.csv') -Encoding utf8NoBOM
}

$strOutput = if ($Cell -ge 0) { 'raw-cell.csv' } else { "raw-$Section.csv" }
$listRows | Export-Csv -LiteralPath (Join-Path -Path $ResultPath -ChildPath $strOutput) -Encoding utf8NoBOM
