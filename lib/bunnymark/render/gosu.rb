# frozen_string_literal: true

require "gosu"
require "tmpdir"
require_relative "../metrics"
require_relative "../world"
require_relative "png"

module Bunnymark
  module Render
    # Realtime window through Gosu — the optional-dependency renderer.
    #
    # The sim core is renderer-agnostic: this just consumes the same
    # [[worker_id, flat_data, start], ...] snapshots the other renderers
    # get, and draws them as bitmaps. Sprites default to shaded circles
    # generated with the pure-Ruby PNG writer (no image assets in the repo).
    module Gosu
      SPRITE_PX = 64

      def self.available?
        return @available unless @available.nil?

        @available = begin
          require "gosu"
          true
        rescue LoadError
          false
        end
      end

      # One generated sprite PNG per palette color, cached on disk.
      def self.default_sprite_paths
        World::PALETTE.map do |rgb|
          path = File.join(Dir.tmpdir, "bunnymark-sprite-#{rgb.join("-")}.png")
          File.binwrite(path, Png.sprite(rgb, size: SPRITE_PX)) unless File.exist?(path)
          path
        end
      end
    end

    # The Gosu::Window subclass. All sim state arrives via the constructor /
    # accessors so the CLI can rebuild the world live (+/- keys).
    class BunnyWindow < ::Gosu::Window
      BG = 0xFF101018

      attr_accessor :world, :strategy, :images
      attr_writer :on_count_change
      # What the status line currently shows — exposed for tests.
      attr_reader :last_fps, :last_sim_ms

      def initialize(world:, strategy:, images:, fps: 60, max_frames: nil, bank: nil)
        super(world.width.to_i, world.height.to_i, false)
        @bank = bank
        self.caption = "bunnymark — plain Ruby + Ractors  [q quit · space pause · +/- count]"
        @world = world
        @strategy = strategy
        @images = images
        @fps = fps
        @max_frames = max_frames
        @paused = false
        @frames = 0
        @last = now_s
        @last_frame = now_s
        @snapshots = []
        # Rolling windows: frame periods (the real on-screen rate, engine
        # pacing included) and sim-step durations (reported as a median so
        # the status text stops jittering with single-frame noise).
        @frame_metrics = Metrics.new
        @step_metrics = Metrics.new
        @last_fps = 0.0
        @last_sim_ms = 0.0
        @font = ::Gosu::Font.new(18)
        @key_was = {}
        @on_count_change = nil
      end

      def update
        t = now_s
        dt = t - @last
        @last = t
        dt = 1.0 / 20 if dt > 1.0 / 20 # cap after stalls

        handle_keys

        # Real frame period: update-to-update, so vsync and engine pacing are
        # part of the measurement. The first interval spans window setup and
        # is not a frame, so it is skipped.
        @frame_metrics.sample(t - @last_frame) if @frames > 0
        @last_frame = t
        @last_fps = @frame_metrics.fps

        unless @paused
          t0 = now_s
          @snapshots = @strategy.step!(dt, collect: true)
          @step_metrics.sample(now_s - t0)
          @last_sim_ms = @step_metrics.p50 * 1000
        end

        @frames += 1
        close if @max_frames && @frames >= @max_frames
      end

      def draw
        draw_rect(0, 0, width, height, BG, 0)
        scale0 = (@world.radius * 2) / Gosu::SPRITE_PX.to_f
        half = @world.radius
        entries = @bank&.custom? ? @bank.entries : nil
        @snapshots.each do |_id, data, start|
          i = 0
          n = data.length
          while i < n
            s = start + i / 4
            if entries
              e = entries[s % entries.size]
              sc = (@world.radius * 2) / e[:size].to_f
              e[:handle].draw(data[i] - half, data[i + 1] - half, 0, sc, sc)
            else
              @images[@world.color_index(s)].draw(data[i] - half, data[i + 1] - half, 0, scale0, scale0)
            end
            i += 4
          end
        end
        status = format("%d sprites · sim %.1f ms/step (%.0f fps)%s",
                        @world.count, @last_sim_ms, @last_fps, @paused ? " · PAUSED" : "")
        @font.draw_text(status, 10, 8, 10)
      end

      private

      def now_s
        # Sub-millisecond resolution: Gosu.milliseconds is whole ms, which
        # quantized fast sim steps to 0 and made the status bar report
        # absurd or zero rates.
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def edge?(key)
        down = button_down?(key)
        was = @key_was[key]
        @key_was[key] = down
        down && !was
      end

      def handle_keys
        if edge?(::Gosu::KB_Q) || edge?(::Gosu::KB_ESCAPE)
          close
          return
        end
        if edge?(::Gosu::KB_SPACE)
          @paused = !@paused
        end
        if edge?(::Gosu::KB_EQUALS) || edge?(::Gosu::KB_NUMPAD_PLUS)
          @on_count_change&.call(1.2)
        end
        if edge?(::Gosu::KB_MINUS) || edge?(::Gosu::KB_NUMPAD_MINUS)
          @on_count_change&.call(1.0 / 1.2)
        end
      end
    end
  end
end
