<#
.SYNOPSIS
    Writes the measured numbers into README.md and USE-CASES.md.

.DESCRIPTION
    Replaces the text between "<!-- BEGIN:name -->" and "<!-- END:name -->" with tables and sentences from the CSV
    files in the result folder. Text outside the markers stays as it is. No number in the reports is typed by hand.

.PARAMETER ResultPath
    The folder with the CSV files. The default is the results folder of the experiment.

.EXAMPLE
    .\bench\Update-Report.ps1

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
$objCulture = [System.Globalization.CultureInfo]::InvariantCulture

$scriptblockLoad = {
    param ([string]$Name)
    Import-Csv -LiteralPath (Join-Path -Path $ResultPath -ChildPath $Name)
}
$scriptblockNumber = {
    param ([double]$Value)
    if ([Math]::Abs($Value) -ge 100) { return $Value.ToString('N0', $objCulture) }
    if ([Math]::Abs($Value) -ge 10) { return $Value.ToString('0.0', $objCulture) }
    if ([Math]::Abs($Value) -ge 1) { return $Value.ToString('0.00', $objCulture) }
    return $Value.ToString('0.###', $objCulture)
}
# Turns "1234" into "1,234" and keeps a leading "<=" or ">".
$scriptblockCount = {
    param ([string]$Value)
    if ($Value -match '^(\D*)(\d+)$') { return $Matches[1] + ([long]$Matches[2]).ToString('N0', $objCulture) }
    return $Value
}

$arrFamilies = @(& $scriptblockLoad 'summary-families.csv')
$arrBreakEven = @(& $scriptblockLoad 'summary-breakeven.csv')
$arrCompile = @(& $scriptblockLoad 'summary-compile.csv')
$arrOneShot = @(& $scriptblockLoad 'summary-oneshot.csv')
$arrSelectivity = @(& $scriptblockLoad 'summary-selectivity.csv')
$arrShapes = @(& $scriptblockLoad 'summary-shapes.csv')
$arrFallback = @(& $scriptblockLoad 'summary-fallback.csv')
$arrReject = @(& $scriptblockLoad 'raw-reject.csv')
$arrMemory = @(& $scriptblockLoad 'summary-memory.csv')
$arrSections = @(& $scriptblockLoad 'sections.csv')
$arrExamples = @(& $scriptblockLoad 'examples.csv')
$objEnvironment = Get-Content -LiteralPath (Join-Path -Path $ResultPath -ChildPath 'environment.json') -Raw | ConvertFrom-Json

$scriptblockCell = {
    param ([string]$Case, [int]$Size)
    $arrFamilies | Where-Object -FilterScript { $_.Case -eq $Case -and [int]$_.Size -eq $Size }
}
$hashtableBlocks = @{}

#region Method
$hashtableBlocks['environment'] = @(
    '| Item | Value |'
    '|---|---|'
    "| Date | $($objEnvironment.Date) |"
    "| PowerShell | $($objEnvironment.PowerShell) on $($objEnvironment.DotNet) |"
    "| Operating system | $($objEnvironment.OperatingSystem) |"
    "| Processor | $($objEnvironment.Processor), $($objEnvironment.LogicalProcessors) logical processors |"
    "| Memory | $($objEnvironment.MemoryGB) GB |"
)
$dblMinutes = ($arrSections | ForEach-Object -Process { [double]$_.Seconds } | Measure-Object -Sum).Sum / 60
$hashtableBlocks['suite'] = @(
    "The sections took $(& $scriptblockNumber $dblMinutes) minutes in total."
    ''
    '| Section | Seconds | CPU load of other processes before the start | Failures |'
    '|---|---:|---:|---|'
    foreach ($objSection in $arrSections) {
        "| $($objSection.Section) | $([double]$objSection.Seconds) | $($objSection.CpuLoadBeforePercent)% | $(if ($objSection.Failures) { $objSection.Failures } else { 'none' }) |"
    }
)
$arrPairs = $arrFamilies + $arrSelectivity + $arrShapes + $arrFallback
$intDifferent = @($arrPairs | Where-Object -Property Same -NE -Value 'True').Count
$arrTestLines = Get-Content -LiteralPath (Join-Path -Path $ResultPath -ChildPath 'test-fuse.txt')
$hashtableBlocks['correctness'] = @(
    "- Benchmark cells with a full comparison of the outputs: $($arrPairs.Count). Cells with a different output: $intDifferent."
    "- One-shot cells with a comparison of the output count only: $($arrOneShot.Count). Different: $(@($arrOneShot | Where-Object -Property SameOutputCount -NE -Value 'True').Count)."
    "- Example pipelines: $($arrExamples.Count). Different: $(@($arrExamples | Where-Object -Property Same -NE -Value 'True').Count)."
    foreach ($strLine in $arrTestLines) { "- $strLine" }
)
#endregion Method

#region Families
$arrGroups = @($arrFamilies | Group-Object -Property Family | ForEach-Object -Process {
        $hashtableRow = [ordered]@{ Family = $_.Name }
        foreach ($intSize in 1000, 10000, 100000, 500000) {
            $arrValues = [double[]]@($_.Group | Where-Object -Property Size -EQ -Value ([string]$intSize) | ForEach-Object -Process { [double]$_.Speedup })
            $objRange = $arrValues | Measure-Object -Minimum -Maximum
            $hashtableRow["M$intSize"] = Get-FuseMedian -Value $arrValues
            $hashtableRow["T$intSize"] = '{0}x ({1} to {2})' -f (& $scriptblockNumber (Get-FuseMedian -Value $arrValues)), (& $scriptblockNumber $objRange.Minimum), (& $scriptblockNumber $objRange.Maximum)
        }
        [pscustomobject]$hashtableRow
    } | Sort-Object -Property M100000 -Descending)
$hashtableBlocks['headline'] = @(
    '| Pipeline family | 1,000 objects | 10,000 objects | 100,000 objects | 500,000 objects |'
    '|---|---:|---:|---:|---:|'
    foreach ($objGroup in $arrGroups) {
        "| $($objGroup.Family) | $($objGroup.T1000) | $($objGroup.T10000) | $($objGroup.T100000) | $($objGroup.T500000) |"
    }
)
$arrAt100k = @($arrFamilies | Where-Object -Property Size -EQ -Value '100000' | Sort-Object -Property { [double]$_.Speedup })
$intFaster = @($arrAt100k | Where-Object -FilterScript { [double]$_.Speedup -gt 1.1 }).Count
$dblTypical = Get-FuseMedian -Value ([double[]]@($arrAt100k | ForEach-Object -Process { [double]$_.Speedup }))
$hashtableBlocks['families'] = @(
    "At 100,000 objects PSFuse is faster in $intFaster of $($arrAt100k.Count) pipelines. The median speedup of all pipelines is $(& $scriptblockNumber $dblTypical)x. The best pipeline is ``$($arrAt100k[-1].Case)`` ($(& $scriptblockNumber $arrAt100k[-1].Speedup)x: $(& $scriptblockNumber $arrAt100k[-1].StockMedianMs) ms to $(& $scriptblockNumber $arrAt100k[-1].FusedMedianMs) ms). The worst is ``$($arrAt100k[0].Case)`` ($(& $scriptblockNumber $arrAt100k[0].Speedup)x: $(& $scriptblockNumber $arrAt100k[0].StockMedianMs) ms to $(& $scriptblockNumber $arrAt100k[0].FusedMedianMs) ms)."
)
$scriptblockTally = {
    param ([int[]]$Size)
    $arrCells = @($arrFamilies | Where-Object -FilterScript { [int]$_.Size -in $Size })
    $intWins = @($arrCells | Where-Object -FilterScript { [double]$_.Speedup -gt 1.1 }).Count
    $intLosses = @($arrCells | Where-Object -FilterScript { [double]$_.Speedup -lt 0.9 }).Count
    $arrNames = @($arrCells | Where-Object -FilterScript { [double]$_.Speedup -lt 0.9 } | Select-Object -ExpandProperty Case -Unique)
    $strNames = if ($arrNames.Count -gt 0) { ($arrNames | ForEach-Object -Process { '`{0}`' -f $_ }) -join ', ' } else { 'none' }
    "| $($arrCells.Count) | $intWins | $($arrCells.Count - $intWins - $intLosses) | $intLosses | $strNames |"
}
$hashtableBlocks['wins'] = @(
    '| Input objects | Cells | Wins | Ties | Losses | Pipelines with a loss |'
    '|---:|---:|---:|---:|---:|---|'
    foreach ($intSize in 1, 10, 100, 1000, 10000, 100000, 500000, 1000000) {
        "| $($intSize.ToString('N0', $objCulture)) $(& $scriptblockTally $intSize)"
    }
)
#endregion Families

#region Scaling and early stop
$hashtableBlocks['scaling'] = @(
    '| Pipeline | Engine | 1,000 | 10,000 | 100,000 | 500,000 | 1,000,000 |'
    '|---|---|---:|---:|---:|---:|---:|'
    foreach ($strCase in 'filter+property', 'group-low', 'sort-1key', 'filter+first10') {
        foreach ($strEngine in 'Stock', 'Fused') {
            $arrTimes = foreach ($intSize in 1000, 10000, 100000, 500000, 1000000) {
                "$(& $scriptblockNumber (& $scriptblockCell $strCase $intSize)."${strEngine}MedianMs") ms"
            }
            "| ``$strCase`` | $strEngine | $($arrTimes -join ' | ') |"
        }
    }
)
#endregion Scaling and early stop

#region Break-even
$arrSizes = @($arrOneShot | ForEach-Object -Process { [int]$_.Size } | Sort-Object -Unique)
$hashtableBlocks['oneshot'] = @(
    "| Pipeline | $(($arrSizes | ForEach-Object -Process { $_.ToString('N0', $objCulture) }) -join ' | ') |"
    "|---|$('---:|' * $arrSizes.Count)"
    foreach ($objGroup in ($arrOneShot | Group-Object -Property Case)) {
        $arrCells = foreach ($intSize in $arrSizes) {
            $objCell = $objGroup.Group | Where-Object -FilterScript { [int]$_.Size -eq $intSize }
            "$(& $scriptblockNumber $objCell.Speedup)x ($(& $scriptblockNumber $objCell.StockMs) / $(& $scriptblockNumber $objCell.FusedWithLoadAndCompileMs) ms)"
        }
        "| ``$($objGroup.Name)`` | $($arrCells -join ' | ') |"
    }
)
$hashtableBlocks['breakeven'] = @(
    '| Pipeline | Objects, compile already paid | Objects, one run with a later compile | Runs on 1,000 objects | Runs on 10,000 objects | Runs on 100,000 objects |'
    '|---|---:|---:|---:|---:|---:|'
    foreach ($objRow in $arrBreakEven) {
        "| ``$($objRow.Case)`` | $(& $scriptblockCount $objRow.WarmObjects) | $(& $scriptblockCount $objRow.OneRunObjectsLaterCompile) | $(& $scriptblockCount $objRow.RunsAt1000) | $(& $scriptblockCount $objRow.RunsAt10000) | $(& $scriptblockCount $objRow.RunsAt100000) |"
    }
)
$arrAtOne = @($arrFamilies | Where-Object -Property Size -EQ -Value '1')
$arrOverhead = [double[]]@($arrAtOne | ForEach-Object -Process { ([double]$_.FusedMedianMs - [double]$_.StockMedianMs) * 1000 })
$objOverheadRange = $arrOverhead | Measure-Object -Minimum -Maximum
$hashtableBlocks['tiny'] = @(
    "With one input object and the compile already paid, the median difference between the engines is $(& $scriptblockNumber (Get-FuseMedian -Value $arrOverhead)) microseconds per call (range $(& $scriptblockNumber $objOverheadRange.Minimum) to $(& $scriptblockNumber $objOverheadRange.Maximum), positive means that PSFuse is slower)."
)
$scriptblockLimits = {
    param ([string]$Column)
    $arrValues = [double[]]@($arrBreakEven | Where-Object -FilterScript { $_.$Column -match '^\d+$' } | ForEach-Object -Process { [double]$_.$Column })
    $objRange = $arrValues | Measure-Object -Minimum -Maximum
    [pscustomobject]@{ Median = Get-FuseMedian -Value $arrValues; Minimum = $objRange.Minimum; Maximum = $objRange.Maximum; Count = $arrValues.Count }
}
#endregion Break-even

#region Compile
$objFirst = $arrCompile | ForEach-Object -Process { [double]$_.FirstCompileMs } | Measure-Object -Minimum -Maximum
$objLater = $arrCompile | ForEach-Object -Process { [double]$_.LaterCompileMs } | Measure-Object -Minimum -Maximum
$dblFirstMedian = Get-FuseMedian -Value $arrCompile.FirstCompileMs
$dblLaterMedian = Get-FuseMedian -Value $arrCompile.LaterCompileMs
$hashtableBlocks['compile'] = @(
    '| Cost | Median | Minimum | Maximum | How often |'
    '|---|---:|---:|---:|---|'
    "| Load ``Fuse.ps1`` | $(& $scriptblockNumber (Get-FuseMedian -Value $arrCompile.LoadMs)) ms | | | Once per process |"
    "| First compile | $(& $scriptblockNumber $dblFirstMedian) ms | $(& $scriptblockNumber $objFirst.Minimum) ms | $(& $scriptblockNumber $objFirst.Maximum) ms | Once per process |"
    "| Later compile | $(& $scriptblockNumber $dblLaterMedian) ms | $(& $scriptblockNumber $objLater.Minimum) ms | $(& $scriptblockNumber $objLater.Maximum) ms | Once per new pipeline text |"
    "| Cached lookup | $(& $scriptblockNumber (Get-FuseMedian -Value $arrCompile.CachedLookupMs)) ms | | | Each call |"
)
#endregion Compile

#region Selectivity, shapes, fallback, memory
$arrPercent = @($arrSelectivity | ForEach-Object -Process { [int]$_.Percent } | Sort-Object -Unique)
$hashtableBlocks['selectivity'] = @(
    "| Pipeline | $(($arrPercent | ForEach-Object -Process { "$_%" }) -join ' | ') |"
    "|---|$('---:|' * $arrPercent.Count)"
    foreach ($objGroup in ($arrSelectivity | Group-Object -Property Case)) {
        "| $($objGroup.Name) | $(($objGroup.Group | Sort-Object -Property { [int]$_.Percent } | ForEach-Object -Process { "$(& $scriptblockNumber $_.Speedup)x" }) -join ' | ') |"
    }
)
$hashtableBlocks['shapes'] = @(
    '| Input shape | Pipeline | Stock | PSFuse | Speedup |'
    '|---|---|---:|---:|---:|'
    foreach ($objRow in $arrShapes) {
        "| $($objRow.Shape) | $($objRow.Case) | $(& $scriptblockNumber $objRow.StockMedianMs) ms | $(& $scriptblockNumber $objRow.FusedMedianMs) ms | $(& $scriptblockNumber $objRow.Speedup)x |"
    }
)
$dblReject = Get-FuseMedian -Value $arrReject.RejectMs
$hashtableBlocks['fallback'] = @(
    "The first call with a pipeline that PSFuse rejects costs a median of $(& $scriptblockNumber $dblReject) ms extra for the parse. The rejection is cached."
    ''
    '| Pipeline | Kind | 100 objects | 10,000 objects | 100,000 objects |'
    '|---|---|---:|---:|---:|'
    foreach ($objGroup in ($arrFallback | Group-Object -Property Case)) {
        $arrRatios = $objGroup.Group | Sort-Object -Property { [int]$_.Size } | ForEach-Object -Process { "$(& $scriptblockNumber ([double]$_.FusedMedianMs / [double]$_.StockMedianMs))x" }
        "| $($objGroup.Name) | $(if ($objGroup.Group[0].Kind -eq 'Bail') { 'stops at run time' } else { 'rejected before the run' }) | $($arrRatios -join ' | ') |"
    }
)
$hashtableBlocks['memory'] = @(
    '| Pipeline | Stock, allocated | PSFuse, allocated | Stock, peak working set | PSFuse, peak working set |'
    '|---|---:|---:|---:|---:|'
    foreach ($objGroup in ($arrMemory | Group-Object -Property Case)) {
        $objStock = $objGroup.Group | Where-Object -Property Engine -EQ -Value 'stock'
        $objFused = $objGroup.Group | Where-Object -Property Engine -EQ -Value 'fused'
        "| ``$($objGroup.Name)`` | $(& $scriptblockNumber $objStock.AllocatedMB) MB | $(& $scriptblockNumber $objFused.AllocatedMB) MB | $(& $scriptblockNumber $objStock.PeakAfterMB) MB | $(& $scriptblockNumber $objFused.PeakAfterMB) MB |"
    }
)
#endregion Selectivity, shapes, fallback, memory

#region Hypotheses
$scriptblockRange = {
    param ([double[]]$Value, [double]$Low, [double]$High, [string]$Suffix)
    $objRange = $Value | Measure-Object -Minimum -Maximum
    $intInside = @($Value | Where-Object -FilterScript { $_ -ge $Low -and $_ -le $High }).Count
    $strVerdict = if ($intInside -eq $Value.Count) { 'Confirmed' } elseif ($intInside * 2 -ge $Value.Count) { 'Partly confirmed' } else { 'Refuted' }
    "$(& $scriptblockNumber $objRange.Minimum)$Suffix to $(& $scriptblockNumber $objRange.Maximum)$Suffix, median $(& $scriptblockNumber (Get-FuseMedian -Value $Value))$Suffix; $intInside of $($Value.Count) values in the range | $strVerdict |"
}
$arrLarge = @($arrFamilies | Where-Object -FilterScript { [int]$_.Size -in 100000, 500000 })
$arrMainFamilies = @('Filter', 'Filter + project', 'Project', 'String match', 'String build', 'Group', 'Measure')
$arrMain = [double[]]@($arrLarge | Where-Object -Property Family -In -Value $arrMainFamilies | ForEach-Object -Process { [double]$_.Speedup })
$arrSort = [double[]]@($arrLarge | Where-Object -Property Family -EQ -Value 'Sort' | ForEach-Object -Process { [double]$_.Speedup })
$arrEarly = [double[]]@($arrFamilies | Where-Object -FilterScript { $_.Case -eq 'filter+first10' -and [int]$_.Size -ge 100000 } | ForEach-Object -Process { [double]$_.FusedMedianMs - [double]$_.StockMedianMs })
$arrBail = [double[]]@($arrFallback | Where-Object -Property Kind -EQ -Value 'Bail' | ForEach-Object -Process { [double]$_.FusedMedianMs / [double]$_.StockMedianMs })
$hashtableBlocks['hypotheses'] = @(
    '| Hypothesis | Measured | Verdict |'
    '|---|---|---|'
    "| Filter, project, string, group and measure pipelines are 6x to 32x faster at 100,000 and 500,000 objects | $(& $scriptblockRange $arrMain 6 32 'x')"
    "| Sort pipelines are 3x to 4x faster at 100,000 and 500,000 objects | $(& $scriptblockRange $arrSort 3 4 'x')"
    "| ``filter+first10`` is 1 ms to 10 ms slower at 100,000 objects and more | $(& $scriptblockRange $arrEarly 1 10 ' ms')"
    "| The first compile takes 40 ms to 480 ms | $(& $scriptblockRange ([double[]]$arrCompile.FirstCompileMs) 40 480 ' ms')"
    "| A stop at run time costs at most 2x the stock time | $(& $scriptblockRange $arrBail 0 2 'x')"
)
#endregion Hypotheses

#region Use cases
$objLaterLimit = & $scriptblockLimits 'OneRunObjectsLaterCompile'
$objFirstLimit = & $scriptblockLimits 'OneRunObjectsFirstCompile'
$objRunsLimit = & $scriptblockLimits 'RunsAt10000'
$objRunsSmall = & $scriptblockLimits 'RunsAt1000'
$hashtableBlocks['thresholds'] = @(
    '| Situation | Break-even, median of the pipelines | Range |'
    '|---|---:|---:|'
    "| One run in a new process, first compile included | $(& $scriptblockNumber $objFirstLimit.Median) objects | $(& $scriptblockNumber $objFirstLimit.Minimum) to $(& $scriptblockNumber $objFirstLimit.Maximum) |"
    "| One run of a new pipeline in a process that already compiled one | $(& $scriptblockNumber $objLaterLimit.Median) objects | $(& $scriptblockNumber $objLaterLimit.Minimum) to $(& $scriptblockNumber $objLaterLimit.Maximum) |"
    "| Repeated runs of one pipeline on 10,000 objects | $(& $scriptblockNumber $objRunsLimit.Median) runs | $(& $scriptblockNumber $objRunsLimit.Minimum) to $(& $scriptblockNumber $objRunsLimit.Maximum) |"
    "| Repeated runs of one pipeline on 1,000 objects | $(& $scriptblockNumber $objRunsSmall.Median) runs | $(& $scriptblockNumber $objRunsSmall.Minimum) to $(& $scriptblockNumber $objRunsSmall.Maximum) |"
    ''
    "$($arrBreakEven.Count) pipelines were measured. The rows use the ones that reach break-even: $($objFirstLimit.Count), $($objLaterLimit.Count), $($objRunsLimit.Count) and $($objRunsSmall.Count) pipelines, in row order."
)
foreach ($objGroup in ($arrExamples | Group-Object -Property Example)) {
    $strLetter = $objGroup.Name.Substring(0, 1).ToLowerInvariant()
    $boolLoad = [double]$objGroup.Group[0].LoadMs -gt 0
    $hashtableBlocks["example-$strLetter"] = @(
        "| Pipeline | Objects | Stock | PSFuse | Speedup | Compile | Engine |$(if ($boolLoad) { ' Load the data |' })"
        "|---|---:|---:|---:|---:|---:|---|$(if ($boolLoad) { '---:|' })"
        foreach ($objRow in $objGroup.Group) {
            $strCompile = if ([double]$objRow.CompileMs -gt 0) { "$(& $scriptblockNumber $objRow.CompileMs) ms" } elseif ($strLetter -eq 'e') { 'in the time' } else { 'none' }
            "| $($objRow.Step) | $(& $scriptblockCount $objRow.Size) | $(& $scriptblockNumber $objRow.StockMs) ms | $(& $scriptblockNumber $objRow.FusedMs) ms | $(& $scriptblockNumber $objRow.Speedup)x | $strCompile | $($objRow.Engine) |$(if ($boolLoad) { " $(& $scriptblockNumber $objRow.LoadMs) ms |" })"
        }
    )
}
#endregion Use cases

foreach ($strFile in 'README.md', 'USE-CASES.md') {
    $strPath = [System.IO.Path]::GetFullPath((Join-Path -Path $PSScriptRoot -ChildPath "../$strFile"))
    $strText = [System.IO.File]::ReadAllText($strPath) -replace "`r`n", "`n"
    foreach ($objMatch in @([regex]::Matches($strText, '(?s)<!-- BEGIN:([\w-]+) -->\n.*?<!-- END:\1 -->'))) {
        $strName = $objMatch.Groups[1].Value
        if (-not $hashtableBlocks.ContainsKey($strName)) {
            throw ("{0} has the unknown block {1}" -f $strFile, $strName)
        }
        $strBlock = "<!-- BEGIN:$strName -->`n$($hashtableBlocks[$strName] -join "`n")`n<!-- END:$strName -->"
        $strText = $strText.Replace($objMatch.Value, $strBlock)
    }
    [System.IO.File]::WriteAllText($strPath, $strText, [System.Text.UTF8Encoding]::new($false))
    Write-Host ("Updated {0}" -f $strFile)
}
