# Benchmarks

Host: `tb-ai`, 32 cores / 61 GB, Ruby 4.1.0-preview2 (built with conda-forge
GCC 16.2), 1600x900 world, radius 6, seed 7, 3 s measured runs, 0.5 s paced
warmup. `updates/s` = sprite-steps per second.

> **Read this first (2026-12-10 QA re-measurement):** this box is shared with a
> llama.cpp server (~23 GB resident) and swap sits near-full overnight. Absolute
> numbers measured at night run 2-4x below the quiet-window numbers below, and
> single/low-worker configs additionally drift 2-3x *between* runs while
> 8-32 worker configs stay flat within ~5%. Treat absolute `updates/s` as
> host-state-dependent; trust same-window ratios. The full re-measurement is
> below the original tables.

## Original numbers (2026-12-09, quiet evening window)

### Full game-loop cost (snapshot marshalling included)

Each frame: dispatch dt to workers, workers update their owned slice in place,
mail a snapshot of the slice back, main collects all snapshots. This is the
honest "a renderer needs the positions every frame" number.

updates/s (higher is better):

| sprites | serial | 4 ractors | 8 ractors | 16 ractors | 32 ractors |
|--------:|-------:|----------:|----------:|-----------:|-----------:|
|  10,000 |  4.81M |    11.4M  |   36.2M   |    21.0M   |    50.6M   |
| 100,000 |  9.06M |    21.9M  |   38.2M   |    59.8M   |    67.8M   |
| 500,000 |  9.03M |    26.3M  |   39.7M   |    44.2M   |    63.2M   |

p50 ms per step:

| sprites | serial | 4 ractors | 8 ractors | 16 ractors | 32 ractors |
|--------:|-------:|----------:|----------:|-----------:|-----------:|
|  10,000 |  1.91  |     0.88  |     0.29  |      0.48  |     0.20   |
| 100,000 | 11.03  |     4.25  |     2.49  |      1.67  |     1.44   |
| 500,000 | 55.33  |    18.89  |    12.30  |     10.82  |     7.72   |

### Pure simulation (amortized behind a sync barrier, 100k sprites)

`--no-collect`: workers update in place; one blocking barrier step every 64
dispatched steps amortizes the drain. Upper bound on what parallel physics
alone can do, before any renderer ever asks for positions.

| config | updates/s |
|-------:|----------:|
| serial |   8.86M   |
| 8 ractors  |  48.3M   |
| 32 ractors | 108M     |

## QA re-measurement (2026-12-10 night, contended host) — worker sweep, 200k sprites

Round-robin interleaved order, 3 rounds per config, median shown (the
collect=true table also carries the 3-run min-max spread). Same host as
above, night hours, llama.cpp actively
serving; per-run `llama-server` CPU sampled around every run (0.4-0.6 cores,
i.e. the residual instability below is NOT explained by the logged model
server — suspect page/cache effects on light single-core loads).

collect=true (full game loop):

| workers | p50 ms (median) | p50 range | updates/s (median) | updates/s range | vs serial median |
|--------:|----------------:|:----------|-------------------:|:----------------|-----------------:|
| serial  | 67.0            | 29.3-76.5 | 3.20M              | 2.74-6.82M      | 1.0x             |
| 1       | 53.0            | 35.3-87.7 | 2.69M              | 2.08-4.82M      | 0.8x             |
| 2       | 42.4            | 22.4-44.9 | 4.12M              | 3.83-7.66M      | 1.3x             |
| 4       | 24.2            | 22.5-24.7 | 8.43M              | 7.83-9.02M      | 2.6x             |
| 8       | 10.7            | 10.2-10.8 | 19.4M              | 18.5-20.1M      | 6.1x             |
| 16      | 7.7             | 7.1-9.6   | 25.4M              | 20.9-28.0M      | 7.9x             |
| 32      | 4.8             | 4.6-5.1   | 41.7M              | 38.8-42.3M      | 13.0x            |

collect=false (physics, amortized behind the 65-step barrier):

| workers | p50 ms (median) | updates/s (median) | vs serial median |
|--------:|----------------:|-------------------:|-----------------:|
| serial  | 49.7            | 4.02M              | 1.0x             |
| 2       | 44.1            | 5.89M              | 1.5x             |
| 4       | 19.7            | 10.4M              | 2.6x             |
| 8       | 5.1             | 37.8M              | 9.4x             |
| 16      | 3.7             | 54.1M              | 13.5x            |
| 32      | 2.8             | 70.2M              | 17.5x            |

Findings:

- **Scaling rises monotonically 1 -> 32 workers at 200k sprites in both modes;
  no degradation point up to 32 workers.** (The degradation the design expects
  is at *small sprite counts*: see the dispatch-tax bullet below.)
- **1 ractor is strictly worse than serial** (extra messaging, zero parallelism):
  ~6% overhead measured directly (`step!` micro-benchmark, 30.1 vs 28.3 ms).
  `--ractors 1` exists for edge testing, not speed.
- **The old CLI default `--ractors 8` was conservative on 32 cores**: at
  200k sprites it left ~2.2x throughput on the table vs 32 workers
  (19.4M -> 41.7M). The default now scales with logical cores (Thomas's call,
  2026-12-10, `Etc.nprocessors`); 16 remains the stability sweet spot on this
  noisy box, 32 wins raw throughput and stays flat, but spawning 32 ractors
  adds ~1-2 s to startup.
- Serial and 1-2 worker configs swing 2-3x between windows; >= 4 workers,
  and especially >= 8, are remarkably flat. Under contention, ractors mode is
  not only faster, it is *steadier* (each slice is small enough to stay
  cache-resident per worker).

## Big-N (1M / 4M sprites, timeout + MemAvailable watchdog at 2.5 GB)

| config | result | p50 ms | updates/s | peak RSS |
|--------|--------|-------:|----------:|---------:|
| 1M serial        | clean | 144.4 | 6.93M  | 52 MB |
| 1M r8, collect   | clean | 33.5  | 27.1M  | 2.6 GB |
| 1M r32, collect  | clean | 21.4  | 45.0M  | 3.2 GB |
| 4M serial        | clean | 795.7 | 4.78M  | 166 MB |
| 4M r8, collect (2 s) | completes | 3439 (single sample) | 1.16M | 434 MB |
| 4M r8, collect (20 s) | **watchdog-killed at ~40 s** | - | - | 6.2 GB and still growing |
| 4M r32, no-collect | clean | 51.5 | 73.7M | 820 MB |

- No OOM, NoMemoryError, hang, or NaN anywhere; metrics stayed sane
  (steps x sprites == updates/s); containment verified at 4M after stepping:
  all 4M positions finite and inside the world on every worker slice.
- **Physics scales fine to 4M** (r32 no-collect 73.7M updates/s; per-worker
  slices stay cache-friendly).
- **The snapshot-collect path at 4M is a memory wall, not a correctness wall**:
  ~128 MB of unmarshalled copies per frame. RSS grew past 6 GB within ~40 s
  (major GC not reclaiming the churned slot runs fast enough — SUSPECTED,
  not fixed); on this memory-tight box the watchdog killed the run, and on a
  smaller box this would OOM. Below 1M the same pattern is bounded
  (2.6-3.2 GB peaks). Mitigations today: collect at a lower frame rate than
  you simulate, use fewer workers, or run `--no-collect` physics + collect on
  rendered frames only.
- Serial mode is the memory-safe mode at any N (snapshots alias the pool).

## Terminal `build_frame` cost (O(n), confirmed 2026-12-10)

200x60 grid, /dev/null output: 100k sprites p50 11.7 ms; 1M sprites
p50 112.5 ms (p95 spikes ~350 ms, GC). 10x sprites -> 9.6x build time: O(n)
at ~1.1 ms per 10k sprites. Expectation, previously undocumented: in
`run --renderer terminal`, the renderer — not the sim — sets the frame budget
once the count is large (at 1M sprites ~9 fps with r32 sim; the terminal grid
draws a sample of what fits regardless).

## Allocation hygiene (confirmed 2026-12-10)

10,000 consecutive `Serial#step!` calls at 200k sprites, collect=false:
**+5 total objects allocated across all 10k steps, zero GCs** — the physics
loop allocates nothing per sprite or per frame. collect=true allocates exactly
2 objects per step (the `[[0, data, 0]]` wrapper arrays; Serial does not copy).
The flat-array "no per-sprite allocation, no GC churn" claim in README holds.
Ractors mode adds the per-frame snapshot copy — by design, and that is the
tax measured above.

## Reading the curve (updated 2026-12-10)

- **Ractors win, decisively.** 6-13x serial on the full game-loop cost and
  9-17x for physics alone at 8-32 workers, depending on host state; original
  quiet-window ratios were ~7.5x / ~12x.
- **Dispatch tax is visible at small counts.** At 10k sprites 8 workers were
  erratic (11.7-17.3M) and 16/32 won (19.2M / 21.0M) in this re-run; the
  original table's "8 beats 16 at 10k" ranking did **not** reproduce.
  Direction unchanged: per-worker mailbox round-trips dominate once slices
  get thin, so tune worker count down for tiny worlds. From 100k up, more
  workers keep paying.
- **The snapshot marshal is a real but bounded tax — until it isn't.**
  100k / 32 workers: 27-35M collect vs 50-64M no-collect (same order as the
  original 67.8M vs 108M). At 4M sprites the marshal cost overtakes the
  physics win (see Big-N above): 4M r8 collect ran *slower than serial* and
  grew multi-GB RSS.
- **Frame budget:** at 500k sprites / 32 workers the p50 step measured
  10.7-12.2 ms p50 tonight (7.7 ms in the original quiet window) — still
  inside a 60 fps frame. Serial needs 220 ms for the same work at night
  (55 ms originally): serial step time is the most host-load-sensitive
  number in this file; prefer ractors numbers for capacity planning.

Reproduce:

```sh
for n in serial 4 8 16 32; do
  case $n in serial) m="--mode serial";; *) m="--mode ractors --ractors $n";; esac
  bin/bunnymark bench $m --sprites 100000 --seconds 3 --seed 7
done
# Night-time results will read 2-4x lower; run 3x and compare medians.
```
