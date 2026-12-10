# frozen_string_literal: true

require "zlib"

module Bunnymark
  module Render
    # Pure-Ruby software rasterizer -> PNG (stdlib zlib only).
    #
    # Draws shaded, edge-antialiased circles: light from the top-left, a small
    # specular highlight, coverage-based alpha at the rim. Offline quality over
    # speed — this is for frame dumps, not the live loop.
    class Png
      BG = [16, 16, 24].freeze
      BG_PACKED = (BG[0] << 16) | (BG[1] << 8) | BG[2]

      def initialize(world)
        @world = world
        @w = world.width.to_i
        @h = world.height.to_i
        @buf = Array.new(@w * @h, BG_PACKED)
      end

      # A Png with a buffer but no world — for standalone sprite sheets.
      def self.blank(w, h)
        png = allocate
        png.instance_variable_set(:@w, w)
        png.instance_variable_set(:@h, h)
        png.instance_variable_set(:@buf, Array.new(w * h, BG_PACKED))
        png
      end

      # One shaded circle as PNG bytes — the default sprite for renderers
      # that want real bitmaps (Gosu) instead of procedural shapes.
      def self.sprite(rgb, size: 64)
        png = blank(size, size)
        png.draw_circle(size / 2.0, size / 2.0, size / 2.0 - 1.0, rgb)
        png.to_png_bytes
      end

      attr_reader :width, :height

      # snapshots: [[worker_id, flat_data, start_sprite_index], ...]
      def render(snapshots)
        @buf.fill(BG_PACKED)
        r = @world.radius
        snapshots.each do |_id, data, start|
          i = 0
          n = data.length
          while i < n
            draw_circle(data[i], data[i + 1], r, @world.palette_color(start + i / 4))
            i += 4
          end
        end
        self
      end

      def draw_circle(cx, cy, r, rgb)
        br, bg, bb = rgb
        r2 = r * r
        highlight_r2 = (r * 0.30)**2
        y0 = (cy - r).floor.clamp(0, @h - 1)
        y1 = (cy + r).ceil.clamp(0, @h - 1)
        y = y0
        while y <= y1
          dy = y + 0.5 - cy
          span2 = r2 - dy * dy
          if span2 > 0
            span = Math.sqrt(span2)
            x0 = (cx - span).floor.clamp(0, @w - 1)
            x1 = (cx + span).ceil.clamp(0, @w - 1)
            x = x0
            row = y * @w
            while x <= x1
              dx = x + 0.5 - cx
              dist2 = dx * dx + dy * dy
              if dist2 <= r2
                dist = Math.sqrt(dist2)
                cov = r + 0.5 - dist
                cov = cov < 0.0 ? 0.0 : (cov > 1.0 ? 1.0 : cov)
                if cov >= 1.0
                  shade = 0.62 + 0.38 * (1.0 - dist / r)
                  hx = dx + r * 0.35
                  hy = dy + r * 0.35
                  shade = 1.4 if hx * hx + hy * hy < highlight_r2
                  idx = row + x
                  base = @buf[idx]
                  nr = (((base >> 16) & 255) * 0 + (br * shade)).clamp(0, 255).to_i
                  ng = (((base >> 8) & 255) * 0 + (bg * shade)).clamp(0, 255).to_i
                  nb = ((base & 255) * 0 + (bb * shade)).clamp(0, 255).to_i
                  @buf[idx] = (nr << 16) | (ng << 8) | nb
                else
                  idx = row + x
                  base = @buf[idx]
                  shade = 0.62 + 0.38 * (1.0 - dist / r)
                  hx = dx + r * 0.35
                  hy = dy + r * 0.35
                  if hx * hx + hy * hy < highlight_r2
                    shade = 1.4
                  end
                  sr = (br * shade).clamp(0, 255)
                  sg = (bg * shade).clamp(0, 255)
                  sb = (bb * shade).clamp(0, 255)
                  nr = (((base >> 16) & 255) * (1 - cov) + sr * cov).to_i
                  ng = (((base >> 8) & 255) * (1 - cov) + sg * cov).to_i
                  nb = ((base & 255) * (1 - cov) + sb * cov).to_i
                  @buf[idx] = (nr << 16) | (ng << 8) | nb
                end
              end
              x += 1
            end
          end
          y += 1
        end
      end

      def write_png(path)
        File.binwrite(path, to_png_bytes)
        path
      end

      def to_png_bytes
        raw = String.new(capacity: (@w * 3 + 1) * @h)
        y = 0
        while y < @h
          raw << 0.chr # filter: none
          row = y * @w
          x = 0
          while x < @w
            p = @buf[row + x]
            raw << ((p >> 16) & 255).chr << ((p >> 8) & 255).chr << (p & 255).chr
            x += 1
          end
          y += 1
        end
        idat = Zlib::Deflate.deflate(raw, 6)
        ihdr = [@w, @h].pack("NN") + [8, 2, 0, 0, 0].pack("C5")
        "\x89PNG\r\n\x1a\n".b +
          chunk("IHDR", ihdr) +
          chunk("IDAT", idat) +
          chunk("IEND", "".b)
      end

      private

      def chunk(type, data)
        [data.bytesize].pack("N") + type + data + [Zlib.crc32(type + data)].pack("N")
      end
    end
  end
end
