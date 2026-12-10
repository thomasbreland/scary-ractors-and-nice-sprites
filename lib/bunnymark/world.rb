# frozen_string_literal: true

module Bunnymark
  # Sprite pool + world geometry.
  #
  # Sprites live in ONE flat array of Floats: [x, y, vx, vy, x, y, vx, vy, ...].
  # Flat beats object-per-sprite: no per-sprite allocation, no GC pressure, and
  # contiguous slices marshal cleanly into Ractor workers.
  class World
    attr_reader :width, :height, :radius, :data

    # Neon palette: [r, g, b] triples, bunnymark-style.
    PALETTE = [
      [255,  77,  77], [255, 161,  64], [255, 230,  94], [120, 230, 120],
      [ 84, 224, 144], [ 84, 205, 255], [110, 140, 255], [190, 120, 255],
      [255, 120, 220], [240, 240, 240],
    ].freeze

    def initialize(count:, width: 1600, height: 900, radius: 6.0, seed: nil)
      @width = width.to_f
      @height = height.to_f
      @radius = radius.to_f
      @rng = seed ? Random.new(seed) : Random.new
      @data = spawn(count)
      @colors = Array.new(count) { @rng.rand(PALETTE.length) }
    end

    def count
      @data.length / 4
    end

    # Palette index of sprite i (stable per sprite for the world's life).
    def color_index(i)
      @colors[i]
    end

    def palette_color(i)
      PALETTE[@colors[i]]
    end

    # Random position, random direction, random speed in [min_speed, max_speed].
    def spawn(count)
      data = Array.new(count * 4, 0.0)
      r = @radius
      i = 0
      while i < data.length
        data[i]     = r + @rng.rand * (@width - 2 * r)
        data[i + 1] = r + @rng.rand * (@height - 2 * r)
        angle = @rng.rand * 2.0 * Math::PI
        speed = 120.0 + @rng.rand * 480.0
        data[i + 2] = Math.cos(angle) * speed
        data[i + 3] = Math.sin(angle) * speed
        i += 4
      end
      data
    end

    # Re-cut the pool for a given number of workers; returns contiguous slices.
    # Each slice is a fresh (non-shared) array — safe to hand to a Ractor.
    def slices(workers)
      raise ArgumentError, "workers must be >= 1 (got #{workers})" if workers < 1

      n = count
      per = n / workers
      extra = n % workers
      out = []
      pos = 0
      workers.times do |w|
        len = (per + (w < extra ? 1 : 0)) * 4
        out << @data[pos, len]
        pos += len
      end
      out
    end
  end
end
