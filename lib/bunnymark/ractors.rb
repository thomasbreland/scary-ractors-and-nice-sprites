# frozen_string_literal: true

require_relative "world"

module Bunnymark
  # Ractor-parallel update strategy.
  #
  # Workers OWN contiguous slices of the sprite pool (Ractors cannot share
  # mutable state, so ownership + message passing is the only honest design).
  # Per frame: main sends {dt:, collect:} to each worker; the worker updates
  # its slice in place (no message traffic for the physics) and, when collect
  # is set, mails a snapshot back to the main ractor's mailbox.
  #
  # Messaging uses Ruby 4.1's ractor ports (Ractor.receive / Ractor.main <<).
  # Thread::Queue is no longer transferable into ractors as of 4.1-preview2,
  # so the built-in mailbox model replaced it — snapshots are still marshalled
  # copies, and that cost is the point of the benchmark.
  class Ractors
    attr_reader :world, :workers

    def initialize(world:, workers: 8)
      @world = world
      @workers = workers
      @steps = 0
      @closed = false
      slices = world.slices(workers)
      starts = []
      pos = 0
      slices.each { |s| starts << pos / 4; pos += s.length }
      @pids = Array.new(workers) do |w|
        Ractor.new(slices[w], starts[w], world.radius,
                   world.width, world.height, w) do |data, start, r, wmax0, hmax0, id|
          # `data` is owned by this ractor for the life of the run.
          wmax = wmax0 - r
          hmax = hmax0 - r
          n = data.length
          loop do
            msg = Ractor.receive
            break if msg == :stop

            dt = msg[:dt]
            i = 0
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
              # Mirror of Serial#step!: clamp post-reflection so a
              # speed*dt overshoot beyond the world span cannot tunnel out.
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
            # Exactly one reply per tick when collecting: the snapshot is a
            # marshalled copy; the worker keeps its own slice.
            Ractor.main << [id, data, start] if msg[:collect]
          end
          nil
        end
      end
    end

    # Fan out dt, fan in snapshots. Returns [[worker_id, flat_data, start], ...].
    def step!(dt, collect: true)
      msg = { dt: dt, collect: collect }
      @pids.each { |w| w << msg }
      unless collect
        @steps += 1
        return nil
      end
      snaps = Array.new(@workers)
      @workers.times do
        id, payload, start = Ractor.receive
        snaps[id] = [id, payload, start]
      end
      @steps += 1
      snaps
    end

    def close
      return if @closed
      @closed = true
      @workers.times { |i| @pids[i] << :stop }
      @pids.each(&:join)
    end

    def steps
      @steps
    end
  end
end
