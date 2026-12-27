# PSFuse experiment

**Result:** PSFuse makes large, in-memory PowerShell pipelines faster. It makes small inputs, single short runs and `Select-Object -First` slower. It is a prototype, not a product.

PSFuse combines a pipeline into one compiled C# loop. If it cannot do this, it runs the pipeline on the stock PowerShell engine. This folder has the source, the tests, the benchmarks, the results and the examples.

Speedup of PSFuse for each pipeline family: median (minimum to maximum) of the pipelines. Speedup is the stock time divided by the PSFuse time. The compile is already done.

<!-- BEGIN:headline -->
| Pipeline family | 1,000 objects | 10,000 objects | 100,000 objects | 500,000 objects |
|---|---:|---:|---:|---:|
| Report (3-5 stages) | 6.60x (1.86 to 6.73) | 8.36x (2.21 to 15.1) | 6.80x (3.13 to 7.41) | 12.6x (7.42 to 14.2) |
| Filter | 6.62x (6.12 to 9.05) | 9.66x (6.60 to 14.7) | 6.63x (4.79 to 6.91) | 11.1x (8.60 to 13.5) |
| String match | 9.65x (5.85 to 11.0) | 10.5x (10.00 to 22.4) | 6.52x (6.35 to 9.70) | 11.3x (11.2 to 14.4) |
| Filter + project | 5.31x (3.18 to 7.59) | 8.09x (4.70 to 8.15) | 6.09x (3.17 to 8.46) | 11.6x (5.13 to 17.3) |
| Group | 3.91x (0.677 to 4.38) | 8.59x (1.13 to 14.9) | 5.05x (2.36 to 7.63) | 7.03x (6.15 to 13.5) |
| String build | 4.66x (3.32 to 8.94) | 8.30x (4.78 to 10.6) | 3.97x (3.69 to 8.38) | 6.39x (4.08 to 9.33) |
| Measure | 3.12x (2.82 to 3.98) | 6.24x (6.14 to 9.27) | 3.84x (3.57 to 6.59) | 5.94x (5.80 to 8.41) |
| Project | 3.75x (2.01 to 4.35) | 3.88x (2.47 to 4.06) | 3.26x (2.13 to 4.54) | 4.52x (2.36 to 8.56) |
| Select -First/-Skip | 3.91x (0.848 to 6.71) | 4.35x (0.496 to 10.0) | 3.16x (0.102 to 7.55) | 6.23x (0.046 to 16.2) |
| Arithmetic | 2.53x (1.87 to 3.18) | 2.40x (1.75 to 3.04) | 2.46x (1.89 to 3.04) | 3.09x (2.19 to 3.99) |
| Sort | 1.92x (1.76 to 3.53) | 3.31x (2.63 to 5.30) | 1.98x (1.73 to 3.21) | 2.20x (1.77 to 3.35) |
<!-- END:headline -->

[USE-CASES.md](USE-CASES.md) tells you where to use PSFuse and where not to use it.

## Question and hypotheses

**Question:** The stock engine passes each object through each command of a pipeline. How much time does a script save when one compiled loop does the same work, and what does it cost?

The hypotheses come from a small test of the prototype, before this experiment. The script calculates the verdict: all values in the range is "Confirmed", half or more is "Partly confirmed", fewer is "Refuted".

<!-- BEGIN:hypotheses -->
| Hypothesis | Measured | Verdict |
|---|---|---|
| Filter, project, string, group and measure pipelines are 6x to 32x faster at 100,000 and 500,000 objects | 2.13x to 17.3x, median 6.45x; 27 of 46 values in the range | Partly confirmed |
| Sort pipelines are 3x to 4x faster at 100,000 and 500,000 objects | 1.73x to 3.35x, median 2.05x; 2 of 12 values in the range | Refuted |
| `filter+first10` is 1 ms to 10 ms slower at 100,000 objects and more | 1.41 ms to 15.7 ms, median 7.84 ms; 2 of 3 values in the range | Partly confirmed |
| The first compile takes 40 ms to 480 ms | 339 ms to 406 ms, median 364 ms; 40 of 40 values in the range | Confirmed |
| A stop at run time costs at most 2x the stock time | 0.78x to 2.19x, median 1.42x; 6 of 9 values in the range | Partly confirmed |
<!-- END:hypotheses -->

## What was built

1. PSFuse reads the pipeline text with the PowerShell parser.
2. It writes one C# loop for all stages and compiles it with `Add-Type`.
3. It keeps the compiled loop in memory, with the pipeline text as the key.
4. If it does not support the text or a value, it runs the pipeline on the stock engine.

```powershell
. .\src\Fuse.ps1
Invoke-Fused -InputObject $data -Pipeline 'Where-Object { $_.Age -gt 40 } | ForEach-Object { $_.Id }'
```

[src/README.md](src/README.md) lists the supported stages, expressions and fallbacks.

| Folder | Content |
|---|---|
| [src](src/README.md) | The prototype |
| [test](test/README.md) | Comparison with the stock engine |
| [bench](bench/README.md) | Benchmark, graph and report scripts |
| [results](results/README.md) | CSV files of the measurements |
| [graphs](graphs/README.md) | SVG graphs |
| [examples](examples/README.md) | Use-case examples that you can run |

## Method

- Each section runs in a new `pwsh -NoProfile` process. Each cell of 10,000 objects or more has its own process and its own input.
- No two measurements run at the same time. Other programs on the computer were active: the table below shows the CPU load before each section.
- "Warm" means that both engines ran the pipeline before the timed runs and the compile is done.
- The engine order in each repetition is random with a fixed seed. The reported time is the median.
- A garbage collection runs before each timed run at 1,000 objects and more.
- The compile, one-shot and memory sections use a new process for each value and three repetitions.
- Each warm cell compares the outputs of both engines: values, types, property names and order. The comparison accepts the known type difference of `Group-Object`.
- The input is synthetic: objects with nine properties, unless the graph names a different shape.

<!-- BEGIN:environment -->
| Item | Value |
|---|---|
| Date | 2026-12-26 |
| PowerShell | 7.6.11 on .NET 10.0.16 |
| Operating system | Microsoft Windows 11 Pro 10.0.26300 |
| Processor | Intel(R) Core(TM) Ultra 7 265K, 20 logical processors |
| Memory | 31 GB |
<!-- END:environment -->

<!-- BEGIN:suite -->
The sections took 71.6 minutes in total.

| Section | Seconds | CPU load of other processes before the start | Failures |
|---|---:|---:|---|
| compile | 93.2 | 34% | none |
| tiny | 57.3 | 11% | none |
| families-1000 | 88.6 | 5% | none |
| families-10000 | 138.8 | 10% | none |
| families-100000 | 343.9 | 6% | none |
| selectivity | 85 | 14% | none |
| shapes | 346.4 | 5% | none |
| fallback | 96.4 | 11% | none |
| oneshot | 387.8 | 48% | none |
| memory | 652.8 | 31% | none |
| families-500000 | 1429.7 | 12% | none |
| families-1000000 | 574.4 | 7% | none |
<!-- END:suite -->

**A corrected defect in the suite:** The first two versions of the suite measured many pipelines in one process on shared input. Each stock pipeline leaves some data on its input objects. Therefore stock became slower from one pipeline to the next, and PSFuse looked better than it is, mostly at 500,000 objects. The suite now uses a new process and new input for each cell of 10,000 objects or more. All warm sections ran again, and only these results are published. The compile, one-shot and memory sections always used a new process for each value, so they are from the first run. The CPU load of other programs was higher in that run.

## Correctness

<!-- BEGIN:correctness -->
- Benchmark cells with a full comparison of the outputs: 254. Cells with a different output: 0.
- One-shot cells with a comparison of the output count only: 25. Different: 0.
- Example pipelines: 19. Different: 0.
- Prototype before the changes, with its own cases: failures: 0 of 74
- Prototype before the changes, with the new regression cases: failures: 11 of 87
- Current version: failures: 0 of 93 (six regression cases for caller variable names added after the measurement)
<!-- END:correctness -->

The experiment found and corrected ten defects in the prototype. In each one, PSFuse could return a wrong result without an error:

- An extra object passed a stage after `Select-Object -First`.
- `-Descending:$false` sorted in descending order.
- Pipeline texts that differ only in the case of a literal shared one compiled loop.
- A fallback during the run could read internal variables of PSFuse instead of variables of the caller.
- `Measure-Object` counted null items.
- `-ExpandProperty` returned null for a missing property.
- `Select-Object -Property` used the typed casing of a property name, not the casing of the object.
- `.Count` and `.Length` returned null on single values.
- Group keys of type `double` lost digits.
- Empty engine values (`AutomationNull`) became null.

This is also a warning: more defects of this type are possible.

## Results

### Speedup by family

![Bar chart of the speedup of each pipeline family at 100,000 objects, with one point for each pipeline. The table at the top of this report has the same medians.](graphs/01-speedup-by-family.svg)

<!-- BEGIN:families -->
At 100,000 objects PSFuse is faster in 38 of 40 pipelines. The median speedup of all pipelines is 4.26x. The best pipeline is `string-startswith` (9.70x: 362 ms to 37.3 ms). The worst is `first10` (0.102x: 0.186 ms to 1.82 ms).
<!-- END:families -->

PSFuse saves the cost of passing objects between commands and of starting scriptblocks. Pipelines that do little other work gain the most. Sort pipelines and pipelines that create many new objects gain less, because both engines must do that work.

### Time by input size

![Four line charts of time against input size for stock and PSFuse: filter and property, group, sort, and filter with the first 10 objects.](graphs/02-scaling.svg)

<!-- BEGIN:scaling -->
| Pipeline | Engine | 1,000 | 10,000 | 100,000 | 500,000 | 1,000,000 |
|---|---|---:|---:|---:|---:|---:|
| `filter+property` | Stock | 1.78 ms | 31.1 ms | 210 ms | 1,732 ms | 5,300 ms |
| `filter+property` | Fused | 0.335 ms | 3.81 ms | 34.5 ms | 149 ms | 339 ms |
| `group-low` | Stock | 1.31 ms | 31.4 ms | 179 ms | 1,201 ms | 3,139 ms |
| `group-low` | Fused | 0.334 ms | 2.11 ms | 35.4 ms | 195 ms | 383 ms |
| `sort-1key` | Stock | 1.03 ms | 19.1 ms | 227 ms | 2,216 ms | 5,052 ms |
| `sort-1key` | Fused | 0.561 ms | 6.00 ms | 131 ms | 1,099 ms | 2,951 ms |
| `filter+first10` | Stock | 0.335 ms | 0.539 ms | 0.432 ms | 0.626 ms | 0.793 ms |
| `filter+first10` | Fused | 0.151 ms | 0.458 ms | 1.84 ms | 8.46 ms | 16.5 ms |
<!-- END:scaling -->

For the first three pipelines, the time of both engines grows with the input. For `filter+first10` the stock time stays almost constant, because stock stops after 10 objects. The PSFuse time grows, because PSFuse first receives the full array.

### One run in a new process

![Line chart of the speedup of one run in a new process against input size, with load and compile time included. The dashed line shows the break-even point.](graphs/03-break-even-one-run.svg)

Speedup, and in parentheses the stock time and the PSFuse time with load and compile:

<!-- BEGIN:oneshot -->
| Pipeline | 1,000 | 10,000 | 30,000 | 100,000 | 300,000 |
|---|---:|---:|---:|---:|---:|
| `filter+property` | 0.022x (11.0 / 513 ms) | 0.157x (67.7 / 432 ms) | 0.466x (200 / 430 ms) | 1.05x (488 / 464 ms) | 2.00x (1,295 / 648 ms) |
| `group-low` | 0.014x (7.20 / 515 ms) | 0.121x (48.0 / 396 ms) | 0.445x (193 / 435 ms) | 1.06x (583 / 548 ms) | 3.23x (2,146 / 664 ms) |
| `interp-line` | 0.027x (14.4 / 538 ms) | 0.173x (78.6 / 456 ms) | 0.411x (260 / 632 ms) | 0.919x (724 / 788 ms) | 2.02x (1,804 / 892 ms) |
| `measure-4stats` | 0.015x (7.70 / 519 ms) | 0.117x (41.1 / 353 ms) | 0.421x (169 / 401 ms) | 1.26x (506 / 403 ms) | 3.78x (1,772 / 468 ms) |
| `report-group-sort-line` | 0.044x (18.3 / 420 ms) | 0.177x (97.2 / 549 ms) | 0.501x (316 / 632 ms) | 2.55x (1,319 / 518 ms) | 5.50x (3,589 / 652 ms) |
<!-- END:oneshot -->

A script that runs one pipeline one time must pay for the load and the first compile. Below the break-even point, PSFuse makes that script slower.

The next table is calculated from the medians and the compile times. "Never" means that the calculation found no break-even point. "Runs" is the number of runs that repay the first compile.

<!-- BEGIN:breakeven -->
| Pipeline | Objects, compile already paid | Objects, one run with a later compile | Runs on 1,000 objects | Runs on 10,000 objects | Runs on 100,000 objects |
|---|---:|---:|---:|---:|---:|
| `arith-long` | <=1,000 | 90,025 | 614 | 76 | 6 |
| `arith-short` | 28 | 74,634 | 457 | 65 | 5 |
| `filter-1cond` | 8 | 33,141 | 309 | 13 | 3 |
| `filter-3cond` | <=1,000 | 38,293 | 174 | 20 | 3 |
| `filter-vars` | <=1,000 | 31,072 | 150 | 14 | 3 |
| `filter+filter+expand` | <=1,000 | 19,026 | 162 | 12 | 2 |
| `filter+property` | 8 | 32,636 | 258 | 14 | 3 |
| `filter+select` | <=1,000 | 12,136 | 191 | 8 | 1 |
| `group-2keys` | <=1,000 | 17,386 | 214 | 9 | 2 |
| `group-high` | 1,606 | 37,310 | never | 79 | 2 |
| `group-high-noelement` | 1,622 | 33,914 | never | 40 | 2 |
| `group-low` | 32 | 34,895 | 357 | 12 | 3 |
| `group-low-noelement` | <=1,000 | 44,852 | 357 | 19 | 3 |
| `measure-4stats` | 48 | 74,579 | 400 | 29 | 5 |
| `measure-count` | <=1,000 | 149,834 | 921 | 73 | 10 |
| `measure-sum` | <=1,000 | 78,515 | 648 | 40 | 5 |
| `project-property` | 25 | 88,815 | 426 | 63 | 6 |
| `select-3props` | <=1,000 | 17,392 | 250 | 13 | 1 |
| `select-expand` | <=1,000 | 64,164 | 567 | 57 | 4 |
| `report-5stage` | <=1,000 | 12,693 | 186 | 8 | 2 |
| `report-filter-measure` | <=1,000 | 16,723 | 140 | 10 | 2 |
| `report-group-sort-line` | 3 | 8,624 | 168 | 6 | 2 |
| `report-sort-lines` | <=1,000 | 28,324 | 231 | 18 | 2 |
| `report-top5` | <=1,000 | 14,901 | 212 | 9 | 2 |
| `filter+first10` | 8 | >1,000,000 | 1,989 | 4,519 | never |
| `first10` | >1,000,000 | >1,000,000 | never | never | never |
| `rare-filter+first10` | <=1,000 | 27,741 | 284 | 13 | 2 |
| `skip100` | <=1,000 | 43,669 | 258 | 26 | 3 |
| `filter+sort+top10` | <=1,000 | 24,737 | 107 | 14 | 2 |
| `sort-1key` | 29 | 63,717 | 741 | 27 | 4 |
| `sort-1key-ties` | <=1,000 | 54,131 | 625 | 20 | 4 |
| `sort-2keys` | <=1,000 | 38,271 | 509 | 17 | 3 |
| `sort-2keys-desc` | <=1,000 | 39,787 | 492 | 23 | 3 |
| `sort+top10` | <=1,000 | 43,993 | 538 | 13 | 3 |
| `interp-line` | <=1,000 | 20,394 | 171 | 10 | 2 |
| `interp-short` | 24 | 70,276 | 565 | 41 | 5 |
| `string-trim-upper` | <=1,000 | 25,890 | 152 | 15 | 2 |
| `string-like` | <=1,000 | 27,938 | 235 | 13 | 2 |
| `string-regex` | 7 | 26,666 | 140 | 11 | 2 |
| `string-startswith` | <=1,000 | 13,036 | 130 | 7 | 2 |
<!-- END:breakeven -->

<!-- BEGIN:tiny -->
With one input object and the compile already paid, the median difference between the engines is 12.7 microseconds per call (range 4.00 to 32.5, positive means that PSFuse is slower).
<!-- END:tiny -->

### Compile cost

![Dot chart of the first compile time and the later compile time of each pipeline.](graphs/04-compile-cost.svg)

<!-- BEGIN:compile -->
| Cost | Median | Minimum | Maximum | How often |
|---|---:|---:|---:|---|
| Load `Fuse.ps1` | 37.2 ms | | | Once per process |
| First compile | 364 ms | 339 ms | 406 ms | Once per process |
| Later compile | 63.0 ms | 60.9 ms | 65.8 ms | Once per new pipeline text |
| Cached lookup | 0.132 ms | | | Each call |
<!-- END:compile -->

The first compile also loads the C# compiler. The compile time depends little on the pipeline.

### Filter selectivity

![Line chart of the speedup against the share of objects that pass the filter, for two pipelines.](graphs/05-selectivity.svg)

<!-- BEGIN:selectivity -->
| Pipeline | 1% | 10% | 25% | 50% | 90% | 100% |
|---|---:|---:|---:|---:|---:|---:|
| filter + build a line | 7.13x | 6.89x | 6.57x | 6.40x | 5.80x | 4.96x |
| filter only | 7.78x | 7.78x | 6.58x | 6.59x | 5.90x | 5.76x |
<!-- END:selectivity -->

The speedup changes with the share of objects that pass, but PSFuse is faster at each measured share.

### Fallback cost

![Bar chart of the time of Invoke-Fused divided by the stock time, for pipelines that use the stock engine in the end.](graphs/06-fallback-overhead.svg)

<!-- BEGIN:fallback -->
The first call with a pipeline that PSFuse rejects costs a median of 0.344 ms extra for the parse. The rejection is cached.

| Pipeline | Kind | 100 objects | 10,000 objects | 100,000 objects |
|---|---|---:|---:|---:|
| bail at first object | stops at run time | 2.19x | 0.78x | 1.14x |
| bail at last object | stops at run time | 2.19x | 1.23x | 1.36x |
| bail at last object (line build) | stops at run time | 2.15x | 1.71x | 1.42x |
| cast expression | rejected before the run | 1.86x | 1.06x | 1.05x |
| group by scriptblock | rejected before the run | 1.41x | 0.944x | 0.943x |
| other command (Sort -Unique) | rejected before the run | 1.46x | 1.03x | 1.02x |
| two statements | rejected before the run | 1.67x | 1.06x | 1.04x |
<!-- END:fallback -->

A value of 1x is the plain stock time. A pipeline that PSFuse rejects before the run costs almost nothing extra on large inputs. On large inputs, a stop at the last object is the worst case, because PSFuse did the work and stock does it again. Values below 1x are measurement noise: PSFuse cannot make the stock engine faster.

### Memory

![Bar chart of the managed memory that one call allocates at 500,000 objects, for stock and PSFuse.](graphs/07-memory.svg)

<!-- BEGIN:memory -->
| Pipeline | Stock, allocated | PSFuse, allocated | Stock, peak working set | PSFuse, peak working set |
|---|---:|---:|---:|---:|
| `filter+property` | 2,013 MB | 3.00 MB | 1,161 MB | 1,206 MB |
| `group-high` | 786 MB | 108 MB | 1,242 MB | 1,232 MB |
| `group-low` | 772 MB | 54.6 MB | 1,259 MB | 1,222 MB |
| `interp-line` | 2,841 MB | 122 MB | 1,192 MB | 1,248 MB |
| `report-group-sort-line` | 2,561 MB | 54.9 MB | 1,228 MB | 1,220 MB |
| `select-3props` | 2,642 MB | 986 MB | 1,858 MB | 2,086 MB |
| `sort-1key` | 1,497 MB | 790 MB | 1,263 MB | 1,257 MB |
<!-- END:memory -->

PSFuse allocates less in total. The peak memory of the process does not always decrease: compare the last two columns.

### Input shapes

![Bar chart of the speedup for each type of input object at 100,000 objects.](graphs/08-input-shapes.svg)

<!-- BEGIN:shapes -->
| Input shape | Pipeline | Stock | PSFuse | Speedup |
|---|---|---:|---:|---:|
| pscustomobject, 9 properties | filter+project | 237 ms | 33.7 ms | 7.02x |
| pscustomobject, 9 properties | group | 159 ms | 28.3 ms | 5.62x |
| pscustomobject, 40 properties | filter+project | 276 ms | 36.1 ms | 7.63x |
| pscustomobject, 40 properties | group | 155 ms | 21.5 ms | 7.22x |
| hashtable | filter+project | 161 ms | 10.5 ms | 15.4x |
| hashtable | group | 32,009 ms | 11.0 ms | 2,907x |
| int | filter+project | 146 ms | 3.42 ms | 42.7x |
| int | measure | 52.5 ms | 1.86 ms | 28.2x |
| double | filter+project | 157 ms | 6.83 ms | 23.0x |
| double | measure | 38.8 ms | 1.92 ms | 20.2x |
| string | filter+project | 205 ms | 34.9 ms | 5.87x |
| string | regex filter | 178 ms | 10.7 ms | 16.6x |
| .NET FileInfo | filter+project | 175 ms | 40.2 ms | 4.34x |
| .NET FileInfo | measure | 87.5 ms | 22.0 ms | 3.97x |
| .NET Process | filter+project | 178 ms | 33.9 ms | 5.25x |
| .NET Process | group | 180 ms | 26.6 ms | 6.77x |
<!-- END:shapes -->

**The hashtable group value is an outlier.** Stock `Group-Object` is very slow on hashtables. Do not use this value as a typical speedup.

### Wins and losses

![Table chart of the speedup of each pipeline at each input size. Blue cells are wins, gray cells are ties and orange cells are losses. Each cell shows its value.](graphs/09-wins-and-losses.svg)

A win is more than 1.1x. A loss is less than 0.9x.

<!-- BEGIN:wins -->
| Input objects | Cells | Wins | Ties | Losses | Pipelines with a loss |
|---:|---:|---:|---:|---:|---|
| 1 | 12 | 0 | 0 | 12 | `arith-short`, `filter-1cond`, `filter+property`, `group-low`, `measure-4stats`, `project-property`, `report-group-sort-line`, `filter+first10`, `first10`, `sort-1key`, `interp-short`, `string-regex` |
| 10 | 12 | 5 | 0 | 7 | `arith-short`, `group-low`, `measure-4stats`, `project-property`, `first10`, `sort-1key`, `interp-short` |
| 100 | 12 | 11 | 0 | 1 | `first10` |
| 1,000 | 40 | 37 | 0 | 3 | `group-high`, `group-high-noelement`, `first10` |
| 10,000 | 40 | 39 | 0 | 1 | `first10` |
| 100,000 | 40 | 38 | 0 | 2 | `filter+first10`, `first10` |
| 500,000 | 40 | 38 | 0 | 2 | `filter+first10`, `first10` |
| 1,000,000 | 9 | 7 | 0 | 2 | `filter+first10`, `first10` |
<!-- END:wins -->

### Use-case examples

![Bar chart of the stock time and the PSFuse time for each example pipeline.](graphs/10-examples.svg)

Most examples gain time. Four show no gain or a loss: a sum of a text column, one single run with the compile, a small input, and a pipeline that PSFuse does not support. [USE-CASES.md](USE-CASES.md) has the values and explains each example.

## Where PSFuse loses or does not apply

- `Select-Object -First` with a small number on a large array.
- Inputs of some objects, also when the compile is already done.
- One run on a small or medium input, because of the compile.
- Work that waits for a disk, a network, WMI or a remote device. PSFuse can only make the part in memory faster.
- Pipelines with side effects. A fallback during the run starts the pipeline again.
- Commands and expressions that PSFuse does not support. They run on the stock engine.

## Differences from the stock engine

- `Group-Object` returns a `PSObject` with the `GroupInfo` type name. `.GetType()` does not return `GroupInfo`.
- Stock `Group-Object` sorts its groups by key. PSFuse does the same.
- Stock `Select-Object -First` and `-Skip` add a type name to the input objects that they pass on. PSFuse does not.
- The order of equal keys in `Sort-Object` is not guaranteed in either engine. It was equal in all tests.

[src/README.md](src/README.md) also lists one known defect with variable names.

## Conclusions

- The method works for large, in-memory pipelines without side effects.
- The compile cost decides the result for a single run. The input size and the number of runs are more important than the pipeline.
- The automatic fallback keeps the cost of an unsupported pipeline low, but not zero.
- The results are valid for one computer, PowerShell 7.6 and synthetic data. Other computers can give different values. In Windows PowerShell 5.1 PSFuse runs every pipeline on the stock engine, and the 93 tests pass there.

Next steps, if the work continues:

1. Stop early for `Select-Object -First`.
2. Compile the shared helper code one time, not with each pipeline.
3. Add casts and more commands, with a comparison test for each one.
4. Test with real scripts and with generated random pipelines.

## Reproduce

Run these commands in this folder with PowerShell 7 on Windows. No module is necessary.

```powershell
pwsh -NoProfile -File .\test\Test-Fuse.ps1
pwsh -NoProfile -File .\bench\Invoke-FuseBench.ps1
pwsh -NoProfile -File .\examples\Invoke-AllExample.ps1
pwsh -NoProfile -File .\bench\New-Graphs.ps1
pwsh -NoProfile -File .\bench\Update-Report.ps1
```

For a short check that does not change the published results:

```powershell
pwsh -NoProfile -File .\bench\Invoke-FuseBench.ps1 -Quick -Section 'tiny,families-1000' -ResultPath $env:TEMP\fuse-check
```

The scripts write each number in the tables of this report from the CSV files. `results\test-fuse.txt` is a saved copy of the result lines of the test script.

## Relation to Unpipe

Unpipe from Rysana was the inspiration: it also combines the stages of a pipeline. In [their video](https://vimeo.com/1257948012), Rysana claims approximately 30x faster pipelines, and an average of 19x on search, sort, awk and sed. These are claims of Rysana. This experiment did not verify them. PSFuse is a different and much smaller program, and the values are not comparable.
