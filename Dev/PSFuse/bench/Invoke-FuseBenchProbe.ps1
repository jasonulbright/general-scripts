<#
.SYNOPSIS
    Takes one measurement that needs a new process, and writes it as one line of JSON.

.DESCRIPTION
    Invoke-FuseBench.ps1 starts this script in a new pwsh process for each measurement.

    Mode compile: the first Get-FusedPlan call of the process, a cached call, and a second compile of the same
    pipeline under a new cache key.
    Mode oneshot: one call on data that is already in memory, with nothing warmed up. The fused time includes the
    compile. The time to load Fuse.ps1 is separate.
    Mode memory: managed bytes allocated by one warm call, and the peak working set of the process.

.PARAMETER Mode
    The measurement: compile, oneshot or memory.

.PARAMETER Case
    The pipeline name in Suite.psd1.

.PARAMETER Size
    The number of input objects. Mode compile does not use it.

.PARAMETER Engine
    The engine: stock or fused. Mode compile does not use it.

.EXAMPLE
    .\Invoke-FuseBenchProbe.ps1 -Mode oneshot -Case 'group-low' -Size 10000 -Engine fused

.NOTES
    Version: 1.0.20261226.0
#>
#Requires -Version 7.0
[CmdletBinding()]
[OutputType([string])]
param (
    [Parameter(Mandatory = $true)]
    [ValidateSet('compile', 'oneshot', 'memory')]
    [string]$Mode,

    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$Case,

    [ValidateRange(1, 10000000)]
    [int]$Size = 1,

    [ValidateSet('stock', 'fused')]
    [string]$Engine = 'fused'
)

$ErrorActionPreference = 'Stop'
$objWatch = [System.Diagnostics.Stopwatch]::StartNew()
. (Join-Path -Path $PSScriptRoot -ChildPath '../src/Fuse.ps1')
$dblLoad = $objWatch.Elapsed.TotalMilliseconds
. (Join-Path -Path $PSScriptRoot -ChildPath 'FuseBench.Common.ps1')

$hashtableSuite = Import-PowerShellDataFile -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath 'Suite.psd1')
$strPipeline = ''
foreach ($hashtablePipeline in $hashtableSuite.Pipelines) {
    if ($hashtablePipeline.Name -eq $Case) {
        $strPipeline = $hashtablePipeline.Text
    }
}
if ($strPipeline -eq '') {
    throw ("Unknown case: {0}" -f $Case)
}
$hashtableVariables = @{ min = 40; dept = 'eng' }
$objStockBlock = [scriptblock]::Create('param($data, $min, $dept) $data | ' + $strPipeline)
$hashtableResult = [ordered]@{ Mode = $Mode; Case = $Case; Size = $Size; Engine = $Engine }

if ($Mode -eq 'compile') {
    $objWatch.Restart()
    $hashtablePlan = Get-FusedPlan $strPipeline
    $hashtableResult['FirstCompileMs'] = [Math]::Round($objWatch.Elapsed.TotalMilliseconds, 2)
    if ($null -eq $hashtablePlan.Type) {
        throw ("Pipeline did not fuse: {0}" -f $hashtablePlan.Reason)
    }
    $objWatch.Restart()
    $null = Get-FusedPlan $strPipeline
    $hashtableResult['CachedLookupMs'] = [Math]::Round($objWatch.Elapsed.TotalMilliseconds, 4)
    $objWatch.Restart()
    $null = Get-FusedPlan ($strPipeline + ' ')
    $hashtableResult['LaterCompileMs'] = [Math]::Round($objWatch.Elapsed.TotalMilliseconds, 2)
    $hashtableResult['LoadMs'] = [Math]::Round($dblLoad, 2)
}

if ($Mode -eq 'oneshot') {
    $arrData = New-FuseBenchData -Size $Size
    [GC]::Collect()
    if ($Engine -eq 'stock') {
        $objWatch.Restart()
        $objOutput = & $objStockBlock $arrData 40 'eng'
        $objWatch.Stop()
        $dblLoad = 0
    } else {
        $objWatch.Restart()
        $objOutput = Invoke-Fused -InputObject $arrData -Pipeline $strPipeline -Variables $hashtableVariables
        $objWatch.Stop()
    }
    $hashtableResult['CallMs'] = [Math]::Round($objWatch.Elapsed.TotalMilliseconds, 2)
    $hashtableResult['LoadMs'] = [Math]::Round($dblLoad, 2)
    $hashtableResult['OutputCount'] = @($objOutput).Count
}

if ($Mode -eq 'memory') {
    $arrData = New-FuseBenchData -Size $Size
    $arrWarmUp = [object[]]$arrData[0..([Math]::Min(199, $Size - 1))]
    if ($Engine -eq 'stock') {
        $null = & $objStockBlock $arrWarmUp 40 'eng'
    } else {
        $null = Invoke-Fused -InputObject $arrWarmUp -Pipeline $strPipeline -Variables $hashtableVariables
    }
    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
    [GC]::Collect()
    $objProcess = [System.Diagnostics.Process]::GetCurrentProcess()
    $intWorkingSetBefore = $objProcess.WorkingSet64
    $intPeakBefore = $objProcess.PeakWorkingSet64
    $intAllocatedBefore = [GC]::GetTotalAllocatedBytes($true)
    if ($Engine -eq 'stock') {
        $objOutput = & $objStockBlock $arrData 40 'eng'
    } else {
        $objOutput = Invoke-Fused -InputObject $arrData -Pipeline $strPipeline -Variables $hashtableVariables
    }
    $intAllocatedAfter = [GC]::GetTotalAllocatedBytes($true)
    $objProcess.Refresh()
    $hashtableResult['AllocatedMB'] = [Math]::Round(($intAllocatedAfter - $intAllocatedBefore) / 1MB, 2)
    $hashtableResult['WorkingSetBeforeMB'] = [Math]::Round($intWorkingSetBefore / 1MB, 1)
    $hashtableResult['PeakBeforeMB'] = [Math]::Round($intPeakBefore / 1MB, 1)
    $hashtableResult['PeakAfterMB'] = [Math]::Round($objProcess.PeakWorkingSet64 / 1MB, 1)
    $hashtableResult['OutputCount'] = @($objOutput).Count
}

[pscustomobject]$hashtableResult | ConvertTo-Json -Compress
