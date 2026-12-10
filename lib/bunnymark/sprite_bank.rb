# frozen_string_literal: true

require_relative "image"

module Bunnymark
  # Resolves user-supplied sprite images (--sprite / --sprites-dir) into
  # whatever shape each renderer wants. With no custom sprites the bank is
  # empty and renderers fall back to their procedural defaults.
  class SpriteBank
    attr_reader :entries

    def initialize(entries)
      @entries = entries
    end

    def custom?
      !@entries.nil? && !@entries.empty?
    end

    def self.build(renderer:, sprite: nil, dir: nil)
      paths = []
      if sprite
        raise ArgumentError, "sprite not found: #{sprite}" unless File.file?(sprite)

        paths << sprite
      elsif dir
        paths = Dir.glob(File.join(dir, "*.png")).sort
        raise ArgumentError, "no .png files in #{dir}" if paths.empty?
      end
      return new(nil) if paths.empty?

      entries = case renderer
      when :gosu
        require "gosu"
        paths.map do |p|
          img = ::Gosu::Image.new(p)
          { handle: img, size: img.width }
        end
      when :png
        paths.map { |p| img = Image.load(p); { handle: img, size: img.width } }
      else
        # The terminal renderer draws blocks; custom sprites have no meaning
        # there. Documented, ignored.
        return new(nil)
      end
      new(entries)
    end

    # Entry for a sprite, round-robin across the supplied set.
    def entry_for(sprite_index)
      @entries[sprite_index % @entries.size]
    end
  end
end
