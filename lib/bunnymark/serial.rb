# frozen_string_literal: true

require_relative "world"

module Bunnymark
  # Single-threaded update strategy — the baseline every Ractor count is
  # measured against. Same interface as Strategies::Ractors.
  class Serial
    attr_reader :world, :workers

    def initialize(world:, workers: 1)
      @world = world
      @workers = workers
      @steps = 0
    end

    # Advance the simulation. Returns snapshots: [[worker_id, flat_data], ...].
    # Serial hands back its single buffer under id 0 (renderer reads it
    # immediately; single-threaded, so no copy needed).
    def step!(dt, collect: true)
      data = @world.data
      r = @world.radius
      wmax = @world.width - r
      hmax = @world.height - r
      i = 0
      n = data.length
      while i < n
        x = data[i] + data[i + 2] * dt
        y = data[i + 1] + data[i + 3] * dt
        vx = data[i + 2]
        vy = data[i + 3]
        if x < r
          x = r - (x - r)
          vx = -vx
        elsif x > wmax
          x = wmax - (x - wmax)
          vx = -vx
        end
        if y < r
          y = r - (y - r)
          vy = -vy
        elsif y > hmax
          y = hmax - (y - hmax)
          vy = -vy
        end
        # One reflect step cannot undo an overshoot larger than the world span
        # (speed * dt > width/height): clamp so containment holds for any dt.
        # |velocity| is untouched, so normal-speed energy is unaffected.
        x = r if x < r
        x = wmax if x > wmax
        y = r if y < r
        y = hmax if y > hmax
        data[i] = x
        data[i + 1] = y
        data[i + 2] = vx
        data[i + 3] = vy
        i += 4
      end
      @steps += 1
      collect ? [[0, data, 0]] : nil
    end

    def close; end

    def steps
      @steps
    end
  end
end
