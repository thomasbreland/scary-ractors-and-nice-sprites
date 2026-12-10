# scary-ractors-and-nice-sprites

A [bunnymark](https://github.com/rebuilt/dragonruby-bunnymark)-style sprite stress
benchmark in **plain Ruby** — no gems, no native extensions, no embedded runtime —
with the update loop parallelized across **Ractors**.

The question this repo asks: *can Ruby's Ractors actually pull their weight in a
game-style frame loop, where the work is tiny per sprite, repeated thousands of
times per frame, and the results must reach the renderer every single frame?*

```
bin/bunnymark bench --mode serial  --sprites 100000 --seconds 5
bin/bunnymark bench --mode ractors --ractors 8 --sprites 100000 --seconds 5
bin/bunnymark run   --mode ractors --ractors 8 --sprites 20000   # interactive demo
bin/bunnymark render --sprites 5000 --frames 90 --out render/    # PNG frames (nice sprites)
```

## What bunnymark is

Bunnymark is a well-known sprite-stress benchmark concept: spawn as many small
sprites as you can, give each a random velocity, bounce them off the window
edges, draw them all every frame, and watch FPS fall as the count climbs. This
repository is an **independent implementation** of that concept. It is not
derived from, and shares no code with, any specific bunnymark port (including
the DragonRuby one that inspired it). See LICENSE for this repo's terms.

## Layout

```
bin/bunnymark            CLI: bench | run | render (`--help` for all flags)
lib/bunnymark.rb         entry point
lib/bunnymark/world.rb   sprite data, spawning, bounds, palettes
lib/bunnymark/image.rb   pure-Ruby PNG reader (8-bit RGB/RGBA, no gems)
lib/bunnymark/sprite_bank.rb  resolves --sprite / --sprites-dir per renderer
lib/bunnymark/serial.rb  single-threaded update strategy (baseline)
lib/bunnymark/ractors.rb N worker ractors owning sprite slices
lib/bunnymark/metrics.rb frame-time sampling, FPS/throughput windows
lib/bunnymark/render/terminal.rb  ANSI truecolor renderer (zero deps)
lib/bunnymark/render/png.rb       pure-Ruby software rasterizer -> PNG
lib/bunnymark/render/gosu.rb      optional window renderer (needs the gosu gem)
lib/bunnymark/cli.rb     argument parsing + modes
test/                    micro test harness (no gems, `ruby test/run.rb`)
```

## The Ractor design

Ractors cannot share mutable state, so sprites are **owned**, not shared:

1. The sprite pool is one flat `Array` of Floats: `[x, y, vx, vy, x, y, ...]`.
   Flat beats object-per-sprite — no per-sprite allocation, no GC churn, and
   slices transfer cleanly.
2. At startup the pool is cut into N contiguous slices, each marshalled once
   into a worker Ractor. The worker owns its slice for the life of the run.
3. Every frame the main thread sends `{dt:, collect:}` to each worker's
   ractor mailbox. The worker updates its slice **in place** (zero message
   traffic for the physics itself) and, when `collect` is set, mails a
   snapshot of its slice back to the main ractor. Ractor messaging copies, so
   the snapshot is a marshal — that cost is measured, not hidden.

   Messaging uses Ruby 4.1's built-in ractor ports (`Ractor.receive` /
   `Ractor.main <<`): as of 4.1-preview2 `Thread::Queue` is no longer
   transferable into ractors, so the queue-passing pattern of older Ruby is
   gone — the mailbox model replaced it. Snapshots carry an id, so fan-in
   order doesn't matter.
4. The main thread drains snapshots and hands them to the renderer.

The honest takeaway this repo exists to measure: Ractor physics parallelizes
across cores with no GVL contention, but the per-frame snapshot copy is a real
tax. Small sprite counts + many ractors can lose to serial pure messaging
overhead; large counts are where parallelism wins. `bench` prints the curve.

## Rendering

- `run` (default `--renderer auto`) — realtime **Gosu window** when the gem is
  installed: the whole sprite cloud at 60 fps; `q`/Esc quit, space pause,
  `+`/`-` count. On Linux `auto` also needs a display server
  (`DISPLAY`/`WAYLAND_DISPLAY`); with none it says so and paints the terminal
  grid instead. `gem install gosu` — on Linux that wants SDL3 and fontconfig
  with their pkg-config files resolvable.
- `run --renderer terminal` — zero-dependency ANSI truecolor fallback; works
  over SSH. The status bar reports the *simulated* count; the terminal draws
  what fits its grid.
- `render` — software rasterizer (stdlib `zlib` only) writing PNG frames with
  shaded, antialiased circles. Assemble a GIF with:
  `ffmpeg -framerate 30 -i render/frame_%04d.png render/bunnies.gif`

The simulation core is renderer-agnostic on purpose: every renderer consumes
the same snapshot stream.

## Bring your own sprites

- `bin/bunnymark run --sprite my-bunny.png` — every sprite is your PNG.
- `bin/bunnymark run --sprites-dir sprites/` — round-robin the directory's
  PNGs across the pool.
- Any 8-bit RGB/RGBA non-interlaced PNG; the reader is pure Ruby
  (`Bunnymark::Image`, scanline filters 0-4), so the zero-gem PNG renderer
  composites them too. The Gosu window loads them natively.
- The terminal renderer draws blocks; it ignores custom sprites.
- No custom sprite → the procedural shaded circles.

## Requirements & installation

- Ruby **4.1.0-preview2** (pinned in `.ruby-version` / `mise.toml`). The 4.1
  preview line is where the recent Ractor work lands; anything 3.2+ will run
  the code, you just lose whatever the preview improved.
- Core, tests and the terminal/PNG renderers need **no gems** (`zlib`,
  `io/console` are stdlib). The window renderer adds **Gosu**.

### Ubuntu / Debian

```sh
# ruby via mise (source build needs these):
sudo apt install build-essential libssl-dev libyaml-dev zlib1g-dev libffi-dev
curl https://mise.run | sh          # installer is the supported route; a plain
                                    # `apt install mise` has no candidate on
                                    # recent Ubuntu archives (QA-checked 2026-12-10)
mise trust && mise install          # picks up .ruby-version

# window renderer only:
sudo apt install libsdl3-dev libfontconfig1-dev libfreetype-dev pkg-config
gem install gosu
```

### macOS

```sh
brew install mise libyaml
cd <repo> && mise trust && mise install

# window renderer only:
brew install sdl3 fontconfig freetype pkg-config
gem install gosu
```

On Linux, gosu's build only links `-lfontconfig` when pkg-config can resolve
fontconfig's *whole* dependency graph — if the gem installs but dies at load
with `undefined symbol: FcInitLoadConfigAndFonts`, the missing piece is one of
the dev packages above (classic culprit: expat's pkg-config file).

```sh
ruby test/run.rb               # tests (42)
```

## Benchmarks

32-core host, Ruby 4.1.0-preview2, 3 s runs, snapshot marshalling included.
Original measurements are from a quiet evening window (2026-12-09); on this
shared box absolute numbers move 2-4x with co-tenant load, so prefer the
dated re-measurements (ratios stay stable — and ractors mode stays *flatter*
than serial under load):

- 100k sprites (quiet window): serial 9.1M updates/s → 8 ractors 38.2M →
  32 ractors 67.8M; 2026-12-10 night re-measure at 200k: 13x serial at 32
  ractors, monotonic 1→32, no degradation point up to 32 workers
- 500k sprites: 32 ractors 63.2M (7.7 ms p50 quiet / ~11-12 ms at night) —
  inside a 60 fps frame; serial is far more load-sensitive
- physics alone (no snapshot collect): 32 ractors reach 70-108M updates/s
  depending on host state
- 4M sprites: physics scales (73.7M updates/s at 32 workers, no-collect),
  but per-frame snapshot collection at that size costs more than the physics
  win and grows multi-GB RSS — collect at a lower rate than you simulate

Full tables, big-N results, terminal-renderer cost and the dispatch-tax
analysis: BENCHMARKS.md.

## Known limitations

Honest edges of today's implementation, so nobody rediscovers them as bugs:

- **Snapshot collection at 4M+ sprites is a memory wall, not a correctness
  wall.** At that size `--collect` marshals ~128 MB of snapshot copies every
  frame and RSS can balloon past 6 GB (major GC doesn't reclaim the churn fast
  enough); on a smaller host this OOMs. Physics-only is the scalable path:
  `bench --no-collect`, or collect at a much lower rate than you simulate.
  Data: the QA re-measurement and Big-N sections of BENCHMARKS.md.
- **The worker default scales with the machine** (Thomas's call, 2026-12-10):
  `--ractors` defaults to one ractor per logical core (`Etc.nprocessors`),
  clamped to the sprite count; an explicit `--ractors N` always wins and
  `N < 1` is rejected. The 2026-12-10 sweep (BENCHMARKS.md) measured
  monotonic scaling up to 32 workers on this 32-core box; note that spawning
  many ractors adds ~1-2 s of startup on very large hosts, so tiny ad-hoc
  runs may still prefer an explicit small `N`.
- **Custom sprites have two latent rough edges** (found in QA-B): sprite
  scaling uses the image *width* for both axes, so non-square sprites render
  squashed to a square footprint; and `Render::Png` resets its RGB buffer but
  not its alpha buffer between `render` calls, so reusing one instance across
  frames and then calling `to_png_bytes(alpha: true)` yields stale accumulated
  alpha. The `render` command itself is unaffected (it writes RGB-only PNGs).
- **Gosu can throttle to a few fps on headless / monitorless X** (e.g. some
  virtual displays with no real GL compositing). Environmental, not a sim
  bug — use a real display or `--renderer terminal`.
- **The pure-Ruby PNG reader is 8-bit non-interlaced RGB/RGBA only.** Palette,
  16-bit, and interlaced files raise a clean `ArgumentError` — by design, to
  keep the reader small and gem-free.

## License

MIT — see LICENSE. Bunnymark-the-concept credit goes to its original authors;
this code is an independent exercise in Ractors and plain Ruby.
