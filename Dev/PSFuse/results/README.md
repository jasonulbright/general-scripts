# PSFuse results

The scripts write these files. Do not edit them by hand.

| File | Content |
|---|---|
| `environment.json` | PowerShell, .NET, operating system, processor and memory of the run. |
| `sections.csv` | Duration of each section, CPU load of other processes before it, and failures. |
| `raw-*.csv` | One row for each timed run. Git does not track these files (`.gitignore`). `bench/Invoke-FuseBench.ps1` writes them again, and `bench/New-Graphs.ps1` needs them. |
| `summary-*.csv` | Medians and speedups. Speedup is the stock time divided by the PSFuse time. |
| `summary-breakeven.csv` | Break-even points, calculated from the medians and the compile times. |
| `examples.csv` | Results of the scripts in `../examples`. |
| `test-fuse.txt` | Result lines of the test script before and after the changes to `Fuse.ps1`. |
