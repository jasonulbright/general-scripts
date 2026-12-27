# PSFuse benchmarks

| File | Purpose |
|---|---|
| `Invoke-FuseBench.ps1` | Runs the suite. Each section runs in a new process. `-Section` selects sections, `-Quick` uses fewer repetitions. |
| `Suite.psd1` | The pipelines, input shapes and fallback cases. |
| `Invoke-FuseBenchSection.ps1` | Runs one warm section: family sizes, small inputs, selectivity, shapes, fallback. It starts one more process for each large cell. |
| `Invoke-FuseBenchProbe.ps1` | Runs one measurement in a new process: compile, one-shot or memory. |
| `FuseBench.Common.ps1` | Test data, output comparison and timing functions. |
| `New-FuseSummary.ps1` | Calculates the `summary-*.csv` files from the `raw-*.csv` files. |
| `New-Graphs.ps1` | Draws the SVG graphs from the CSV files. It has no dependencies. |
| `Update-Report.ps1` | Writes the measured numbers between the markers in `README.md` and `USE-CASES.md`. |

The suite needs PowerShell 7 on Windows. A full run needs more than one hour; the measured time of each section is in `../results/sections.csv`.
