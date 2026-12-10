# frozen_string_literal: true

require "zlib"

module Bunnymark
  # Minimal PNG reader — 8-bit RGB/RGBA, non-interlaced. Enough to load
  # user-supplied sprites with zero gems; scanline filters 0-4 supported.
  #
  # Pixels are stored as a packed RGBA string (4 bytes/pixel).
  class Image
    attr_reader :width, :height, :pixels

    def self.load(path)
      new(File.binread(path))
    end

    def initialize(bytes)
      magic = "\x89PNG\r\n\x1a\n".b
      raise ArgumentError, "not a PNG" unless bytes.byteslice(0, 8) == magic

      @width = @height = nil
      color_type = nil
      idat = String.new(encoding: Encoding::BINARY)
      pos = 8
      len = bytes.bytesize
      while pos + 8 <= len
        size = bytes.byteslice(pos, 4).unpack1("N")
        type = bytes.byteslice(pos + 4, 4)
        data = bytes.byteslice(pos + 8, size)
        raise ArgumentError, "truncated #{type} chunk" if data.nil? || data.bytesize < size
        raise ArgumentError, "IHDR must be the first chunk" if @width.nil? && type != "IHDR"
        case type
        when "IHDR"
          @width, @height, depth, color_type, _comp, _filt, interlace =
            data.unpack("NNCCCCC")
          raise ArgumentError, "unsupported bit depth #{depth}" unless depth == 8
          raise ArgumentError, "interlaced PNGs unsupported" unless interlace == 0
          raise ArgumentError, "color type #{color_type} unsupported (need 2 or 6)" unless [2, 6].include?(color_type)
        when "IDAT"
          idat << data
        when "IEND"
          break
        end
        pos += 12 + size
      end
      raise ArgumentError, "missing IHDR/IDAT" if @width.nil? || idat.empty?

      raw = begin
        Zlib.inflate(idat)
      rescue Zlib::Error => e
        raise ArgumentError, "corrupt IDAT stream: #{e.message}"
      end
      channels = color_type == 6 ? 4 : 3
      stride = @width * channels
      # Reject short streams before allocating pixel buffers: declared dims may
      # be huge (up to 2^32-1), so allocation must never precede this check.
      raise ArgumentError, "truncated image data" if raw.bytesize < @height * (stride + 1)
      @pixels = String.new(capacity: @width * @height * 4, encoding: Encoding::BINARY)
      prev = ("\0".b * stride) # filter references assume a zeroed previous row
      offset = 0
      @height.times do |y|
        filter = raw.getbyte(offset)
        offset += 1
        line = raw.byteslice(offset, stride).b
        offset += stride
        defilter!(line, prev, filter, channels)
        if channels == 3
          x = 0
          while x < @width
            @pixels << [line.getbyte(x * 3), line.getbyte(x * 3 + 1),
                        line.getbyte(x * 3 + 2), 255].pack("C*")
            x += 1
          end
        else
          @pixels << line
        end
        prev = line
      end
    end

    # Nearest-neighbor pixel access; out-of-bounds reads as transparent.
    def rgba_at(x, y)
      return [0, 0, 0, 0] if x < 0 || y < 0 || x >= @width || y >= @height

      o = (y * @width + x) * 4
      [@pixels.getbyte(o), @pixels.getbyte(o + 1), @pixels.getbyte(o + 2), @pixels.getbyte(o + 3)]
    end

    private

    def defilter!(line, prev, filter, channels)
      bpp = channels
      case filter
      when 0 # none
        nil
      when 1 # sub
        x = bpp
        while x < line.bytesize
          line.setbyte(x, (line.getbyte(x) + line.getbyte(x - bpp)) & 0xFF)
          x += 1
        end
      when 2 # up
        x = 0
        while x < line.bytesize
          line.setbyte(x, (line.getbyte(x) + prev.getbyte(x)) & 0xFF)
          x += 1
        end
      when 3 # average
        x = 0
        while x < line.bytesize
          left = x >= bpp ? line.getbyte(x - bpp) : 0
          up = prev.getbyte(x)
          line.setbyte(x, (line.getbyte(x) + ((left + up) >> 1)) & 0xFF)
          x += 1
        end
      when 4 # paeth
        x = 0
        while x < line.bytesize
          a = x >= bpp ? line.getbyte(x - bpp) : 0
          b = prev.getbyte(x)
          c = x >= bpp ? prev.getbyte(x - bpp) : 0
          line.setbyte(x, (line.getbyte(x) + paeth(a, b, c)) & 0xFF)
          x += 1
        end
      else
        raise ArgumentError, "unknown scanline filter #{filter}"
      end
    end

    def paeth(a, b, c)
      p = a + b - c
      pa = (p - a).abs
      pb = (p - b).abs
      pc = (p - c).abs
      if pa <= pb && pa <= pc
        a
      elsif pb <= pc
        b
      else
        c
      end
    end
  end
end
