# frozen_string_literal: true

require "io/console"
require_relative "../world"

module Bunnymark
  module Render
    # ANSI truecolor terminal renderer. Zero dependencies, works over SSH.
    #
    # One stdout write per frame; escape sequences are cached per palette
    # color and only re-emitted when the cell color actually changes. The
    # simulated sprite count is reported in the status bar; the terminal
    # draws what fits in its grid.
    class Terminal
      BLOCK = "\u2588" # full block — dense, legible at any density
      RESET = "\e[0m"
      HOME = "\e[H"
      CLEAR = "\e[2J"

      def initialize(out: $stdout, cols: nil, rows: nil)
        @out = out
        if cols.nil? || rows.nil?
          begin
            size = IO.console&.winsize
          rescue StandardError
            size = nil
          end
          cols, rows = size || [80, 24]
        end
        @cols = [cols.to_i, 20].max
        @rows = [rows.to_i - 1, 4].max # last row reserved for the status bar
        @bg_cache = {}
        @raw_mode = false
      end

      attr_reader :cols, :rows

      def activate_raw!
        return unless $stdout.tty? && $stdin.tty?

        system("stty", "-echo", "raw", err: File::NULL)
        @raw_mode = true
      end

      def deactivate_raw!
        return unless @raw_mode

        system("stty", "sane", err: File::NULL)
        @raw_mode = false
      end

      # Non-blocking key read (byte value); nil when nothing is pending.
      def read_key
        return nil unless $stdin.tty?
        return nil unless IO.select([$stdin], nil, nil, 0)

        b = $stdin.read_nonblock(1, exception: false)
        b.is_a?(String) ? b.getbyte(0) : nil
      rescue IO::WaitReadable, Errno::EAGAIN, EOFError
        nil
      end

      # snapshots: [[worker_id, flat_data, start_sprite_index], ...]
      # Returns the full frame string (caller writes it in one go).
      def build_frame(snapshots, world, status)
        cw = world.width / @cols
        ch = world.height / @rows
        inv_cw = 1.0 / cw
        inv_ch = 1.0 / ch
        cells = Array.new(@cols * @rows) # palette index or nil

        snapshots.each do |_id, data, start|
          i = 0
          n = data.length
          while i < n
            cx = (data[i] * inv_cw).to_i
            cy = (data[i + 1] * inv_ch).to_i
            if cx >= 0 && cx < @cols && cy >= 0 && cy < @rows
              cells[cy * @cols + cx] = world.color_index(start + i / 4)
            end
            i += 4
          end
        end

        str = String.new(capacity: @cols * @rows * 8)
        str << CLEAR << HOME
        @rows.times do |row|
          prev = nil
          @cols.times do |col|
            c = cells[row * @cols + col]
            str << bg_escape(c, world) if c != prev
            prev = c
            str << (c ? BLOCK : " ")
          end
          str << RESET << "\n"
        end
        str << RESET << status # cursor already sits on the status row
        str
      end

      def write(frame)
        @out.write(frame)
        @out.flush
      end

      def clear_screen
        @out.write(CLEAR + HOME)
        @out.flush
      end

      private

      def bg_escape(color_index, world)
        return RESET if color_index.nil?

        @bg_cache[color_index] ||= begin
          r, g, b = World::PALETTE[color_index]
          "\e[48;2;#{r};#{g};#{b}m"
        end
      end
    end
  end
end
