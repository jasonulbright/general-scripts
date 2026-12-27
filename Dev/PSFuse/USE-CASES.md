# Where to use PSFuse

**Short answer:** Use PSFuse for a pipeline that processes a large array in memory, has no side effects, and runs on much data or many times. In all other cases, use the normal pipeline. PSFuse is a prototype: compare its output with the stock engine before you trust it.

The values come from the scripts in [examples](examples/README.md), on synthetic data. [README.md](README.md) describes the computer and the method.

## Decision guide

Ask these questions in this order. Stop at the first "no".

1. Is all the data already in memory?
2. Does the pipeline only read data? It must not write files, change objects or start actions.
3. Does it use only filter, project, sort, group, measure and string stages that PSFuse supports?
4. Is the input above the break-even point below, or does the same pipeline run many times?
5. Is this pipeline a large part of the run time of the script? Measure it first.

If all answers are "yes", try PSFuse and measure again.

| Use PSFuse | Do not use PSFuse |
|---|---|
| Large collections in memory | Small inputs |
| Pipelines without side effects | Scriptblocks that write, change or start something |
| The same pipeline many times, for example in a loop | One short run |
| Reports: filter, group, sort, count, build text | Work that waits for WMI, a remote device, a disk or a network |
| Supported stages and expressions | Casts, other commands, scriptblocks with more than one statement |
| | `Select-Object -First` on a very large array |
| | Code that needs the exact `GroupInfo` type from `.GetType()` |

## Break-even points

<!-- BEGIN:thresholds -->
| Situation | Break-even, median of the pipelines | Range |
|---|---:|---:|
| One run in a new process, first compile included | 152,226 objects | 77,653 to 364,763 |
| One run of a new pipeline in a process that already compiled one | 33,528 objects | 8,624 to 149,834 |
| Repeated runs of one pipeline on 10,000 objects | 15.0 runs | 6.00 to 4,519 |
| Repeated runs of one pipeline on 1,000 objects | 258 runs | 107 to 1,989 |

40 pipelines were measured. The rows use the ones that reach break-even: 37, 38, 39 and 37 pipelines, in row order.
<!-- END:thresholds -->

These values are calculated from the measured medians and compile times. The measured one-run values are in [README.md](README.md#one-run-in-a-new-process). Your data and your computer give different values.

## Where it goes in a workflow

A typical report script has three parts:

1. **Get the data:** CSV file, database, inventory system or log. PSFuse does not help here.
2. **Process the data in memory:** filter, group, sort, count and build lines. Use PSFuse here.
3. **Write the result:** file, mail or web page. PSFuse does not help here.

Compare part 2 with parts 1 and 3 before you change a script. If part 2 is a small part of the total time, the gain is small.

In the tables below, the times are medians for one call after the compile. Each pipeline of A to D has its own process and its own data. "Compile" is a cost that occurs once per pipeline in each process. "Load the data" is the time to get or make the input.

## Example A: analyze a large CSV export

A scheduled script reads a web server export with `Import-Csv`. It counts the errors for each server and lists the missing pages.

Script: [examples/Measure-CsvExport.ps1](examples/Measure-CsvExport.ps1)

<!-- BEGIN:example-a -->
| Pipeline | Objects | Stock | PSFuse | Speedup | Compile | Engine | Load the data |
|---|---:|---:|---:|---:|---:|---|---:|
| errors by server | 500,000 | 882 ms | 165 ms | 5.35x | 509 ms | fused | 1,803 ms |
| top 10 missing pages | 500,000 | 746 ms | 69.4 ms | 10.8x | 357 ms | fused | 1,797 ms |
| sum of a string column | 500,000 | 1,061 ms | 1,152 ms | 0.92x | 366 ms | fallback | 1,801 ms |
| sum after [int] conversion | 500,000 | 923 ms | 129 ms | 7.15x | 333 ms | fused | 3,370 ms |
<!-- END:example-a -->

- Each CSV column is text. `500 -le $_.Status` has the number on the left, so PowerShell compares numbers. PSFuse supports this.
- `Measure-Object -Sum` on a text column stops the fused run, and the stock engine does the work again. This is a loss. Convert the column first, as the last row shows.
- Compare the gain with the time to load the file. PSFuse does not make `Import-Csv` faster.

## Example B: inventory and compliance reports

A report script has the device and software inventory in memory, for example from ConfigMgr or Intune. It counts old builds for each site, lists devices that are stale or not encrypted, and finds old software. The example uses synthetic devices only.

Script: [examples/Get-InventoryReport.ps1](examples/Get-InventoryReport.ps1)

<!-- BEGIN:example-b -->
| Pipeline | Objects | Stock | PSFuse | Speedup | Compile | Engine | Load the data |
|---|---:|---:|---:|---:|---:|---|---:|
| old builds by site | 60,000 | 454 ms | 25.5 ms | 17.8x | 412 ms | fused | 3,190 ms |
| stale or not encrypted | 60,000 | 733 ms | 186 ms | 3.94x | 391 ms | fused | 3,031 ms |
| free disk space figures | 60,000 | 313 ms | 16.1 ms | 19.4x | 369 ms | fused | 2,635 ms |
| outdated software | 300,000 | 1,114 ms | 54.5 ms | 20.4x | 385 ms | fused | 2,619 ms |
<!-- END:example-b -->

Several reports on the same data are a good use: the load occurs once, and each report gains time. "Load the data" is the time to make the synthetic data. A real query has a different time, and PSFuse does not change it.

## Example C: log and event analysis

A script has many log events in memory. It filters them with a regular expression, groups them by source and shows the top 10.

Script: [examples/Get-LogSummary.ps1](examples/Get-LogSummary.ps1)

<!-- BEGIN:example-c -->
| Pipeline | Objects | Stock | PSFuse | Speedup | Compile | Engine | Load the data |
|---|---:|---:|---:|---:|---:|---|---:|
| failures by source | 300,000 | 1,372 ms | 140 ms | 9.76x | 363 ms | fused | 2,526 ms |
| top 10 sources | 300,000 | 819 ms | 78.1 ms | 10.5x | 387 ms | fused | 2,538 ms |
| filter raw text lines | 300,000 | 828 ms | 62.5 ms | 13.3x | 356 ms | fused | 2,585 ms |
<!-- END:example-c -->

Filter at the source when you can, for example with `Get-WinEvent -FilterHashtable`. That decreases the work before the pipeline starts.

## Example D: build report lines

A script builds one delimited or HTML line for each object.

Script: [examples/New-ReportLine.ps1](examples/New-ReportLine.ps1)

<!-- BEGIN:example-d -->
| Pipeline | Objects | Stock | PSFuse | Speedup | Compile | Engine | Load the data |
|---|---:|---:|---:|---:|---:|---|---:|
| delimited lines | 200,000 | 402 ms | 161 ms | 2.50x | 369 ms | fused | 1,608 ms |
| HTML rows, filtered | 200,000 | 494 ms | 35.5 ms | 13.9x | 440 ms | fused | 1,893 ms |
| line with calculation | 200,000 | 608 ms | 97.6 ms | 6.23x | 370 ms | fused | 1,555 ms |
<!-- END:example-d -->

PSFuse does not encode text for HTML. If a value can contain `<` or `&`, encode it first.

## Example E: one pipeline many times

A script makes the same report for each site. Only the variable `site` changes, so PSFuse compiles one time.

Script: [examples/Invoke-RepeatedReport.ps1](examples/Invoke-RepeatedReport.ps1)

<!-- BEGIN:example-e -->
| Pipeline | Objects | Stock | PSFuse | Speedup | Compile | Engine |
|---|---:|---:|---:|---:|---:|---|
| 1 run, compile included | 10,000 | 94.8 ms | 565 ms | 0.17x | in the time | fused |
| 50 runs, compile included | 10,000 | 1,986 ms | 641 ms | 3.10x | in the time | fused |
<!-- END:example-e -->

These times are for a new process and include the load of PSFuse and the compile. The first row shows the cost of one run. The second row shows the total of all runs.

Pass the changing value with `-Variables`. Do not put it in the pipeline text, because each new text needs a new compile.

## Example F: an optional accelerator

A shared module cannot know the input size. This wrapper uses PSFuse only when it is loaded and the input is large. If not, it runs the normal pipeline.

Script: [examples/Use-OptionalAccelerator.ps1](examples/Use-OptionalAccelerator.ps1)

```powershell
Invoke-OptionalFuse -InputObject $data -Pipeline 'Where-Object { $_.Age -gt $limit }' -Variables @{ limit = 40 } -MinimumCount 100000
```

<!-- BEGIN:example-f -->
| Pipeline | Objects | Stock | PSFuse | Speedup | Compile | Engine |
|---|---:|---:|---:|---:|---:|---|
| 500 objects: stays on stock | 500 | 2.30 ms | 2.50 ms | 0.93x | none | not used |
| 200,000 objects: fused | 200,000 | 660 ms | 77.6 ms | 8.50x | 278 ms | fused |
| 200,000 objects: cannot fuse | 200,000 | 801 ms | 825 ms | 0.97x | 28.0 ms | fallback |
<!-- END:example-f -->

The script continues to work if you remove PSFuse. Set `-MinimumCount` from a measurement of your own pipeline.

## Safety model

- **Only pipelines without side effects.** PSFuse rejects commands that it does not know, but it cannot detect a property that runs code. A fallback during the run starts the pipeline again, so an action in the pipeline could occur two times.
- **Automatic fallback.** If PSFuse does not support the text or a value, the stock engine runs the pipeline. `-Verbose` shows which engine ran.
- **Comparison before use.** Run your pipeline with and without `-ForceStock` on real data, and compare the outputs. Do this again after each change of the pipeline or of PSFuse.
- **Known differences.** Read [the differences from the stock engine](src/README.md#differences-from-the-stock-engine).

Do not use the prototype for decisions that you cannot check, for example the automatic deletion of devices.
