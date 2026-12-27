# Shared functions of the PSFuse benchmark. Dot-source this file. It needs PowerShell 7.

. (Join-Path -Path $PSScriptRoot -ChildPath '../src/Fuse.ps1')

$script:strCompareSource = @'
using System;
using System.Collections;
using System.Collections.Generic;
using System.Management.Automation;

namespace FuseBench {
  // Strict structural comparison for outputs that are too large for a JSON comparison.
  // It accepts a pair only when type name, value and property names (case-sensitive) agree.
  public static class Output {
    static object Base(object o) {
      var p = o as PSObject;
      return p == null || p.BaseObject is PSCustomObject ? o : p.BaseObject;
    }
    static string TypeName(object o) { return PSObject.AsPSObject(o).TypeNames[0]; }

    static bool SameValue(object a, object b, int depth) {
      if (a == null || b == null) return a == null && b == null;
      if (ReferenceEquals(a, b)) return true;
      object x = Base(a), y = Base(b);
      if (ReferenceEquals(x, y)) return TypeName(a) == TypeName(b);
      if (x is string s) return y is string t && string.Equals(s, t, StringComparison.Ordinal);
      if (x.GetType().IsPrimitive || x is decimal || x is DateTime) return x.GetType() == y.GetType() && x.Equals(y);
      if (depth > 4 || TypeName(a) != TypeName(b)) return false;
      if (x is IEnumerable ex && !(x is IDictionary)) {
        if (!(y is IEnumerable ey)) return false;
        IEnumerator i = ex.GetEnumerator(), j = ey.GetEnumerator();
        while (true) {
          bool m = i.MoveNext(), n = j.MoveNext();
          if (m != n) return false;
          if (!m) return true;
          if (!SameValue(i.Current, j.Current, depth + 1)) return false;
        }
      }
      var left = new Dictionary<string, object>(StringComparer.Ordinal);
      foreach (var p in PSObject.AsPSObject(a).Properties) left[p.Name] = p.Value;
      int count = 0;
      foreach (var p in PSObject.AsPSObject(b).Properties) {
        count++;
        if (!left.TryGetValue(p.Name, out object v) || !SameValue(v, p.Value, depth + 1)) return false;
      }
      return count == left.Count && count > 0;
    }

    public static int FirstDifference(object[] a, object[] b) {
      int n = Math.Min(a.Length, b.Length);
      for (int i = 0; i < n; i++) if (!SameValue(a[i], b[i], 0)) return i;
      return a.Length == b.Length ? -1 : n;
    }

    // Stock "Select-Object -First/-Skip" adds a "Selected.*" type name to each input object that it passes on.
    public static void ResetSelected(object[] items) {
      foreach (object o in items) {
        var p = o as PSObject;
        if (p == null) continue;
        while (p.TypeNames.Count > 1 && p.TypeNames[0].StartsWith("Selected.", StringComparison.Ordinal)) p.TypeNames.RemoveAt(0);
      }
    }
  }
}
'@


function Initialize-FuseBenchComparer {
    # .SYNOPSIS
    # Compiles the output comparer.
    #
    # .DESCRIPTION
    # Compiles the C# comparer once per process. Do not call it in a process that measures the first compile of
    # PSFuse, because it warms up the C# compiler.
    #
    # .EXAMPLE
    # Initialize-FuseBenchComparer
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # None.
    #
    # .NOTES
    # Private helper of the PSFuse benchmark. It is not a public API and can change without notice.
    #
    # Version: 1.0.20261226.0
    [CmdletBinding()]
    [OutputType([void])]
    param ()

    if (-not ('FuseBench.Output' -as [type])) {
        Add-Type -TypeDefinition $script:strCompareSource -Language CSharp
    }
}


function New-FuseBenchData {
    # .SYNOPSIS
    # Creates deterministic synthetic input.
    #
    # .DESCRIPTION
    # Returns an object array of the requested shape. The values depend only on the index, so each run has the same
    # input. The shapes fileinfo and process repeat references to a snapshot of real .NET objects.
    #
    # .PARAMETER Size
    # The number of objects.
    #
    # .PARAMETER Shape
    # The shape of the objects: object, wide, hashtable, int, double, string, fileinfo, process or bail.
    #
    # .EXAMPLE
    # $arrData = New-FuseBenchData -Size 1000 -Shape 'object'
    #
    # # $arrData.Count = 1000
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [object[]] The input array, as one object.
    #
    # .NOTES
    # Private helper of the PSFuse benchmark. It is not a public API and can change without notice.
    #
    # Version: 1.0.20261226.0
    [CmdletBinding()]
    [OutputType([object[]])]
    param (
        [Parameter(Mandatory = $true)]
        [ValidateRange(1, 10000000)]
        [int]$Size,

        [ValidateSet('object', 'wide', 'hashtable', 'int', 'double', 'string', 'fileinfo', 'process', 'bail')]
        [string]$Shape = 'object'
    )

    $arrDepartments = @('eng', 'ops', 'hr', 'fin')
    $arrData = [object[]]::new($Size)
    switch ($Shape) {
        'object' {
            for ($intIndex = 1; $intIndex -le $Size; $intIndex++) {
                $arrData[$intIndex - 1] = [pscustomobject]@{
                    Id = $intIndex
                    Name = "user$($intIndex % 17)"
                    Age = 18 + ($intIndex * 7 % 50)
                    Score = ($intIndex * 3.5) % 100
                    Dept = $arrDepartments[$intIndex % 4]
                    Site = "site0$($intIndex % 9)"
                    Rand = ($intIndex * 37 + 13) % 100
                    User = "u$(($intIndex * 7919L) % 20000)"
                    Note = "  note $($intIndex % 1000) "
                }
            }
        }
        'wide' {
            for ($intIndex = 1; $intIndex -le $Size; $intIndex++) {
                $hashtableRow = [ordered]@{}
                for ($intColumn = 0; $intColumn -lt 40; $intColumn++) {
                    $hashtableRow["P$intColumn"] = $intIndex + $intColumn
                }
                $hashtableRow['P37'] = $arrDepartments[$intIndex % 4]
                $hashtableRow['P38'] = 18 + ($intIndex * 7 % 50)
                $arrData[$intIndex - 1] = [pscustomobject]$hashtableRow
            }
        }
        'hashtable' {
            for ($intIndex = 1; $intIndex -le $Size; $intIndex++) {
                $arrData[$intIndex - 1] = @{
                    Id = $intIndex
                    Name = "user$($intIndex % 17)"
                    Age = 18 + ($intIndex * 7 % 50)
                    Score = ($intIndex * 3.5) % 100
                    Dept = $arrDepartments[$intIndex % 4]
                }
            }
        }
        'int' {
            for ($intIndex = 1; $intIndex -le $Size; $intIndex++) {
                $arrData[$intIndex - 1] = $intIndex
            }
        }
        'double' {
            for ($intIndex = 1; $intIndex -le $Size; $intIndex++) {
                $arrData[$intIndex - 1] = ($intIndex * 3.7) % 100
            }
        }
        'string' {
            $arrLevels = @('INFO', 'WARN', 'ERROR', 'INFO', 'DEBUG')
            for ($intIndex = 1; $intIndex -le $Size; $intIndex++) {
                $arrData[$intIndex - 1] = "line $intIndex $($arrLevels[$intIndex % 5]) code=$(200 + $intIndex % 7 * 50) done"
            }
        }
        'fileinfo' {
            $arrSnapshot = @(Get-ChildItem -LiteralPath ([Environment]::SystemDirectory) -Filter '*.dll' -File)
            for ($intIndex = 0; $intIndex -lt $Size; $intIndex++) {
                $arrData[$intIndex] = $arrSnapshot[$intIndex % $arrSnapshot.Count]
            }
        }
        'process' {
            $arrSnapshot = @(Get-Process)
            for ($intIndex = 0; $intIndex -lt $Size; $intIndex++) {
                $arrData[$intIndex] = $arrSnapshot[$intIndex % $arrSnapshot.Count]
            }
        }
        'bail' {
            # A decimal value is valid for the stock engine and unsupported by the fused arithmetic.
            for ($intIndex = 1; $intIndex -le $Size; $intIndex++) {
                $arrData[$intIndex - 1] = [pscustomobject]@{
                    Id = $intIndex
                    Name = "user$($intIndex % 17)"
                    Dept = $arrDepartments[$intIndex % 4]
                    Age = 18 + ($intIndex * 7 % 50)
                    First = $(if ($intIndex -eq 1) { 1.5d } else { $intIndex })
                    Last = $(if ($intIndex -eq $Size) { 1.5d } else { $intIndex })
                }
            }
        }
    }
    return , $arrData
}


function Get-FuseMedian {
    # .SYNOPSIS
    # Returns a percentile of a list of numbers.
    #
    # .DESCRIPTION
    # Sorts the values and interpolates linearly between neighbors. The default percentile is the median.
    #
    # .PARAMETER Value
    # The numbers.
    #
    # .PARAMETER Percentile
    # The percentile, 0 to 100.
    #
    # .EXAMPLE
    # Get-FuseMedian -Value 3, 1, 2
    #
    # # 2
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [double] The percentile.
    #
    # .NOTES
    # Private helper of the PSFuse benchmark. It is not a public API and can change without notice.
    #
    # Version: 1.0.20261226.0
    [CmdletBinding()]
    [OutputType([double])]
    param (
        [Parameter(Mandatory = $true)]
        [double[]]$Value,

        [ValidateRange(0, 100)]
        [double]$Percentile = 50
    )

    $arrSorted = [double[]]$Value.Clone()
    [Array]::Sort($arrSorted)
    $dblPosition = ($arrSorted.Length - 1) * $Percentile / 100
    $intLower = [int][Math]::Floor($dblPosition)
    $intUpper = [int][Math]::Ceiling($dblPosition)
    return $arrSorted[$intLower] + ($arrSorted[$intUpper] - $arrSorted[$intLower]) * ($dblPosition - $intLower)
}


function ConvertTo-FuseNormalText {
    # .SYNOPSIS
    # Converts pipeline output to comparable text.
    #
    # .DESCRIPTION
    # Uses the comparison of Test-Fuse.ps1: one line of compressed JSON plus the first PowerShell type name per item.
    #
    # .PARAMETER InputObject
    # The pipeline output.
    #
    # .EXAMPLE
    # ConvertTo-FuseNormalText -InputObject @(1)
    #
    # # 1|System.Int32
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] The text.
    #
    # .NOTES
    # Private helper of the PSFuse benchmark. It is not a public API and can change without notice.
    #
    # Version: 1.0.20261226.0
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]]$InputObject
    )

    $arrLines = foreach ($objItem in $InputObject) {
        if ($null -eq $objItem) {
            '<null>'
        } else {
            ($objItem | ConvertTo-Json -Compress -Depth 4 -WarningAction SilentlyContinue) + '|' + $objItem.psobject.TypeNames[0]
        }
    }
    return ($arrLines -join "`n")
}


function Test-FuseOutput {
    # .SYNOPSIS
    # Compares the output of the two engines.
    #
    # .DESCRIPTION
    # Uses the strict structural comparer. For inputs up to 1000 objects it also uses the JSON comparison of
    # Test-Fuse.ps1, and both must agree.
    #
    # .PARAMETER Stock
    # The output of the stock engine.
    #
    # .PARAMETER Fused
    # The output of Invoke-Fused.
    #
    # .PARAMETER InputSize
    # The number of input objects.
    #
    # .EXAMPLE
    # Test-FuseOutput -Stock $arrStock -Fused $arrFused -InputSize 1000
    #
    # # $true
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [bool] $true when the outputs are the same, otherwise $false.
    #
    # .NOTES
    # Private helper of the PSFuse benchmark. It is not a public API and can change without notice.
    #
    # Version: 1.0.20261226.0
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]]$Stock,

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]]$Fused,

        [int]$InputSize
    )

    Initialize-FuseBenchComparer
    $boolSame = [FuseBench.Output]::FirstDifference($Stock, $Fused) -eq -1
    if ($boolSame -and $InputSize -le 1000) {
        $boolSame = (ConvertTo-FuseNormalText -InputObject $Stock) -ceq (ConvertTo-FuseNormalText -InputObject $Fused)
    }
    return $boolSame
}


function Measure-FusePair {
    # .SYNOPSIS
    # Times one pipeline on the stock engine and through Invoke-Fused.
    #
    # .DESCRIPTION
    # Runs one untimed warm-up of each engine and compares the outputs. Then it runs both engines once per
    # repetition, in random order. The stock engine runs the same pipeline text natively in a scriptblock. Each
    # timed run keeps its output in a variable. The compile of PSFuse is not in the timed runs.
    #
    # .PARAMETER Pipeline
    # The pipeline text.
    #
    # .PARAMETER InputObject
    # The input array.
    #
    # .PARAMETER StockInputObject
    # A second array with equal values for the stock engine. Use it when the pipeline changes the type names of its
    # input objects: the changed objects make the garbage collector slower for each later run in the process.
    #
    # .PARAMETER Repetition
    # The number of timed runs of each engine.
    #
    # .PARAMETER Label
    # Columns to add in front of each row.
    #
    # .PARAMETER Random
    # The random number generator that sets the order of the engines.
    #
    # .PARAMETER ExpectFallback
    # Set this when the pipeline cannot fuse and the cost of the fallback is the subject.
    #
    # .EXAMPLE
    # Measure-FusePair -Pipeline 'Where-Object { $_.Age -gt 40 }' -InputObject $arrData -Repetition 5 -Label @{ Case = 'a' }
    #
    # # Ten rows: five for the engine 'stock' and five for the engine 'fused'
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] One row per timed run with Engine, Run, Order, Ms, IsFused, Same and OutputCount.
    #
    # .NOTES
    # Private helper of the PSFuse benchmark. It is not a public API and can change without notice.
    #
    # Version: 1.0.20261226.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Pipeline,

        [Parameter(Mandatory = $true)]
        [object[]]$InputObject,

        [object[]]$StockInputObject = $InputObject,

        [ValidateRange(1, 1000)]
        [int]$Repetition = 5,

        [System.Collections.IDictionary]$Label = @{},

        [System.Random]$Random = [System.Random]::new(20261226),

        [switch]$ExpectFallback
    )

    $hashtableVariables = @{ min = 40; dept = 'eng' }
    $objStockBlock = [scriptblock]::Create('param($data, $min, $dept) $data | ' + $Pipeline)
    $boolResetOutput = $Pipeline -match '-(First|Skip)\b' -and $Pipeline -notmatch 'Select-Object[^|]*-(Property|ExpandProperty)'
    Initialize-FuseBenchComparer

    $objWatch = [System.Diagnostics.Stopwatch]::StartNew()
    $hashtablePlan = Get-FusedPlan $Pipeline
    $boolFused = $null -ne $hashtablePlan.Type
    if (-not $boolFused -and -not $ExpectFallback) {
        throw ("Pipeline did not fuse ({0}): {1}" -f $hashtablePlan.Reason, $Pipeline)
    }

    $arrStock = @(& $objStockBlock $StockInputObject 40 'eng')
    if ($boolResetOutput) {
        [FuseBench.Output]::ResetSelected($arrStock)
    }
    $arrMixed = @(Invoke-Fused -InputObject $InputObject -Pipeline $Pipeline -Variables $hashtableVariables -Verbose 4>&1)
    $strVerbose = ''
    $arrFused = @(foreach ($objItem in $arrMixed) {
            if ($objItem -is [System.Management.Automation.VerboseRecord]) {
                $strVerbose = $objItem.Message
            } else {
                $objItem
            }
        })
    $arrMixed = $null
    # A fallback result has the same side effect of the stock engine.
    if ($boolResetOutput) {
        [FuseBench.Output]::ResetSelected($arrFused)
    }
    if (-not $ExpectFallback -and $strVerbose -ne 'fused: compiled loop') {
        throw ("Pipeline fell back at run time ({0}): {1}" -f $strVerbose, $Pipeline)
    }
    $boolSame = Test-FuseOutput -Stock $arrStock -Fused $arrFused -InputSize $InputObject.Length
    $intOutputCount = $arrStock.Count
    $arrStock = $null
    $arrFused = $null
    # A second warm-up of the fused path, without the verbose stream.
    $null = Invoke-Fused -InputObject $InputObject -Pipeline $Pipeline -Variables $hashtableVariables

    $boolCollect = $InputObject.Length -ge 1000
    [GC]::Collect()
    for ($intRun = 1; $intRun -le $Repetition; $intRun++) {
        $arrOrder = if ($Random.Next(2) -eq 0) { @('stock', 'fused') } else { @('fused', 'stock') }
        for ($intOrder = 0; $intOrder -lt 2; $intOrder++) {
            $objOutput = $null
            if ($boolCollect) {
                [GC]::Collect()
                [GC]::WaitForPendingFinalizers()
            }
            if ($arrOrder[$intOrder] -eq 'stock') {
                $objWatch.Restart()
                $objOutput = & $objStockBlock $StockInputObject 40 'eng'
                $objWatch.Stop()
                if ($boolResetOutput -and $null -ne $objOutput) {
                    [FuseBench.Output]::ResetSelected(@($objOutput))
                }
            } else {
                $objWatch.Restart()
                $objOutput = Invoke-Fused -InputObject $InputObject -Pipeline $Pipeline -Variables $hashtableVariables
                $objWatch.Stop()
            }
            $hashtableRow = [ordered]@{}
            foreach ($strKey in $Label.Keys) {
                $hashtableRow[$strKey] = $Label[$strKey]
            }
            $hashtableRow['Size'] = $InputObject.Length
            $hashtableRow['Engine'] = $arrOrder[$intOrder]
            $hashtableRow['Run'] = $intRun
            $hashtableRow['Order'] = $intOrder + 1
            $hashtableRow['Ms'] = [Math]::Round($objWatch.Elapsed.TotalMilliseconds, 4)
            $hashtableRow['IsFused'] = $boolFused
            $hashtableRow['Same'] = $boolSame
            $hashtableRow['OutputCount'] = $intOutputCount
            [pscustomobject]$hashtableRow
        }
    }
}


function Get-FuseSummary {
    # .SYNOPSIS
    # Reduces timed runs to one row per benchmark cell.
    #
    # .DESCRIPTION
    # Groups the rows of Measure-FusePair by the given columns and returns the median, the minimum, the maximum and
    # the quartiles of each engine. Speedup is the stock median divided by the fused median.
    #
    # .PARAMETER Row
    # The rows.
    #
    # .PARAMETER Key
    # The columns that identify a cell.
    #
    # .EXAMPLE
    # Get-FuseSummary -Row $arrRows -Key 'Case', 'Size'
    #
    # # One row per cell. A Speedup above 1 means that the fused run is faster.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] One row per cell.
    #
    # .NOTES
    # Private helper of the PSFuse benchmark. It is not a public API and can change without notice.
    #
    # Version: 1.0.20261226.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [object[]]$Row,

        [Parameter(Mandatory = $true)]
        [string[]]$Key
    )

    $hashtableCells = [ordered]@{}
    foreach ($objRow in $Row) {
        $strCell = ($Key | ForEach-Object -Process { [string]$objRow.$_ }) -join '|'
        if (-not $hashtableCells.Contains($strCell)) {
            $hashtableCells[$strCell] = [System.Collections.Generic.List[pscustomobject]]::new()
        }
        $hashtableCells[$strCell].Add($objRow)
    }
    foreach ($listCell in $hashtableCells.Values) {
        $arrStock = [double[]]@(foreach ($objRow in $listCell) { if ($objRow.Engine -eq 'stock') { [double]$objRow.Ms } })
        $arrFused = [double[]]@(foreach ($objRow in $listCell) { if ($objRow.Engine -eq 'fused') { [double]$objRow.Ms } })
        $hashtableRow = [ordered]@{}
        foreach ($strKey in $Key) {
            $hashtableRow[$strKey] = $listCell[0].$strKey
        }
        $dblStock = Get-FuseMedian -Value $arrStock
        $dblFused = Get-FuseMedian -Value $arrFused
        $hashtableRow['Runs'] = $arrStock.Length
        $hashtableRow['StockMedianMs'] = [Math]::Round($dblStock, 4)
        $hashtableRow['StockMinMs'] = [Math]::Round((Get-FuseMedian -Value $arrStock -Percentile 0), 4)
        $hashtableRow['StockP25Ms'] = [Math]::Round((Get-FuseMedian -Value $arrStock -Percentile 25), 4)
        $hashtableRow['StockP75Ms'] = [Math]::Round((Get-FuseMedian -Value $arrStock -Percentile 75), 4)
        $hashtableRow['StockMaxMs'] = [Math]::Round((Get-FuseMedian -Value $arrStock -Percentile 100), 4)
        $hashtableRow['FusedMedianMs'] = [Math]::Round($dblFused, 4)
        $hashtableRow['FusedMinMs'] = [Math]::Round((Get-FuseMedian -Value $arrFused -Percentile 0), 4)
        $hashtableRow['FusedP25Ms'] = [Math]::Round((Get-FuseMedian -Value $arrFused -Percentile 25), 4)
        $hashtableRow['FusedP75Ms'] = [Math]::Round((Get-FuseMedian -Value $arrFused -Percentile 75), 4)
        $hashtableRow['FusedMaxMs'] = [Math]::Round((Get-FuseMedian -Value $arrFused -Percentile 100), 4)
        $hashtableRow['Speedup'] = [Math]::Round($dblStock / $dblFused, 3)
        $hashtableRow['Same'] = $listCell[0].Same
        $hashtableRow['OutputCount'] = $listCell[0].OutputCount
        [pscustomobject]$hashtableRow
    }
}
