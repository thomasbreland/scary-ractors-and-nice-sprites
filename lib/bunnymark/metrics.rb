# frozen_string_literal: true

module Bunnymark
  # Frame-time sampling + rolling FPS/throughput.
  class Metrics
    attr_reader :samples, :frames

    def initialize(window: 120)
      @times = []
      @window = window
      @frames = 0
      @t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def sample(seconds)
      @times << seconds
      @times.shift while @times.length > @window
      @sorted = nil
      @frames += 1
    end

    def fps
      return 0.0 if @times.empty?

      span = @times.reduce(:+)
      span <= 0.0 ? 0.0 : @times.length / span
    end

    def p50
      sorted[@times.length / 2] || 0.0
    end

    def p95
      return 0.0 if @times.empty?

      idx = (sorted.length * 0.95).ceil - 1
      sorted[idx] || 0.0
    end

    def updates_per_second(sprite_count)
      fps * sprite_count
    end

    def elapsed
      Process.clock_gettime(Process::CLOCK_MONOTONIC) - @t0
    end

    def reset!
      @times.clear
      @sorted = nil # invalidate the memoized percentile view
      @frames = 0
      @t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    private

    def sorted
      @sorted ||= @times.sort
    end
  end
end
