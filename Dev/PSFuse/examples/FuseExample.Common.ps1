# Shared functions of the PSFuse examples. Dot-source this file. It also loads Fuse.ps1.

. (Join-Path -Path $PSScriptRoot -ChildPath '../bench/FuseBench.Common.ps1')


function Measure-FuseExample {
    # .SYNOPSIS
    # Times one example pipeline on the stock engine and through Invoke-Fused.
    #
    # .DESCRIPTION
    # Compiles the pipeline, runs each engine to warm up, compares the two outputs, and then runs the engines in
    # turn. The first engine changes with each repetition. The compile time is in its own column.
    #
    # .PARAMETER Example
    # The name of the example.
    #
    # .PARAMETER Step
    # The name of the pipeline in the example.
    #
    # .PARAMETER InputObject
    # The input array.
    #
    # .PARAMETER StockInputObject
    # A second array with equal values for the stock engine. Use it when the pipeline copies properties of its input
    # objects with Select-Object, because that leaves data on the input objects and slows down later runs.
    #
    # .PARAMETER Pipeline
    # The pipeline text.
    #
    # .PARAMETER Variables
    # The values of the variables in the pipeline text.
    #
    # .PARAMETER LoadMs
    # The time that the example needed to get its data into memory.
    #
    # .PARAMETER Repetition
    # The number of timed runs of each engine.
    #
    # .EXAMPLE
    # Measure-FuseExample -Example 'Demo' -Step 'filter' -InputObject $arrData -Pipeline 'Where-Object { $_.Age -gt 40 }'
    #
    # # One row with StockMs, FusedMs, CompileMs, Speedup, Engine and Same
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] One row.
    #
    # .NOTES
    # Private helper of the PSFuse examples. It is not a public API and can change without notice.
    #
    # Version: 1.0.20261226.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Example,

        [Parameter(Mandatory = $true)]
        [string]$Step,

        [Parameter(Mandatory = $true)]
        [object[]]$InputObject,

        [object[]]$StockInputObject = $InputObject,

        [Parameter(Mandatory = $true)]
        [string]$Pipeline,

        [hashtable]$Variables = @{},

        [double]$LoadMs = 0,

        [ValidateRange(1, 100)]
        [int]$Repetition = 5
    )

    $arrNames = @($Variables.Keys)
    $strParameters = (@('data') + $arrNames | ForEach-Object -Process { '$' + $_ }) -join ', '
    $objStockBlock = [scriptblock]::Create("param($strParameters) `$data | $Pipeline")
    $arrArguments = [object[]]::new($arrNames.Count + 1)
    $arrArguments[0] = $StockInputObject
    for ($intIndex = 0; $intIndex -lt $arrNames.Count; $intIndex++) {
        $arrArguments[$intIndex + 1] = $Variables[$arrNames[$intIndex]]
    }

    $objWatch = [System.Diagnostics.Stopwatch]::StartNew()
    $null = Get-FusedPlan $Pipeline
    $dblCompile = $objWatch.Elapsed.TotalMilliseconds

    # The .NET runtime optimizes code only after many calls. A short loop on a part of the input starts that work.
    $arrWarmUp = [object[]]$InputObject[0..([Math]::Min(2000, $InputObject.Length) - 1)]
    $arrWarmUpArguments = [object[]]$arrArguments.Clone()
    $arrWarmUpArguments[0] = $arrWarmUp
    $objWatch.Restart()
    while ($objWatch.ElapsedMilliseconds -lt 1500) {
        $null = & $objStockBlock @arrWarmUpArguments
        $null = Invoke-Fused -InputObject $arrWarmUp -Pipeline $Pipeline -Variables $Variables
    }

    $arrStock = @(& $objStockBlock @arrArguments)
    $strVerbose = ''
    $arrFused = @(foreach ($objItem in @(Invoke-Fused -InputObject $InputObject -Pipeline $Pipeline -Variables $Variables -Verbose 4>&1)) {
            if ($objItem -is [System.Management.Automation.VerboseRecord]) {
                $strVerbose = $objItem.Message
            } else {
                $objItem
            }
        })
    $boolSame = Test-FuseOutput -Stock $arrStock -Fused $arrFused -InputSize $InputObject.Length
    $arrStock = $null
    $arrFused = $null

    $arrStockMs = [double[]]::new($Repetition)
    $arrFusedMs = [double[]]::new($Repetition)
    for ($intRun = 0; $intRun -lt $Repetition; $intRun++) {
        foreach ($intTurn in 0, 1) {
            $objOutput = $null
            [GC]::Collect()
            [GC]::WaitForPendingFinalizers()
            if (($intRun + $intTurn) % 2 -eq 0) {
                $objWatch.Restart()
                $objOutput = & $objStockBlock @arrArguments
                $arrStockMs[$intRun] = $objWatch.Elapsed.TotalMilliseconds
            } else {
                $objWatch.Restart()
                $objOutput = Invoke-Fused -InputObject $InputObject -Pipeline $Pipeline -Variables $Variables
                $arrFusedMs[$intRun] = $objWatch.Elapsed.TotalMilliseconds
            }
        }
    }
    $dblStock = Get-FuseMedian -Value $arrStockMs
    $dblFused = Get-FuseMedian -Value $arrFusedMs
    [pscustomobject]@{
        Example = $Example
        Step = $Step
        Size = $InputObject.Length
        Runs = $Repetition
        LoadMs = [Math]::Round($LoadMs, 0)
        StockMs = [Math]::Round($dblStock, 1)
        FusedMs = [Math]::Round($dblFused, 1)
        CompileMs = [Math]::Round($dblCompile, 0)
        Speedup = [Math]::Round($dblStock / $dblFused, 2)
        Engine = $(if ($strVerbose -eq 'fused: compiled loop') { 'fused' } else { 'fallback' })
        Same = $boolSame
        OutputCount = @($objOutput).Count
    }
}


function Save-FuseExample {
    # .SYNOPSIS
    # Prints the rows of an example and stores them in examples.csv.
    #
    # .DESCRIPTION
    # Replaces the older rows of the same pipelines and keeps the other rows.
    #
    # .PARAMETER Row
    # The rows of one example.
    #
    # .PARAMETER ResultPath
    # The folder of examples.csv. An empty string only prints the rows.
    #
    # .EXAMPLE
    # Save-FuseExample -Row $arrRows -ResultPath $strResults
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # None.
    #
    # .NOTES
    # Private helper of the PSFuse examples. It is not a public API and can change without notice.
    #
    # Version: 1.0.20261226.0
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory = $true)]
        [object[]]$Row,

        [AllowEmptyString()]
        [string]$ResultPath = ''
    )

    $Row | Format-Table -Property Step, Size, LoadMs, StockMs, FusedMs, CompileMs, Speedup, Engine, Same -AutoSize | Out-String -Width 160 | Write-Host
    if ($ResultPath -eq '') {
        return
    }
    $ResultPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ResultPath)
    [void][System.IO.Directory]::CreateDirectory($ResultPath)
    $strFile = Join-Path -Path $ResultPath -ChildPath 'examples.csv'
    $arrOlder = @(if (Test-Path -LiteralPath $strFile) {
            Import-Csv -LiteralPath $strFile | Where-Object -FilterScript { $_.Example -ne $Row[0].Example -or $_.Step -notin $Row.Step }
        })
    $arrOlder + $Row | Sort-Object -Property Example -Stable | Export-Csv -LiteralPath $strFile -Encoding utf8NoBOM
}
