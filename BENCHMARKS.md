# Benchmarks

Host: `tb-ai`, 32 cores / 61 GB, Ruby 4.1.0-preview2 (built with conda-forge
GCC 16.2), 1600x900 world, radius 6, seed 7, 3 s measured runs, 0.5 s paced
warmup. `updates/s` = sprite-steps per second.

## Full game-loop cost (snapshot marshalling included)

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

## Pure simulation (amortized behind a sync barrier, 100k sprites)

`--no-collect`: workers update in place; one blocking barrier step every 64
dispatched steps amortizes the drain. Upper bound on what parallel physics
alone can do, before any renderer ever asks for positions.

| config | updates/s |
|-------:|----------:|
| serial |   8.86M   |
| 8 ractors  |  48.3M   |
| 32 ractors | 108M     |

## Reading the curve

- **Ractors win, decisively.** ~7.5x serial at 32 workers on the full
  game-loop cost; ~12x for physics alone. Ruby's GVL is exactly the wall this
  breaks: the physics is pure computation per sprite, zero shared state.
- **Dispatch tax is visible at small counts.** At 10k sprites, 8 workers
  (36.2M) beat 16 (21.0M): per-worker mailbox round-trips dominate once
  slices get thin. From 100k up, more workers keep paying.
- **The snapshot marshal is a real but bounded tax.** 100k / 32 workers:
  67.8M with collect vs 108M without. If your renderer can tolerate reading
  positions at a lower rate than you simulate (common: render at 60, simulate
  at 144), collect only on rendered frames and bank the rest.
- **Frame budget:** at 500k sprites / 32 workers the sim step is 7.7 ms p50 —
  inside a 60 fps frame with room for a renderer. Serial needs 55 ms for the
  same work: the classic bunnymark cliff, gone.

Reproduce:

```sh
for n in serial 4 8 16 32; do
  case $n in serial) m="--mode serial";; *) m="--mode ractors --ractors $n";; esac
  bin/bunnymark bench $m --sprites 100000 --seconds 3 --seed 7
done
```
