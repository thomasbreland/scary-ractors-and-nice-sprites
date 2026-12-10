# frozen_string_literal: true

require "optparse"
require_relative "world"
require_relative "serial"
require_relative "ractors"
require_relative "metrics"
require_relative "render/terminal"
require_relative "render/png"

module Bunnymark
  # CLI for bin/bunnymark: bench | run | render
  class Cli
    RAMPSIZES = [1_000, 5_000, 10_000, 50_000, 100_000, 500_000].freeze
    MAX_SPRITES = 2_000_000

    def initialize(argv)
      @argv = argv
      @opts = {
        mode: "ractors", ractors: 8, sprites: 10_000, seconds: 5.0,
        frames: 60, out: "render", size: "1600x900", seed: nil,
        fps: 60, collect: true, ramp: false, radius: 6.0,
      }
    end

    def run
      command = @argv.shift
      case command
      when "bench" then parse_options!; bench
      when "run" then parse_options!; interactive
      when "render" then parse_options!; render_frames
      when "-h", "--help", "help", nil
        puts usage; 0
      else
        warn "unknown command: #{command}\n\n#{usage}"
        1
      end
    end

    private

    def usage
      <<~TXT
        bunnymark — bunnymark-style sprite stress in plain Ruby + Ractors

        usage:
          bin/bunnymark bench  [options]     headless throughput report
          bin/bunnymark run    [options]     interactive terminal demo
          bin/bunnymark render [options]     PNG frame dumps (software rasterizer)

        options:
              --mode serial|ractors          update strategy (default: ractors)
              --ractors N                    worker ractors (default: 8)
              --sprites N                    sprite count (default: 10000)
              --seconds T                    bench duration per size (default: 5)
              --ramp                         bench a ramp of sprite counts
              --collect                      include snapshot marshalling in bench
                                            (default: on; --no-collect for pure sim,
                                            amortized behind a sync barrier)
              --frames N                     render frame count (default: 60)
              --out DIR                      render output dir (default: render)
              --size WxH                     world size (default: 1600x900)
              --fps N                        run-mode target FPS (default: 60)
              --radius R                     sprite radius (default: 6)
              --seed N                       deterministic spawning
      TXT
    end

    def parse_options!
      w, h = @opts[:size].split("x").map(&:to_i)
      OptionParser.new do |o|
        o.on("--mode MODE", String) { |v| @opts[:mode] = v }
        o.on("--ractors N", Integer) { |v| @opts[:ractors] = v }
        o.on("--sprites N", Integer) { |v| @opts[:sprites] = v }
        o.on("--seconds T", Float) { |v| @opts[:seconds] = v }
        o.on("--ramp") { @opts[:ramp] = true }
        o.on("--[no-]collect") { |v| @opts[:collect] = v }
        o.on("--frames N", Integer) { |v| @opts[:frames] = v }
        o.on("--out DIR", String) { |v| @opts[:out] = v }
        o.on("--size WxH", String) { |v| w, h = v.split("x").map(&:to_i) }
        o.on("--fps N", Integer) { |v| @opts[:fps] = v }
        o.on("--radius R", Float) { |v| @opts[:radius] = v }
        o.on("--seed N", Integer) { |v| @opts[:seed] = v }
      end.parse!(@argv)
      @opts[:width] = w
      @opts[:height] = h
    end

    def build_strategy(world)
      case @opts[:mode]
      when "serial" then Serial.new(world: world)
      when "ractors"
        n = [@opts[:ractors], 1].max
        n = [n, world.count].min
        Ractors.new(world: world, workers: n)
      else
        raise "unknown mode: #{@opts[:mode]} (serial|ractors)"
      end
    end

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # ---- bench ---------------------------------------------------------------

    def bench
      sizes = @opts[:ramp] ? RAMPSIZES : [@opts[:sprites]]
      workers = @opts[:mode] == "ractors" ? @opts[:ractors] : 1
      puts format("bunnymark bench | mode=%s workers=%d collect=%s | %dx%d r=%.1f",
                  @opts[:mode], workers, @opts[:collect], @opts[:width], @opts[:height], @opts[:radius])
      puts format("%10s %8s %10s %10s %12s %14s",
                  "sprites", "workers", "p50 ms", "p95 ms", "steps/s", "updates/s")
      sizes.each do |k|
        world = World.new(count: k, width: @opts[:width], height: @opts[:height],
                          radius: @opts[:radius], seed: @opts[:seed])
        strat = build_strategy(world)
        # Warmup paced at 60fps: an unpaced warmup would flood the workers'
        # mailboxes with unconsumed steps and the first measured step would
        # wait behind the backlog.
        t_end = now + 0.5
        loop do
          t = now
          break if t >= t_end
          strat.step!(1.0 / 60, collect: false)
          budget = 1.0 / 60
          el = now - t
          sleep(budget - el) if el < budget
        end
        m = Metrics.new
        m.reset!
        if @opts[:collect]
          # Self-pacing: each step blocks on the workers' snapshots.
          t_end = now + @opts[:seconds]
          while now < t_end
            t0 = now
            strat.step!(1.0 / 60, collect: true)
            m.sample(now - t0)
          end
        else
          # Amortized sync: 64 dispatched steps then one blocking barrier
          # step, so the number reflects worker throughput, not dispatch rate.
          t_end = now + @opts[:seconds]
          while now < t_end
            t0 = now
            64.times { strat.step!(1.0 / 60, collect: false) }
            strat.step!(1.0 / 60, collect: true) # barrier: workers drain here
            m.sample((now - t0) / 65)
          end
        end
        strat.close
        puts format("%10d %8d %10.3f %10.3f %12.0f %14.3g",
                    k, workers, m.p50 * 1000, m.p95 * 1000, m.fps, m.updates_per_second(k))
      end
      0
    end

    # ---- run (interactive terminal) ------------------------------------------

    def interactive
      count = @opts[:sprites]
      world = World.new(count: count, width: @opts[:width], height: @opts[:height],
                        radius: @opts[:radius], seed: @opts[:seed])
      strat = build_strategy(world)
      renderer = Render::Terminal.new
      renderer.activate_raw!
      metrics = Metrics.new
      paused = false
      last = now
      frames_done = 0
      headless = !($stdout.tty? && $stdin.tty?)
      cleanup = lambda do
        strat.close
        renderer.deactivate_raw!
        renderer.clear_screen
      end
      trap("INT") { cleanup.call; exit(130) }
      trap("TERM") { cleanup.call; exit(143) }
      begin
        loop do
          t = now
          dt = t - last
          last = t
          dt = 1.0 / 20 if dt > 1.0 / 20 # cap after stalls

          unless paused
            t0 = now
            snaps = strat.step!(dt, collect: true)
            status = format(" bunnymark | %d sprites | %s x%d | %.1f fps | %.3g updates/s | q quit, space pause, +/- count",
                            world.count, @opts[:mode], @opts[:mode] == "ractors" ? @opts[:ractors] : 1,
                            metrics.fps, metrics.updates_per_second(world.count))
            renderer.write(renderer.build_frame(snaps, world, status))
            # Sample the FULL frame (sim + render), not just the sim step —
            # this is the bunnymark-style frame rate.
            metrics.sample(now - t0)
          end

          # input
          while (key = renderer.read_key)
            case key
            when "q".ord, 3 # q, Ctrl-C
              return 0
            when " ".ord
              paused = !paused
            when "+".ord, "=".ord
              count = [ (count * 1.2).to_i, MAX_SPRITES ].min
              rebuild!(count, strat) { |w, s| world = w; strat = s }
            when "-".ord
              count = [ (count / 1.2).to_i, 100 ].max
              rebuild!(count, strat) { |w, s| world = w; strat = s }
            end
          end

          frames_done += 1
          break if headless && @opts[:frames] && frames_done >= @opts[:frames]

          # pace to target fps
          budget = 1.0 / @opts[:fps]
          elapsed = now - t
          sleep(budget - elapsed) if elapsed < budget
        end
      ensure
        cleanup.call
      end
      0
    end

    def rebuild!(count, old)
      world = World.new(count: count, width: @opts[:width], height: @opts[:height],
                        radius: @opts[:radius], seed: @opts[:seed])
      strat = build_strategy(world)
      yield world, strat
      old.close
    end

    # ---- render (PNG frame dumps) ---------------------------------------------

    def render_frames
      dir = @opts[:out]
      require "fileutils"
      FileUtils.mkdir_p(dir)
      world = World.new(count: @opts[:sprites], width: @opts[:width], height: @opts[:height],
                        radius: @opts[:radius], seed: @opts[:seed] || 20261209)
      strat = build_strategy(world)
      png = Render::Png.new(world)
      @opts[:frames].times do |f|
        snaps = strat.step!(1.0 / 60, collect: true)
        png.render(snaps)
        path = File.join(dir, format("frame_%04d.png", f))
        png.write_png(path)
        puts "wrote #{path}" if (f % 10).zero? || f == @opts[:frames] - 1
      end
      strat.close
      puts "done — assemble with: ffmpeg -framerate 30 -i #{dir}/frame_%04d.png #{dir}/bunnies.gif"
      0
    end
  end
end
