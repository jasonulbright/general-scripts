# PSFuse source

`Fuse.ps1` combines a PowerShell pipeline without side effects into one compiled C# loop. It runs all other pipelines on the stock engine. It is a prototype.

```powershell
. .\Fuse.ps1
$min = 40
Invoke-Fused -InputObject $data -Verbose -Pipeline 'Where-Object { $_.Age -gt $min } | ForEach-Object { "$($_.Name):$($_.Id)" }'
Get-FusedSource 'Where-Object { $_.Age -gt 40 } | ForEach-Object { $_.Id }'   # shows the generated C#
```

| Function | Purpose |
|---|---|
| `Invoke-Fused` | Runs a pipeline text on an input array. `-Variables @{}` passes values, `-ForceStock` uses the stock engine, `-Verbose` shows which engine ran. |
| `Get-FusedPlan` | Compiles a pipeline text and puts the result in the cache of the process. |
| `Get-FusedSource` | Returns the generated C# for a pipeline text. |

The tests are in [../test](../test/README.md). The benchmarks are in [../bench](../bench/README.md).

## What it can fuse

- Stages: `Where-Object`, `ForEach-Object`, `Select-Object` (`-First`, `-Skip`, `-Property`, `-ExpandProperty`), `Sort-Object` (property names, `-Descending`), `Group-Object` (property names, `-NoElement`), `Measure-Object` (one property name, `-Sum`, `-Average`, `-Maximum`, `-Minimum`).
- Expressions: `$_`, properties, literals, caller variables, `( )`, `$( )`, comparison operators, logic operators, arithmetic operators, some string methods, and double-quoted strings with interpolation.

## When it uses the stock engine

Before the run, for a pipeline text that it does not support:

- Other commands, casts, scriptblocks with more than one statement, here-strings.
- `Group-Object { scriptblock }`, `-CaseSensitive`, `-AsHashTable`, `-AsString`, `Sort-Object -Unique`.
- `Measure-Object -Line`, `-Word`, `-Character`, `-StandardDeviation`, or more than one property.
- A switch with a value, for example `-Descending:$false`.

During the run, for a value that it does not support. It then discards the fused output and runs the full pipeline again on the stock engine:

- Null, mixed-type or non-primitive group keys.
- Null items or non-numeric values in `Measure-Object`, and `-Sum` on empty input. A CSV column is text, so `-Sum` on it is in this group.
- A missing or null property in `-ExpandProperty`.
- `.Count`, `.Length` and other members that the engine adds to scalars, null or dictionaries.
- Arrays or `$_` of an unsupported type in a string, array results from `ForEach-Object`, division by zero.

Because of the second run, use PSFuse only for pipelines without side effects.

## Differences from the stock engine

- `Group-Object` returns a `PSObject` with the type name `Microsoft.PowerShell.Commands.GroupInfo` (or `GroupInfoNoElement`) and the same `Values`, `Count`, `Group` and `Name` properties. `.GetType()` returns `PSCustomObject`, not `GroupInfo`. `Measure-Object` returns the real `GenericMeasureInfo`.
- Stock `Group-Object` returns its groups sorted by key, without case. PSFuse does the same. `Name` keeps the casing of the first object.
- Stock `Sort-Object` has no guaranteed order for equal keys. PSFuse gave the same order in all tests, but this is not guaranteed.
- Stock `Select-Object -First` and `-Skip` add a `Selected.*` type name to each input object that they pass on. This changes the input. PSFuse does not do this.

## Known limits

- The compile cost occurs once per pipeline text in each process. There is no disk cache. Each process writes the shared runtime to one DLL in `%TEMP%\psfuse`. A later run deletes the DLLs of finished processes.
- `Select-Object -First` with a small number on a large array is slower than stock. Stock stops early, but PSFuse first receives the full array.
- PSFuse fuses only in PowerShell 7. In Windows PowerShell 5.1 every pipeline runs on the stock engine with the reason `needs PowerShell 7`, and the 89 tests pass with the same output as stock.
