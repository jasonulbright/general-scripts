# PSFuse graphs

`../bench/New-Graphs.ps1` draws these files from the CSV files in `../results`. The report explains each graph: [../README.md](../README.md).

| File | Content |
|---|---|
| `01-speedup-by-family.svg` | Speedup for each pipeline. |
| `02-scaling.svg` | Time against the number of input objects. |
| `03-break-even-one-run.svg` | One run in a new process, with load and compile time. |
| `04-compile-cost.svg` | First and later compile time for each pipeline. |
| `05-selectivity.svg` | Speedup against the share of objects that pass the filter. |
| `06-fallback-overhead.svg` | Time of `Invoke-Fused` when it uses the stock engine. |
| `07-memory.svg` | Allocated memory. |
| `08-input-shapes.svg` | Speedup for each type of input object. |
| `09-wins-and-losses.svg` | Where PSFuse is faster and where it is slower. |
| `10-examples.svg` | Results of the example scripts. |
