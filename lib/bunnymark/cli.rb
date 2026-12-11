# frozen_string_literal: true

require "optparse"
require "etc" # Etc.nprocessors — default worker count follows the host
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
        mode: "ractors", ractors: nil, sprites: 10_000, seconds: 5.0,
        frames: 60, out: "render", size: "1600x900", seed: nil,
        fps: 60, collect: true, ramp: false, radius: 6.0, renderer: :auto,
        sprite: nil, dir: nil,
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
    rescue OptionParser::ParseError, ArgumentError => e
      # Bad user input is expected and must exit nonzero with a one-line
      # message, never a Ruby backtrace.
      warn "error: #{e.message}"
      1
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
              --ractors N                    worker ractors (default: one per logical core)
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
              --renderer auto|gosu|terminal  run-mode renderer (default: auto:
                                            gosu window when the gem is there)
              --sprite PATH                  use one PNG as every sprite
              --sprites-dir DIR              round-robin PNGs in DIR per sprite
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
        o.on("--size WxH", String) do |v|
          @opts[:size] = v
          w, h = v.split("x").map(&:to_i)
        end
        o.on("--fps N", Integer) { |v| @opts[:fps] = v }
        o.on("--renderer NAME", String) { |v| @opts[:renderer] = v.to_sym }
        o.on("--sprite PATH", String) { |v| @opts[:sprite] = v }
        o.on("--sprites-dir DIR", String) { |v| @opts[:dir] = v }
        o.on("--radius R", Float) { |v| @opts[:radius] = v }
        o.on("--seed N", Integer) { |v| @opts[:seed] = v }
      end.parse!(@argv)
      @opts[:width] = w
      @opts[:height] = h
      validate!
    end

    # Reject nonsensical options before any world is spawned, ractors created,
    # or output directory made. Every failure raises ArgumentError (caught by
    # run's rescue) with the offending flag in the message.
    def validate!
      o = @opts
      raise ArgumentError, "--sprites must be >= 1 (got #{o[:sprites]})" if o[:sprites] < 1
      raise ArgumentError, "--frames must be >= 1 (got #{o[:frames]})" if o[:frames] < 1
      raise ArgumentError, "--fps must be >= 1 (got #{o[:fps]})" if o[:fps] < 1
      raise ArgumentError, "--seconds must be > 0 (got #{o[:seconds]})" if o[:seconds] <= 0
      raise ArgumentError, "--radius must be > 0 (got #{o[:radius]})" if o[:radius] <= 0
      unless o[:width].is_a?(Integer) && o[:height].is_a?(Integer) &&
             o[:width] >= 1 && o[:height] >= 1
        raise ArgumentError, "--size must be positive WxH, e.g. 1600x900 (got #{o[:size]})"
      end
      unless o[:width] > 2 * o[:radius] && o[:height] > 2 * o[:radius]
        raise ArgumentError,
              "--size #{o[:width]}x#{o[:height]} too small for --radius #{o[:radius]} (need > #{2 * o[:radius]} on each axis)"
      end
      unless %w[serial ractors].include?(o[:mode])
        raise ArgumentError, "--mode must be serial|ractors (got #{o[:mode]})"
      end
      if o[:ractors] && o[:ractors] < 1
        raise ArgumentError, "--ractors must be >= 1 (got #{o[:ractors]})"
      end
      unless %i[auto gosu terminal].include?(o[:renderer])
        raise ArgumentError, "--renderer must be auto|gosu|terminal (got #{o[:renderer]})"
      end
      if o[:sprite] && !File.file?(o[:sprite])
        raise ArgumentError, "sprite not found: #{o[:sprite]}"
      end
      if o[:dir]
        raise ArgumentError, "sprites dir not found: #{o[:dir]}" unless File.directory?(o[:dir])
        raise ArgumentError, "no .png files in #{o[:dir]}" if Dir.glob(File.join(o[:dir], "*.png")).empty?
      end
    end

    # Thomas's call (2026-12-10): the default worker count follows the host it
    # runs on — one ractor per logical core — instead of a fixed number tuned
    # for one machine. Explicit --ractors N always wins; the fallback keeps
    # platforms without a usable Etc.nprocessors sane.
    def default_ractors
      return 8 unless defined?(Etc) && Etc.respond_to?(:nprocessors)

      begin
        n = Etc.nprocessors
      rescue NotImplementedError
        return 8
      end
      n.is_a?(Integer) && n >= 1 ? n : 8
    end

    def ractor_count
      [(@opts[:ractors] || default_ractors), 1].max
    end

    def build_strategy(world)
      case @opts[:mode]
      when "serial" then Serial.new(world: world)
      when "ractors"
        n = ractor_count
        n = [n, world.count].min
        Ractors.new(world: world, workers: n)
      else
        raise ArgumentError, "--mode must be serial|ractors (got #{@opts[:mode]})"
      end
    end

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # ---- bench ---------------------------------------------------------------

    def bench
      sizes = @opts[:ramp] ? RAMPSIZES : [@opts[:sprites]]
      workers = @opts[:mode] == "ractors" ? ractor_count : 1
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

    # ---- run (interactive) ---------------------------------------------------

    def interactive
      world = World.new(count: @opts[:sprites], width: @opts[:width], height: @opts[:height],
                        radius: @opts[:radius], seed: @opts[:seed])
      strat = build_strategy(world)
      case @opts[:renderer]
      when :gosu
        unless gosu_available?
          warn "gosu not installed — `gem install gosu` first"
          return 1
        end
        run_gosu(world, strat)
      when :terminal
        run_terminal(world, strat)
      else
        if gosu_available? && display_present?
          run_gosu(world, strat)
        elsif gosu_available?
          # Without a display target the Gosu window would silently become an
          # invisible SDL dummy — say so and paint the terminal grid instead.
          warn "no display server (set DISPLAY or WAYLAND_DISPLAY) — using terminal renderer"
          run_terminal(world, strat)
        else
          warn "gosu unavailable (gem install gosu) — using terminal renderer"
          run_terminal(world, strat)
        end
      end
      0
    end

    # macOS/Windows own the display decision; only gate Linux, where a missing
    # DISPLAY/WAYLAND_DISPLAY means the window could never be seen.
    def display_present?
      return true unless RUBY_PLATFORM.include?("linux")

      !ENV["DISPLAY"].to_s.strip.empty? || !ENV["WAYLAND_DISPLAY"].to_s.strip.empty?
    end

    def gosu_available?
      return @gosu_available unless @gosu_available.nil?

      @gosu_available = begin
        require "gosu"
        true
      rescue LoadError
        false
      end
    end

    def run_gosu(world, strat)
      require "bunnymark/render/gosu"
      headless = !($stdout.tty? && $stdin.tty?)
      images = lambda {
        Render::Gosu.default_sprite_paths.map { |p| ::Gosu::Image.new(p) }
      }
      bank = SpriteBank.build(renderer: :gosu, sprite: @opts[:sprite], dir: @opts[:dir])
      win = Render::BunnyWindow.new(world: world, strategy: strat, images: images.call,
                                    fps: @opts[:fps],
                                    max_frames: headless ? @opts[:frames] : nil,
                                    bank: bank)
      win.on_count_change = lambda do |factor|
        n = [ (world.count * factor).to_i, MAX_SPRITES ].min
        n = [n, 100].max
        new_world = World.new(count: n, width: @opts[:width], height: @opts[:height],
                              radius: @opts[:radius], seed: @opts[:seed])
        new_strat = build_strategy(new_world)
        win.world = new_world
        win.strategy = new_strat
        win.images = images.call
        strat.close
        strat = new_strat
      end
      trap("INT") { strat.close; exit(130) }
      win.show
      strat.close
    end

    def run_terminal(world, strat)
      count = world.count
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

          drew = false
          unless paused
            snaps = strat.step!(dt, collect: true)
            status = format(" bunnymark | %d sprites | %s x%d | %.1f fps | %.3g updates/s | q quit, space pause, +/- count",
                            world.count, @opts[:mode], @opts[:mode] == "ractors" ? ractor_count : 1,
                            metrics.fps, metrics.updates_per_second(world.count))
            renderer.write(renderer.build_frame(snaps, world, status))
            drew = true
          end

          # input
          while (key = renderer.read_key)
            case key
            when "q".ord, 3 # q, Ctrl-C
              return 0
            when " ".ord
              paused = !paused
              metrics.reset! unless paused # resume with a fresh window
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

          # Sample the FULL frame period — sim + render + input + pacing — so
          # the status shows the rate actually being displayed. Sampling only
          # the work time would report a ceiling many times the paced frame
          # rate on any machine faster than --fps. Paused frames draw nothing,
          # so they are not sampled (the window freezes like the screen does).
          metrics.sample(now - t) if drew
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
      begin
        FileUtils.mkdir_p(dir)
      rescue SystemCallError => e
        # --out may collide with an existing file (or an unwritable parent);
        # fail like every other bad argument: one line, no backtrace.
        raise ArgumentError, "--out #{dir}: #{e.message}"
      end
      world = World.new(count: @opts[:sprites], width: @opts[:width], height: @opts[:height],
                        radius: @opts[:radius], seed: @opts[:seed] || 20261209)
      strat = build_strategy(world)
      png = Render::Png.new(world)
      bank = SpriteBank.build(renderer: :png, sprite: @opts[:sprite], dir: @opts[:dir])
      @opts[:frames].times do |f|
        snaps = strat.step!(1.0 / 60, collect: true)
        png.render(snaps, bank: bank)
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
