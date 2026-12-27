# PSFuse examples

Each script makes synthetic data, runs the same pipelines on both engines, compares the outputs and prints the times. No script reads data from a real device. [../USE-CASES.md](../USE-CASES.md) explains the results.

| File | Example |
|---|---|
| `Measure-CsvExport.ps1` | A: analyze a large CSV export. |
| `Get-InventoryReport.ps1` | B: summarize device and software inventory that is in memory. |
| `Get-LogSummary.ps1` | C: find and count log events and text lines. |
| `New-ReportLine.ps1` | D: build many delimited or HTML lines. |
| `Invoke-RepeatedReport.ps1` | E: run one pipeline many times with a different variable. |
| `Use-OptionalAccelerator.ps1` | F: a wrapper that uses PSFuse only for large inputs. |
| `Invoke-AllExample.ps1` | Runs all examples and writes `../results/examples.csv`. Each pipeline of A to D has its own process and its own data. |
| `FuseExample.Common.ps1` | Shared functions. |

```powershell
pwsh -NoProfile -File .\examples\Invoke-AllExample.ps1
```
