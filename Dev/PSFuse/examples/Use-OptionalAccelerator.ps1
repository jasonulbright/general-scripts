<#
.SYNOPSIS
    Example F: a wrapper that uses PSFuse only when it is present and the input is large.

.DESCRIPTION
    Invoke-OptionalFuse is the pattern to copy into a script. It keeps the pipeline as plain PowerShell text. The
    script still works when Fuse.ps1 is missing, when the input is small, and when PSFuse cannot fuse the pipeline.

.PARAMETER ResultPath
    The folder for examples.csv. Without it the script only prints the result.

.EXAMPLE
    .\examples\Use-OptionalAccelerator.ps1

.NOTES
    Version: 1.0.20261226.0
#>
#Requires -Version 7.0
[CmdletBinding()]
[OutputType([void])]
param (
    [string]$ResultPath = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path -Path $PSScriptRoot -ChildPath 'FuseExample.Common.ps1')


function Invoke-OptionalFuse {
    # .SYNOPSIS
    # Runs a pipeline with PSFuse when that can pay off, otherwise on the stock engine.
    #
    # .DESCRIPTION
    # Uses PSFuse when Invoke-Fused is loaded and the input has at least MinimumCount objects. Invoke-Fused itself
    # falls back to the stock engine for a pipeline that it cannot fuse. Use it only for pipelines without side
    # effects, because a fallback at run time starts the pipeline again.
    #
    # .PARAMETER InputObject
    # The input array.
    #
    # .PARAMETER Pipeline
    # The pipeline text.
    #
    # .PARAMETER Variables
    # The values of the variables in the pipeline text.
    #
    # .PARAMETER MinimumCount
    # The smallest input that goes to PSFuse. Set it from a measurement of your own pipeline.
    #
    # .EXAMPLE
    # Invoke-OptionalFuse -InputObject $arrData -Pipeline 'Where-Object { $_.Age -gt $limit }' -Variables @{ limit = 30 }
    #
    # # The same objects as: $arrData | Where-Object { $_.Age -gt 30 }
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [object] The output of the pipeline.
    #
    # .NOTES
    # Version: 1.0.20261226.0
    [CmdletBinding()]
    [OutputType([object])]
    param (
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]]$InputObject,

        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Pipeline,

        [hashtable]$Variables = @{},

        [ValidateRange(0, [int]::MaxValue)]
        [int]$MinimumCount = 100000
    )

    if ($InputObject.Length -ge $MinimumCount -and (Get-Command -Name 'Invoke-Fused' -ErrorAction Ignore)) {
        return Invoke-Fused -InputObject $InputObject -Pipeline $Pipeline -Variables $Variables
    }
    $arrNames = @($Variables.Keys)
    $strParameters = (@('data') + $arrNames | ForEach-Object -Process { '$' + $_ }) -join ', '
    $arrArguments = [System.Collections.Generic.List[object]]::new()
    $arrArguments.Add($InputObject)
    foreach ($strName in $arrNames) {
        $arrArguments.Add($Variables[$strName])
    }
    $arrArguments = $arrArguments.ToArray()
    & ([scriptblock]::Create("param($strParameters) `$data | $Pipeline")) @arrArguments
}


$hashtableVariables = @{ limit = 40 }
$hashtableCases = [ordered]@{
    '500 objects: stays on stock' = @{ Size = 500; Text = 'Where-Object { $_.Age -gt $limit } | Group-Object -Property Dept | ForEach-Object { "$($_.Name)=$($_.Count)" }' }
    '200,000 objects: fused' = @{ Size = 200000; Text = 'Where-Object { $_.Age -gt $limit } | Group-Object -Property Dept | ForEach-Object { "$($_.Name)=$($_.Count)" }' }
    '200,000 objects: cannot fuse' = @{ Size = 200000; Text = 'Where-Object { $_.Age -gt $limit } | Sort-Object -Property Age -Unique | ForEach-Object { "$($_.Age)" }' }
}

$arrRows = foreach ($strCase in $hashtableCases.Keys) {
    $arrData = New-FuseBenchData -Size $hashtableCases[$strCase].Size
    $strPipeline = $hashtableCases[$strCase].Text
    $objStockBlock = [scriptblock]::Create('param($data, $limit) $data | ' + $strPipeline)
    $objWatch = [System.Diagnostics.Stopwatch]::StartNew()
    $strEngine = 'not used'
    $dblCompile = 0
    if ($arrData.Length -ge 100000) {
        $hashtablePlan = Get-FusedPlan $strPipeline
        $dblCompile = $objWatch.Elapsed.TotalMilliseconds
        $strEngine = if ($null -ne $hashtablePlan.Type) { 'fused' } else { 'fallback' }
    }
    $arrStock = @(& $objStockBlock $arrData 40)
    $arrWrapped = @(Invoke-OptionalFuse -InputObject $arrData -Pipeline $strPipeline -Variables $hashtableVariables)
    $boolSame = Test-FuseOutput -Stock $arrStock -Fused $arrWrapped -InputSize $arrData.Length
    $arrTimes = foreach ($intRun in 1..7) {
        [GC]::Collect()
        $objWatch.Restart()
        $objOutput = & $objStockBlock $arrData 40
        $dblStock = $objWatch.Elapsed.TotalMilliseconds
        [GC]::Collect()
        $objWatch.Restart()
        $objOutput = Invoke-OptionalFuse -InputObject $arrData -Pipeline $strPipeline -Variables $hashtableVariables
        [pscustomobject]@{ Stock = $dblStock; Wrapped = $objWatch.Elapsed.TotalMilliseconds }
    }
    $dblStock = Get-FuseMedian -Value $arrTimes.Stock
    $dblWrapped = Get-FuseMedian -Value $arrTimes.Wrapped
    [pscustomobject]@{
        Example = 'F Wrapper'
        Step = $strCase
        Size = $arrData.Length
        Runs = 7
        LoadMs = 0
        StockMs = [Math]::Round($dblStock, 1)
        FusedMs = [Math]::Round($dblWrapped, 1)
        CompileMs = [Math]::Round($dblCompile, 0)
        Speedup = [Math]::Round($dblStock / $dblWrapped, 2)
        Engine = $strEngine
        Same = $boolSame
        OutputCount = @($objOutput).Count
    }
}
Save-FuseExample -Row $arrRows -ResultPath $ResultPath
