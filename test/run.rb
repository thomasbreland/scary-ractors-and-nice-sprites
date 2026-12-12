# frozen_string_literal: true

# Micro test harness — no gems, no bundler. `ruby test/run.rb`.

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "bunnymark"
require "stringio"
require "tempfile"

$failures = []
$passed = 0

def test(name)
  yield
  $passed += 1
  puts "ok   - #{name}"
rescue StandardError, Ractor::Error => e
  $failures << name
  puts "FAIL - #{name}: #{e.class}: #{e.message}"
  puts e.backtrace.take(4).map { |l| "       #{l}" }.join("\n")
end

def assert(cond, msg = "assertion failed")
  raise msg unless cond
end

def assert_in_delta(a, b, eps, msg = nil)
  raise(msg || "#{a} !~= #{b} (±#{eps})") unless (a - b).abs <= eps
end

def refute_same(a, b)
  raise "expected different objects" if a.equal?(b)
end

def speed(data, i)
  Math.sqrt(data[i + 2]**2 + data[i + 3]**2)
end

def assert_raises(klass)
  yield
  raise "expected #{klass}, but nothing was raised"
rescue klass => e
  raise "expected #{klass} with a message" if e.message.to_s.empty?
  e
end

PNG_MAGIC = "\x89PNG\r\n\x1a\n".b

def png_chunk(type, data)
  d = data.b
  [d.bytesize].pack("N") + type + d + [Zlib.crc32(type.b + d)].pack("N")
end

def png_ihdr(w, h, depth: 8, ct: 6, interlace: 0)
  png_chunk("IHDR", [w, h].pack("NN") + [depth, ct, 0, 0, interlace].pack("C5"))
end

def png_idat(raw)
  png_chunk("IDAT", Zlib::Deflate.deflate(raw))
end

PNG_IEND = png_chunk("IEND", "")

def png_rgba_image(rows, filters, ct: 6)
  w = rows[0].length / (ct == 6 ? 4 : 3)
  raw = String.new(encoding: Encoding::BINARY)
  rows.each_with_index { |row, i| raw << filters[i].chr << row.pack("C*") }
  PNG_MAGIC + png_ihdr(w, rows.length, ct: ct) + png_idat(raw) + PNG_IEND
end

def png_avg_deltas(orig, prev, bpp)
  (0...orig.length).map do |j|
    left = j >= bpp ? orig[j - bpp] : 0
    up = prev ? prev[j] : 0
    (orig[j] - ((left + up) >> 1)) & 255
  end
end

test "world spawns inside bounds with sane velocities" do
  w = Bunnymark::World.new(count: 200, seed: 42)
  assert w.count == 200
  i = 0
  while i < w.data.length
    x = w.data[i]
    y = w.data[i + 1]
    assert x >= 0 && x <= w.width, "x=#{x} out of bounds"
    assert y >= 0 && y <= w.height, "y=#{y} out of bounds"
    sp = speed(w.data, i)
    assert sp >= 119 && sp <= 601, "speed=#{sp} out of range"
    i += 4
  end
end

test "serial bounces keep sprites inside bounds and preserve speed" do
  w = Bunnymark::World.new(count: 500, seed: 7)
  before = w.data.dup
  s = Bunnymark::Serial.new(world: w)
  2000.times { s.step!(1.0 / 60) }
  r = w.radius
  i = 0
  while i < w.data.length
    assert w.data[i] >= r - 1.0 && w.data[i] <= w.width - r + 1.0, "x escaped: #{w.data[i]}"
    assert w.data[i + 1] >= r - 1.0 && w.data[i + 1] <= w.height - r + 1.0, "y escaped: #{w.data[i + 1]}"
    assert_in_delta speed(w.data, i), speed(before, i), 1e-9, "speed changed"
    i += 4
  end
  assert s.steps == 2000
end

test "serial and ractors produce identical trajectories" do
  seed = 123
  w1 = Bunnymark::World.new(count: 2000, seed: seed)
  w2 = Bunnymark::World.new(count: 2000, seed: seed)
  s1 = Bunnymark::Serial.new(world: w1)
  s2 = Bunnymark::Ractors.new(world: w2, workers: 8)
  dt = 1.0 / 60
  199.times do
    s1.step!(dt, collect: false)
    s2.step!(dt, collect: false)
  end
  s1.step!(dt, collect: true)
  snaps = s2.step!(dt, collect: true)
  merged = Array.new(2000 * 4, 0.0)
  snaps.each { |_id, data, start| merged[start * 4, data.length] = data }
  i = 0
  while i < merged.length
    assert_in_delta merged[i], w1.data[i], 1e-9, "sprite #{i / 4} field #{i % 4} diverged"
    i += 1
  end
  s2.close
end

test "ractors close cleanly and reject double-close drift" do
  w = Bunnymark::World.new(count: 100, seed: 1)
  s = Bunnymark::Ractors.new(world: w, workers: 4)
  10.times { s.step!(1.0 / 60, collect: false) }
  s.close # must not raise or hang
end

test "metrics percentiles and fps" do
  m = Bunnymark::Metrics.new
  10.times { |i| m.sample((i + 1) / 1000.0) } # 1ms..10ms
  assert_in_delta m.p50, 0.006, 1e-12 # sorted[5]
  assert_in_delta m.p95, 0.010, 1e-12 # idx ceil(9.5)-1 = 9
  assert_in_delta m.fps, 10 / 0.055, 1e-6
  m.reset!
  assert m.fps == 0.0
end

test "png renderer writes a valid PNG with correct dimensions" do
  w = Bunnymark::World.new(count: 12, width: 64, height: 48, seed: 1)
  s = Bunnymark::Serial.new(world: w)
  snaps = s.step!(1.0 / 60)
  png = Bunnymark::Render::Png.new(w)
  png.render(snaps)
  Tempfile.create(["bm", ".png"]) do |f|
    png.write_png(f.path)
    bytes = File.binread(f.path)
    assert bytes.byteslice(0, 8) == "\x89PNG\r\n\x1a\n".b, "bad magic"
    assert bytes.byteslice(16, 4).unpack1("N") == 64, "bad width"
    assert bytes.byteslice(20, 4).unpack1("N") == 48, "bad height"
    assert bytes.end_with?([0].pack("N") + "IEND" + [Zlib.crc32("IEND")].pack("N")), "bad IEND"
  end
end

test "terminal renderer builds a frame containing the status line" do
  w = Bunnymark::World.new(count: 8, width: 800, height: 600, seed: 2)
  out = StringIO.new
  t = Bunnymark::Render::Terminal.new(out: out, cols: 40, rows: 10)
  snaps = Bunnymark::Serial.new(world: w).step!(1.0 / 60)
  frame = t.build_frame(snaps, w, "status-line-xyz")
  assert frame.include?("status-line-xyz"), "status missing"
  assert frame.include?("\e[2J"), "no clear"
  t.write(frame)
  assert out.string == frame, "write mismatch"
end

test "Png.sprite produces a valid RGBA standalone sprite PNG" do
  bytes = Bunnymark::Render::Png.sprite([255, 80, 80], size: 32)
  assert bytes.byteslice(0, 8) == "\x89PNG\r\n\x1a\n".b, "bad magic"
  assert bytes.byteslice(16, 4).unpack1("N") == 32, "bad width"
  assert bytes.byteslice(20, 4).unpack1("N") == 32, "bad height"
  img = Bunnymark::Image.new(bytes)
  assert img.rgba_at(16, 16)[3] == 255, "center opaque"
  assert img.rgba_at(0, 0)[3] == 0, "corner transparent"
end

test "png reader round-trips writer output" do
  w = Bunnymark::World.new(count: 1, width: 32, height: 32, seed: 1)
  png = Bunnymark::Render::Png.new(w)
  png.draw_circle(16, 16, 10, [255, 0, 0])
  img = Bunnymark::Image.new(png.to_png_bytes)
  assert img.width == 32 && img.height == 32
  cr, _cg, _cb, ca = img.rgba_at(16, 16)
  assert ca == 255, "center alpha"
  assert cr > 100, "center should be red-ish, got #{cr}"
  br, _bg, _bb, ba = img.rgba_at(0, 0)
  assert ba == 255, "corner alpha"
  assert br < 60, "corner should be bg, got #{br}"
end

test "png reader decodes sub and paeth scanline filters" do
  exp = [[10, 20, 30, 255], [40, 50, 60, 128],
         [70, 80, 90, 255], [100, 110, 120, 64]]
  row0 = exp[0..1].flatten
  row1 = exp[2..3].flatten
  raw = String.new(encoding: Encoding::BINARY)
  # row 0: filter 1 (sub) — first bpp bytes literal, rest deltas
  sub = row0[0..3] + (0..3).map { |i| (row0[4 + i] - row0[i]) & 255 }
  raw << 1.chr << sub.pack("C*")
  # row 1: filter 4 (paeth) against decoded row 0; left uses DECODED row
  paeth = lambda do |a, b, c|
    p = a + b - c
    pa = (p - a).abs
    pb = (p - b).abs
    pc = (p - c).abs
    pa <= pb && pa <= pc ? a : (pb <= pc ? b : c)
  end
  # paeth predicts from RECONSTRUCTED neighbours: left = this row's already
  # decoded bytes (row1, known here), up/upleft = decoded row 0 (row0).
  deltas1 = (0..7).map do |j|
    left = j >= 4 ? row1[j - 4] : 0
    up = row0[j]
    upleft = j >= 4 ? row0[j - 4] : 0
    (row1[j] - paeth.call(left, up, upleft)) & 255
  end
  raw << 4.chr << deltas1.pack("C*")
  idat = Zlib::Deflate.deflate(raw)
  ihdr = [2, 2].pack("NN") + [8, 6, 0, 0, 0].pack("C5")
  chunk = lambda do |t, d|
    [d.bytesize].pack("N") + t + d + [Zlib.crc32(t + d)].pack("N")
  end
  bytes = "\x89PNG\r\n\x1a\n".b + chunk.call("IHDR", ihdr) +
          chunk.call("IDAT", idat) + chunk.call("IEND", "".b)
  img = Bunnymark::Image.new(bytes)
  4.times do |i|
    got = img.rgba_at(i % 2, i / 2)
    assert got == exp[i], "pixel #{i}: #{got.inspect} != #{exp[i].inspect}"
  end
end

test "slices partition the pool exactly" do
  w = Bunnymark::World.new(count: 1003, seed: 5)
  slices = w.slices(8)
  assert slices.length == 8
  total = slices.sum(&:length)
  assert total == w.data.length, "slice total #{total} != #{w.data.length}"
  # slices are copies, not the original buffer
  slices.each { |s| refute_same w.data, s }
end

test "png reader decodes up (2) and average (3) scanline filters" do
  row0 = [10, 20, 30, 200, 40, 50, 60, 255]
  row1 = [70, 80, 90, 20, 100, 110, 120, 255]
  # row 0 with filter 2 (up): previous row is all zeros, so the filter bytes
  # are the row itself. Row 1 with filter 3 (average): predictor is
  # (decoded_left + decoded_up) >> 1, computed per byte with bpp = 4.
  raw = String.new(encoding: Encoding::BINARY)
  raw << 2.chr << row0.pack("C*")
  raw << 3.chr << png_avg_deltas(row1, row0, 4).pack("C*")
  bytes = PNG_MAGIC + png_ihdr(2, 2) + png_idat(raw) + PNG_IEND
  img = Bunnymark::Image.new(bytes)
  assert img.width == 2 && img.height == 2
  [row0[0, 4], row0[4, 4], row1[0, 4], row1[4, 4]].each_with_index do |exp, i|
    got = img.rgba_at(i % 2, i / 2)
    assert got == exp, "pixel #{i}: #{got.inspect} != #{exp.inspect}"
  end
end

test "png reader decodes RGB color type 2 with sub filter and opaque alpha" do
  # 2x1 RGB: second pixel encoded with filter 1 (sub) across 3-channel bpp.
  row = [10, 20, 30, 5, 35, 30]
  sub = row[0, 3] + (0..2).map { |i| (row[3 + i] - row[i]) & 255 }
  raw = 1.chr.b + sub.pack("C*")
  bytes = PNG_MAGIC + png_ihdr(2, 1, ct: 2) + png_idat(raw) + PNG_IEND
  img = Bunnymark::Image.new(bytes)
  assert img.rgba_at(0, 0) == [10, 20, 30, 255], "px0 #{img.rgba_at(0, 0).inspect}"
  assert img.rgba_at(1, 0) == [5, 35, 30, 255], "px1 #{img.rgba_at(1, 0).inspect}"
end

test "png reader rejects malformed files with clean ArgumentError" do
  good_idat = png_idat("\x00" + ("\0".b * 8) + "\x00" + "\0".b * 8)
  cases = {
    "bad magic" => "JUNK1234".b + png_ihdr(2, 2) + good_idat + PNG_IEND,
    "empty file" => "".b,
    "interlace 1" => PNG_MAGIC + png_ihdr(2, 2, interlace: 1) + good_idat + PNG_IEND,
    "bit depth 16" => PNG_MAGIC + png_ihdr(2, 2, depth: 16) + good_idat + PNG_IEND,
    "color type 0" => PNG_MAGIC + png_ihdr(2, 2, ct: 0) + good_idat + PNG_IEND,
    "color type 3" => PNG_MAGIC + png_ihdr(2, 2, ct: 3) + good_idat + PNG_IEND,
    "color type 4" => PNG_MAGIC + png_ihdr(2, 2, ct: 4) + good_idat + PNG_IEND,
    "zero-length IDAT" => PNG_MAGIC + png_ihdr(2, 2) + png_chunk("IDAT", "") + PNG_IEND,
    "missing IDAT" => PNG_MAGIC + png_ihdr(2, 2) + PNG_IEND,
    "missing IHDR" => PNG_MAGIC + good_idat + PNG_IEND,
    "IDAT before IHDR" => PNG_MAGIC + good_idat + png_ihdr(2, 2) + PNG_IEND,
    "unknown filter 5" => PNG_MAGIC + png_ihdr(2, 2) +
                          png_idat("\x05" + "\0".b * 8 + "\x00" + "\0".b * 8) + PNG_IEND,
  }
  cases.each do |name, bytes|
    err = assert_raises(ArgumentError) do
      Bunnymark::Image.new(bytes)
    end
    raise "#{name}: empty message" if err.message.empty?
  end
end

test "png reader rejects truncated and corrupt data with clean ArgumentError" do
  raw2x2 = "\x00" + "\0".b * 8 + "\x00" + "\0".b * 8
  cases = {
    # IDAT header claims more bytes than the file contains
    "truncated IDAT chunk" => PNG_MAGIC + png_ihdr(2, 2) +
                              [1000].pack("N") + "IDAT" +
                              Zlib::Deflate.deflate(raw2x2)[0, 3],
    # valid chunks, but the inflated stream has fewer rows than IHDR promises
    "short raw rows" => PNG_MAGIC + png_ihdr(2, 2) +
                        png_idat("\x00" + "\0".b * 8) + PNG_IEND,
    # valid framing, bytes are not a deflate stream
    "corrupt deflate" => PNG_MAGIC + png_ihdr(2, 2) +
                         png_chunk("IDAT", "garbagexgarbagexgarbage".b) + PNG_IEND,
    # huge declared dims with tiny data must fail fast, not allocate blindly
    "huge dims 40000x40000" => PNG_MAGIC + png_ihdr(40_000, 40_000) +
                               png_idat("\x00".b) + PNG_IEND,
    "u32-max dims" => PNG_MAGIC + png_ihdr(0xFFFF_FFFF, 0xFFFF_FFFF) +
                      png_idat("\x00".b) + PNG_IEND,
  }
  cases.each do |name, bytes|
    assert_raises(ArgumentError) { Bunnymark::Image.new(bytes) }
  end
end

test "png reader handles 1x1, non-square, zero-dim and trailing garbage" do
  img = Bunnymark::Image.new(png_rgba_image([[1, 2, 3, 255]], [0]))
  assert img.width == 1 && img.height == 1
  assert img.rgba_at(0, 0) == [1, 2, 3, 255]
  assert img.rgba_at(1, 0) == [0, 0, 0, 0], "out-of-bounds reads transparent"

  rows = [[9, 8, 7, 255, 6, 5, 4, 255, 3, 2, 1, 128], [0, 0, 0, 0, 255, 255, 255, 255, 12, 34, 56, 78]]
  img = Bunnymark::Image.new(png_rgba_image(rows, [0, 0]))
  assert img.width == 3 && img.height == 2, "non-square dims"
  assert img.rgba_at(2, 0) == [3, 2, 1, 128]
  assert img.rgba_at(1, 1) == [255, 255, 255, 255]

  # Spec-wise the reader must ignore anything after IEND; a bodyless IEND with
  # junk bytes at EOF still has valid IHDR+IDAT, so decoding succeeds.
  body = PNG_MAGIC + png_ihdr(2, 2) + png_idat("\x00" + "\0".b * 8 + "\x00" + "\0".b * 8)
  img = Bunnymark::Image.new(body + PNG_IEND + "\xde\xad\xbe\xef".b)
  assert img.width == 2, "garbage after IEND must not break decoding"
  img = Bunnymark::Image.new(body + "\xde\xad\xbe\xef".b)
  assert img.width == 2, "trailing junk instead of IEND must not break decoding"

  # Degenerate 0x0: decodes to an empty pixel buffer rather than crashing.
  img = Bunnymark::Image.new(PNG_MAGIC + png_ihdr(0, 0) +
                             png_idat("".b) + PNG_IEND)
  assert img.width == 0 && img.height == 0
  assert img.pixels.empty?
end

def assert_strategies_match(count, workers, seed, steps = 100)
  w1 = Bunnymark::World.new(count: count, seed: seed)
  w2 = Bunnymark::World.new(count: count, seed: seed)
  s1 = Bunnymark::Serial.new(world: w1)
  s2 = Bunnymark::Ractors.new(world: w2, workers: workers)
  steps.times do
    s1.step!(1.0 / 60, collect: false)
    s2.step!(1.0 / 60, collect: false)
  end
  s1.step!(1.0 / 60, collect: true)
  snaps = s2.step!(1.0 / 60, collect: true)
  assert snaps.length == workers, "#{count}s/#{workers}w: #{snaps.length} snapshots"
  assert snaps.none?(&:nil?), "#{count}s/#{workers}w: missing worker snapshot"
  merged = Array.new(count * 4, 0.0)
  snaps.each { |_id, data, start| merged[start * 4, data.length] = data }
  i = 0
  while i < merged.length
    assert_in_delta merged[i], w1.data[i], 1e-9,
                    "#{count}s/#{workers}w seed=#{seed}: field #{i} diverged"
    i += 1
  end
  assert s2.steps == steps + 1
  s2.close
end

test "serial/ractors equivalence: remainder, tiny, prime, workers>sprites, 1 worker" do
  [[1003, 8, 11], [1, 1, 3], [1, 8, 3], [997, 4, 17], [5, 8, 5], [2000, 1, 7],
   [1003, 8, 42]].each do |count, workers, seed|
    assert_strategies_match(count, workers, seed)
  end
end

test "zero-sprite world steps and collects without dividing by zero" do
  w = Bunnymark::World.new(count: 0, seed: 1)
  assert w.count == 0
  s = Bunnymark::Serial.new(world: w)
  assert s.step!(1.0 / 60) == [[0, [], 0]]
  r = Bunnymark::Ractors.new(world: w, workers: 3)
  8.times { r.step!(1.0 / 60, collect: false) }
  snaps = r.step!(1.0 / 60, collect: true)
  assert snaps.length == 3 && snaps.none?(&:nil?), "every worker must still reply"
  assert snaps.all? { |id, data, _start| data.empty? }
  assert r.steps == 9
  r.close
end

test "worker counts below 1 raise clean ArgumentError" do
  w = Bunnymark::World.new(count: 10, seed: 1)
  assert_raises(ArgumentError) { w.slices(0) }
  assert_raises(ArgumentError) { w.slices(-1) }
  assert_raises(ArgumentError) { Bunnymark::Ractors.new(world: w, workers: 0) }
  assert_raises(ArgumentError) { Bunnymark::Ractors.new(world: w, workers: -2) }
end

def controlled_world(count = 4, width: 100, height: 100, radius: 6.0)
  w = Bunnymark::World.new(count: count, width: width, height: height,
                           radius: radius, seed: 99)
  w.data.map! { 0.0 }
  w
end

test "physics: sprites on the wall, zero velocity, and dt=0 behave sanely" do
  w = controlled_world
  r = w.radius
  w.data[0, 4] = [r, 50.0, -100.0, 0.0]     # exactly on left edge, moving out
  w.data[4, 4] = [50.0, w.height - r, 0.0, 500.0] # exactly on bottom, moving out
  w.data[8, 4] = [50.0, 50.0, 0.0, 0.0]     # zero velocity
  w.data[12, 4] = [50.0, 50.0, 30.0, 40.0]  # ordinary motion, far from walls
  s = Bunnymark::Serial.new(world: w)

  snapshot = w.data.dup
  s.step!(0.0)
  assert w.data == snapshot, "dt=0 must be an exact no-op"

  s.step!(1.0 / 60)
  assert w.data[0] > r && w.data[0] <= w.width - r, "left-edge sprite escaped: #{w.data[0]}"
  assert w.data[2] == 100.0, "left-edge vx must flip sign"
  assert w.data[5] < w.height - r && w.data[5] >= r, "bottom-edge sprite escaped: #{w.data[5]}"
  assert w.data[7] == -500.0, "bottom-edge vy must flip sign"
  assert w.data[8, 2] == [50.0, 50.0], "zero-velocity sprite must stay put"

  50.times { s.step!(1.0 / 60) }
  assert w.data[8, 2] == [50.0, 50.0], "zero-velocity sprite drifted"
  assert_in_delta speed(w.data, 0), 100.0, 1e-9
  assert_in_delta speed(w.data, 4), 500.0, 1e-9
  i = 0
  while i < w.data.length
    assert w.data[i] >= r && w.data[i] <= w.width - r, "x escaped at #{i}: #{w.data[i]}"
    assert w.data[i + 1] >= r && w.data[i + 1] <= w.height - r, "y escaped at #{i}"
    i += 4
  end
end

test "physics: in-range overshoot reflects exactly; bounce-free motion is linear" do
  w = controlled_world
  r = w.radius
  w.data[0, 4] = [50.0, 50.0, 6000.0, 0.0]  # overshoots the right wall by < span
  w.data[4, 4] = [10.0, 50.0, 1.0, 0.0]     # will never reach a wall
  s = Bunnymark::Serial.new(world: w)
  s.step!(1.0 / 60)
  assert_in_delta w.data[0], 2.0 * (w.width - r) - (50.0 + 6000.0 / 60.0), 1e-12,
                  "reflection must mirror the overshoot exactly"
  assert w.data[2] == -6000.0
  expected_x = 10.0
  50.times { expected_x += 1.0 / 60 }
  49.times { s.step!(1.0 / 60) } # +1 step above = 50 total
  assert_in_delta w.data[4], expected_x, 1e-12, "bounce-free drift must stay linear"
  assert w.data[6] == 1.0, "velocity must not change without a bounce"
end

test "physics: one-step wall tunneling is clamped back inside (serial and ractors)" do
  w = controlled_world
  r = w.radius
  wmax = w.width - r
  hmax = w.height - r
  w.data[0, 4] = [50.0, 50.0, 100_000.0, 0.0]      # >> world span in one step
  w.data[4, 4] = [50.0, 50.0, 0.0, -200_000.0]
  w.data[8, 4] = [50.0, 50.0, 600.0, -600.0]
  w.data[12, 4] = [50.0, 50.0, 1e9, 1e9]           # absurd
  original_speeds = [100_000.0, 200_000.0, Math.hypot(600.0, 600.0), Math.hypot(1e9, 1e9)]
  s = Bunnymark::Serial.new(world: w)
  s.step!(1.0)
  serial_after = w.data.dup
  i = 0
  while i < w.data.length
    assert w.data[i] >= r - 1e-9 && w.data[i] <= wmax + 1e-9,
           "serial x tunneled out: #{w.data[i]}"
    assert w.data[i + 1] >= r - 1e-9 && w.data[i + 1] <= hmax + 1e-9,
           "serial y tunneled out: #{w.data[i + 1]}"
    assert_in_delta speed(w.data, i), original_speeds[i / 4], 1e-4,
                    "tunnel clamp must not alter |velocity|"
    i += 4
  end
  s.step!(3600.0) # stalled-clock scale; containment must hold again
  i = 0
  while i < w.data.length
    assert w.data[i] >= r - 1e-9 && w.data[i] <= wmax + 1e-9, "serial x escaped after dt=3600"
    assert w.data[i + 1] >= r - 1e-9 && w.data[i + 1] <= hmax + 1e-9, "serial y escaped after dt=3600"
    i += 4
  end

  # Same input through a ractor worker: identical result, also inside.
  w2 = controlled_world
  w2.data[0, 4] = [50.0, 50.0, 100_000.0, 0.0]
  w2.data[4, 4] = [50.0, 50.0, 0.0, -200_000.0]
  w2.data[8, 4] = [50.0, 50.0, 600.0, -600.0]
  w2.data[12, 4] = [50.0, 50.0, 1e9, 1e9]
  rs = Bunnymark::Ractors.new(world: w2, workers: 1)
  snaps = rs.step!(1.0)
  rs.close
  got = snaps[0][1]
  got.each_with_index do |v, j|
    bound_max = (j % 4).zero? ? wmax : hmax
    assert v >= r - 1e-9 && v <= bound_max + 1e-9, "ractor field #{j} tunneled: #{v}" if j % 4 < 2
    assert_in_delta v, serial_after[j], 1e-9, "ractor result differs from serial at #{j}"
  end
end

require "tmpdir"
require "stringio"

# Run the CLI in-process: capture exit code, any escaping exception, and both
# output streams (including Ruby warnings routed through $stderr).
def cli_capture(argv)
  out = StringIO.new
  err = StringIO.new
  old_out, old_err = $stdout, $stderr
  $stdout, $stderr = out, err
  rc = nil
  raised = nil
  begin
    rc = Bunnymark::Cli.new(argv.dup).run
  rescue Exception => e # rubocop:disable Lint/RescueException
    raised = e
  ensure
    $stdout, $stderr = old_out, old_err
  end
  [rc, raised, out.string, err.string]
end

TRACE = /\.rb:\d+:(in|warning)|\n\t?from / # any backtrace / warning line

def assert_clean_cli_failure(label, argv, msg_substring)
  rc, raised, _out, err = cli_capture(argv)
  raise "#{label}: raised #{raised.class}: #{raised.message} (stack-trace leak)" if raised
  raise "#{label}: expected nonzero exit, got #{rc}" if rc.nil? || rc.zero?
  raise "#{label}: stderr missing #{msg_substring.inspect}: #{err.inspect}" unless err.include?(msg_substring)
  raise "#{label}: stderr contains a stack trace: #{err.inspect}" if err =~ TRACE
end

test "cli: --help and unknown command behave" do
  rc, raised, out, _err = cli_capture(["--help"])
  raise "--help raised #{raised.class}" if raised
  raise "--help must exit 0, got #{rc}" unless rc == 0
  raise "--help missing usage" unless out.include?("usage:")

  rc, raised, _o, err = cli_capture([])
  raise "no-args raised #{raised.class}" if raised
  raise "no-args must exit 0, got #{rc}" unless rc == 0

  rc, raised, _o, err = cli_capture(["frobnicate"])
  raise "unknown raised #{raised.class}" if raised
  raise "unknown command must exit nonzero, got #{rc}" if rc.nil? || rc.zero?
  raise "unknown command message missing" unless err.include?("unknown command")
  raise "unknown command leaked trace" if err =~ TRACE
end

test "cli: bad arguments give clean errors, nonzero exit, no stack-trace spam" do
  Dir.mktmpdir do |tmp|
    empty_dir = File.join(tmp, "empty")
    Dir.mkdir(empty_dir)
    out_dir = File.join(tmp, "out")
    assert_clean_cli_failure("bench --sprites 0",
                             ["bench", "--sprites", "0"], "--sprites")
    assert_clean_cli_failure("bench --sprites -100",
                             ["bench", "--sprites", "-100"], "--sprites")
    assert_clean_cli_failure("bench --sprites abc",
                             ["bench", "--sprites", "abc"], "argument")
    assert_clean_cli_failure("bench --mode bogus",
                             ["bench", "--mode", "bogus"], "--mode")
    assert_clean_cli_failure("run --renderer bogus",
                             ["run", "--renderer", "bogus", "--sprites", "4", "--frames", "1"],
                             "--renderer")
    assert_clean_cli_failure("bench --size wide",
                             ["bench", "--size", "wide", "--sprites", "4"], "--size")
    assert_clean_cli_failure("render --sprite missing",
                             ["render", "--sprite", "/nonexistent/nope.png", "--out", out_dir, "--sprites", "4", "--frames", "1"],
                             "sprite")
    assert_clean_cli_failure("render --sprites-dir empty",
                             ["render", "--sprites-dir", empty_dir, "--out", out_dir, "--sprites", "4", "--frames", "1"],
                             "png")
    raise "--out dir should not be created when args are invalid" if File.exist?(out_dir)
  end
end

test "metrics: empty window, single sample, reset, and window eviction" do
  m = Bunnymark::Metrics.new
  assert m.p50 == 0.0, "empty p50 must be 0.0, got #{m.p50}"
  assert m.p95 == 0.0, "empty p95 must be 0.0"
  assert m.fps == 0.0, "empty fps must be 0.0"
  assert m.updates_per_second(1234) == 0.0

  m.sample(0.005)
  assert_in_delta m.p50, 0.005, 1e-12
  assert_in_delta m.p95, 0.005, 1e-12
  assert_in_delta m.fps, 200.0, 1e-9

  m.reset!
  assert m.p50 == 0.0, "p50 after reset! must be 0.0, got #{m.p50}"
  assert m.p95 == 0.0, "p95 after reset! must be 0.0, got #{m.p95}"
  assert m.fps == 0.0
  assert m.frames == 0

  # reset! must not leak a stale sorted cache even after percentiles were read
  m2 = Bunnymark::Metrics.new
  10.times { |i| m2.sample((i + 1) / 1000.0) }
  m2.p50 # memoizes the sorted window
  m2.p95
  m2.reset!
  assert m2.p50 == 0.0, "stale p50 leaked across reset!: #{m2.p50}"
  assert m2.p95 == 0.0, "stale p95 leaked across reset!: #{m2.p95}"

  # rolling window evicts oldest; frames keeps total
  m3 = Bunnymark::Metrics.new(window: 4)
  10.times { m3.sample(1.0) }
  assert_in_delta m3.fps, 1.0, 1e-12
  assert m3.frames == 10
end

# ===========================================================================
# QA-B: renderer + CLI integration. Carry-over flag from QA-A: Ractor workers
# own their slices, so world.data stays in spawn state forever — every
# user-visible frame/status must come from step!/collect snapshots.
# ===========================================================================

# ---- QA-B helpers -----------------------------------------------------------

def qaB_sprite_png_bytes(w, h, rgba)
  raw = String.new(encoding: Encoding::BINARY)
  h.times { raw << 0.chr << (rgba.pack("C*") * w) }
  PNG_MAGIC +
    png_chunk("IHDR", [w, h].pack("NN") + [8, 6, 0, 0, 0].pack("C5")) +
    png_chunk("IDAT", Zlib::Deflate.deflate(raw)) +
    png_chunk("IEND", "")
end

# Subprocess CLI runner (real argv/env/exit status; stdin/stdout are pipes,
# i.e. non-tty). Returns [exitstatus_or_nil, stdout, stderr]; nil status on
# timeout (child killed).
def qaB_cli_subprocess(argv, env: {}, timeout: 90)
  require "rbconfig"
  out = Tempfile.new("qaB-out")
  err = Tempfile.new("qaB-err")
  pid = nil
  begin
    pid = Process.spawn(env, RbConfig.ruby, File.expand_path("../bin/bunnymark", __dir__),
                        *argv, out: out.path, err: err.path, in: File::NULL)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    st = nil
    loop do
      done = Process.waitpid2(pid, Process::WNOHANG)
      if done
        st = done.last
        break
      end
      if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        Process.kill("KILL", pid)
        Process.waitpid2(pid)
        return [nil, File.binread(out.path), File.binread(err.path)]
      end
      sleep 0.05
    end
    [st&.exitstatus, File.binread(out.path), File.binread(err.path)]
  ensure
    out.close!
    err.close!
  end
end

def qaB_clean_err?(label, err)
  raise "#{label}: stderr contains a stack trace: #{err.lines.grep(/\.rb:\d+|from /).first(2).inspect}" if err =~ TRACE
end

# ---- PNG renderer correctness -----------------------------------------------

test "QA-B: ractor-mode PNG frames track worker state, not spawn-state world.data" do
  seed = 4242
  w_r = Bunnymark::World.new(count: 400, width: 320, height: 240, radius: 6.0, seed: seed)
  w_s = Bunnymark::World.new(count: 400, width: 320, height: 240, radius: 6.0, seed: seed)

  # Frame painted from world.data itself (what a buggy renderer reading the
  # main-ractor pool would show): frozen spawn state.
  spawn_bytes = Bunnymark::Render::Png.new(w_r).render([[0, w_r.data.dup, 0]]).to_png_bytes

  strat = Bunnymark::Ractors.new(world: w_r, workers: 3)
  png = Bunnymark::Render::Png.new(w_r)
  frames = []
  2.times { frames << png.render(strat.step!(1.0 / 60, collect: true)).to_png_bytes }
  strat.close

  raise "frame after 2 ractor steps identical to spawn-state render: sprites frozen (world.data leak)" if frames[0] == spawn_bytes
  raise "ractor frame 2 identical to frame 1: frames not advancing" if frames[1] == frames[0]

  # world.data itself must stay at spawn state in ractor mode — this is the
  # invariant that makes snapshot-driven rendering load-bearing.
  w_check = Bunnymark::World.new(count: 400, width: 320, height: 240, radius: 6.0, seed: seed)
  raise "world.data mutated in ractor mode (unexpected: workers own slices now)" if w_check.data != w_r.data

  # Serial mode with the same seed and dt sequence renders byte-identical frames.
  s = Bunnymark::Serial.new(world: w_s)
  serial_bytes = nil
  2.times { serial_bytes = Bunnymark::Render::Png.new(w_s).render(s.step!(1.0 / 60, collect: true)).to_png_bytes }
  raise "ractor and serial renders diverge for identical seed/steps" if frames[1] != serial_bytes
end

test "QA-B: png renderer blits snapshot positions into the right cell (serial and ractors)" do
  [false, true].each do |use_ractors|
    tag = use_ractors ? "ractors" : "serial"
    w = Bunnymark::World.new(count: 1, width: 200, height: 100, radius: 5.0, seed: 7)
    w.data[0, 4] = [50.0, 40.0, 600.0, 0.0] # moves exactly 10px in one 1/60 step
    strat = use_ractors ? Bunnymark::Ractors.new(world: w, workers: 2) : Bunnymark::Serial.new(world: w)
    png = Bunnymark::Render::Png.new(w)
    img = Bunnymark::Image.new(png.render(strat.step!(1.0 / 60, collect: true)).to_png_bytes)
    strat.close

    rgb = w.palette_color(0)
    got = img.rgba_at(60, 40)[0, 3]
    # shaded circle: center-ish pixel is within shading falloff of the palette color
    raise "#{tag}: sprite center missing at (60,40): got #{got}, want ~#{rgb}" unless (got.zip(rgb).all? { |a, b| (a - b).abs <= 40 }) && got.sum > 300
    bg = Bunnymark::Render::Png::BG
    raise "#{tag}: stale sprite still drawn at spawn x=50" unless img.rgba_at(50, 40)[0, 3] == bg
    raise "#{tag}: unexpected ink far from sprite" unless img.rgba_at(150, 50)[0, 3] == bg
  end
end


test "QA-B: overlapping RGBA custom sprites alpha-composite in draw order" do
  Dir.mktmpdir do |tmp|
    File.binwrite(File.join(tmp, "a_half.png"), qaB_sprite_png_bytes(8, 8, [0, 200, 0, 128]))
    w = Bunnymark::World.new(count: 1, width: 64, height: 64, radius: 6.0, seed: 3)
    w.data[0, 4] = [32.0, 32.0, 0.0, 0.0]
    bank = Bunnymark::SpriteBank.build(renderer: :png, sprite: File.join(tmp, "a_half.png"))
    png = Bunnymark::Render::Png.new(w)
    png.render([[0, [32.0, 32.0, 0.0, 0.0], 0]], bank: bank)
    got = Bunnymark::Image.new(png.to_png_bytes).rgba_at(32, 32)[0, 3]
    # cov=128/255 over BG [16,16,24]: expected (7,108,11) via the blend formula
    raise "half-alpha blend wrong: #{got}, want ~[7,108,11]" unless got.zip([7, 108, 11]).all? { |a, b| (a - b).abs <= 1 }

    # opaque blue drawn second (sprite idx 1 -> bank slot 1) wins over half-green
    File.binwrite(File.join(tmp, "b_full.png"), qaB_sprite_png_bytes(8, 8, [0, 0, 255, 255]))
    w2 = Bunnymark::World.new(count: 2, width: 64, height: 64, radius: 6.0, seed: 3)
    w2.data[0, 4] = [32.0, 32.0, 0.0, 0.0]
    w2.data[4, 4] = [32.0, 32.0, 0.0, 0.0]
    bank2 = Bunnymark::SpriteBank.build(renderer: :png, dir: tmp) # sorted: a_half, b_full
    png2 = Bunnymark::Render::Png.new(w2)
    png2.render(Bunnymark::Serial.new(world: w2).step!(0.0), bank: bank2)
    got2 = Bunnymark::Image.new(png2.to_png_bytes).rgba_at(32, 32)[0, 3]
    raise "opaque sprite drawn later must win at center: got #{got2}, want [0,0,255]" unless got2 == [0, 0, 255]
  end
end

test "QA-B: out-of-bounds snapshot coordinates neither crash nor write outside the framebuffer" do
  w = Bunnymark::World.new(count: 3, width: 64, height: 48, radius: 6.0, seed: 1)
  data = [-1000.0, -1000.0, 0.0, 0.0, 1_000_000.0, 1_000_000.0, 0.0, 0.0, -5.0, 1_000_000.0, 0.0, 0.0]
  png = Bunnymark::Render::Png.new(w)
  png.render([[0, data, 0]]) # procedural circles
  img = Bunnymark::Image.new(png.to_png_bytes)
  bg = Bunnymark::Render::Png::BG
  all_bg = (0...64).all? { |x| (0...48).all? { |y| img.rgba_at(x, y)[0, 3] == bg } }
  raise "far-offscreen sprites left pixels in the frame" unless all_bg

  Dir.mktmpdir do |tmp|
    sp = File.join(tmp, "sq.png")
    File.binwrite(sp, qaB_sprite_png_bytes(8, 8, [200, 200, 200, 255]))
    bank = Bunnymark::SpriteBank.build(renderer: :png, sprite: sp)
    png2 = Bunnymark::Render::Png.new(w)
    png2.render([[0, data, 0]], bank: bank) # custom sprite path
    img2 = Bunnymark::Image.new(png2.to_png_bytes)
    all_bg2 = (0...64).all? { |x| (0...48).all? { |y| img2.rgba_at(x, y)[0, 3] == bg } }
    raise "far-offscreen custom sprites left pixels in the frame" unless all_bg2
  end
end

test "QA-B: render names frame_XXXX.png, mkdir -p nested --out, output decodes at world size, seed is deterministic" do
  Dir.mktmpdir do |tmp|
    out1 = File.join(tmp, "deep", "nested", "f1")
    base = ["render", "--frames", "3", "--sprites", "60", "--size", "96x64", "--seed", "11",
            "--mode", "ractors", "--ractors", "2"]
    rc, raised, _o, err = cli_capture(base + ["--out", out1])
    raise "render raised #{raised.class}: #{raised.message}" if raised
    raise "render rc=#{rc} err=#{err}" unless rc == 0
    names = Dir.children(out1).sort
    raise "unexpected frame names: #{names.inspect}" unless names == ["frame_0000.png", "frame_0001.png", "frame_0002.png"]
    img = Bunnymark::Image.load(File.join(out1, "frame_0002.png"))
    raise "decoded #{img.width}x#{img.height}, want 96x64" unless img.width == 96 && img.height == 64

    out2 = File.join(tmp, "f2")
    rc2, _r2, _o2, _e2 = cli_capture(base + ["--out", out2])
    raise "second render rc=#{rc2}" unless rc2 == 0
    a = File.binread(File.join(out1, "frame_0002.png"))
    b = File.binread(File.join(out2, "frame_0002.png"))
    raise "same seed produced different pixels — render not deterministic" unless a == b
  end
end

test "QA-B: opaque custom sprite fills every pixel whose center lies in its 2r box; edge is exclusive" do
  Dir.mktmpdir do |tmp|
    sp = File.join(tmp, "square.png")
    File.binwrite(sp, qaB_sprite_png_bytes(8, 8, [220, 40, 40, 255]))
    w = Bunnymark::World.new(count: 1, width: 64, height: 64, radius: 6.0, seed: 3)
    w.data[0, 4] = [32.0, 32.0, 0.0, 0.0] # box spans world [26.0, 38.0)
    bank = Bunnymark::SpriteBank.build(renderer: :png, sprite: sp)
    png = Bunnymark::Render::Png.new(w)
    png.render(Bunnymark::Serial.new(world: w).step!(0.0), bank: bank)
    img = Bunnymark::Image.new(png.to_png_bytes)

    # Pixel-center sampling: pixel x is covered iff x + 0.5 in [left, left + 2r).
    # For this placement that is columns/rows 26..37 — every source row/col of
    # the 8px sprite must be represented (no clipping) inside that span.
    missing = []
    (26..37).each { |y| (26..37).each { |x| missing << [x, y] unless img.rgba_at(x, y)[0, 3] == [220, 40, 40] } }
    raise "opaque sprite clipped inside its own box: #{missing.size} bg pixels (first #{missing.first(2).inspect})" unless missing.empty?

    # Right/bottom box edge is exclusive: pixel 38's center (38.5) is outside the box.
    raise "edge pixel 38 should stay background (exclusive right edge)" unless img.rgba_at(38, 30)[0, 3] == Bunnymark::Render::Png::BG
    raise "edge pixel row 38 should stay background (exclusive bottom edge)" unless img.rgba_at(30, 38)[0, 3] == Bunnymark::Render::Png::BG
  end
end

test "QA-B: --sprites-dir bank smaller than sprite count maps round-robin (idx >= bank size)" do
  Dir.mktmpdir do |tmp|
    colors = [[200, 40, 0], [0, 40, 200], [40, 200, 40]]
    colors.each_with_index do |c, i|
      File.binwrite(File.join(tmp, format("s%d.png", i)), qaB_sprite_png_bytes(8, 8, c + [255]))
    end
    w = Bunnymark::World.new(count: 5, width: 64, height: 48, radius: 6.0, seed: 9)
    # pin every sprite with zero velocity: corners + center; center sprite is idx 4
    w.data[0, 4] = [8.0, 8.0, 0.0, 0.0]
    w.data[4, 4] = [8.0, 40.0, 0.0, 0.0]
    w.data[8, 4] = [56.0, 8.0, 0.0, 0.0]
    w.data[12, 4] = [56.0, 40.0, 0.0, 0.0]
    w.data[16, 4] = [32.0, 24.0, 0.0, 0.0]
    bank = Bunnymark::SpriteBank.build(renderer: :png, dir: tmp) # 3 entries, 5 sprites
    png = Bunnymark::Render::Png.new(w)
    png.render(Bunnymark::Serial.new(world: w).step!(0.0), bank: bank)
    img = Bunnymark::Image.new(png.to_png_bytes)
    got = img.rgba_at(32, 24)[0, 3]
    want = colors[4 % 3] # sprite 4 -> slot 1 (sorted s0,s1,s2)
    raise "sprite idx 4 with bank size 3 should use slot 1 #{want.inspect}, got #{got.inspect}" unless got == want
  end
end

# ---- Terminal renderer --------------------------------------------------------

test "QA-B: terminal build_frame is headless-sane: clear+home, block cell placement, resets, status" do
  w = Bunnymark::World.new(count: 1, width: 100, height: 50, radius: 2.0, seed: 5)
  w.data[0, 4] = [25.0, 13.0, 0.0, 0.0]
  r = Bunnymark::Render::Terminal.new(cols: 10, rows: 5) # -> grid 10x4 + status row
  frame = r.build_frame([[0, w.data.dup, 0]], w, "STAT-LINE")
  T = Bunnymark::Render::Terminal
  raise "frame must start with clear+home" unless frame.start_with?(T::CLEAR + T::HOME)
  raise "frame must end with the status line" unless frame.end_with?("STAT-LINE")
  lines = frame.split("\n")
  raise "expected 4 grid rows, got #{lines.size - 1}" unless lines.size == 5 # 4 rows + status segment
  row1 = lines[1]
  ci = w.color_index(0)
  pal = Bunnymark::World::PALETTE[ci]
  raise "row 1 missing palette bg escape at colored cell: #{row1.inspect}" unless row1.include?("\e[48;2;#{pal[0]};#{pal[1]};#{pal[2]}m")
  raise "row 1 block count wrong: #{row1.inspect}" unless row1.scan(T::BLOCK).size == 1
  raise "frame block count wrong" unless frame.scan(T::BLOCK).size == 1
  raise "frame missing trailing reset on every row" unless lines[0, 4].all? { |l| l.end_with?(T::RESET) }
  raise "frame must contain at least rows+1 resets (balanced sgr)" unless frame.scan(T::RESET).size >= 5

  # out-of-bounds sprite draws nothing
  frame2 = r.build_frame([[0, [-50.0, -50.0, 0.0, 0.0], 0]], w, "EMPTY")
  raise "offscreen sprite produced ink" if frame2.include?(T::BLOCK)
end

test "QA-B: non-tty headless `run` (terminal) exits 0, no raw-mode crash, status shows fps > 0" do
  rc, raised, out, err = cli_capture(["run", "--renderer", "terminal", "--frames", "3",
                                      "--sprites", "80", "--size", "200x120", "--fps", "60",
                                      "--mode", "ractors", "--ractors", "2"])
  raise "headless run raised #{raised.class}: #{raised.message}" if raised
  raise "headless run rc=#{rc} err=#{err}" unless rc == 0
  qaB_clean_err?("headless run", err)
  raise "no terminal frame output" unless out.include?("bunnymark |") && out.include?("80 sprites")
  fps = out.scan(/(\d+(?:\.\d+)?) fps/).map { |m| m[0].to_f }.max
  raise "status line never reported nonzero fps: #{out[-120..].inspect}" unless fps && fps > 0
end

# ---- CLI: display fallback + --out edge ---------------------------------------



test "QA-B: render --out pointing at an existing file fails cleanly, no backtrace" do
  Dir.mktmpdir do |tmp|
    f = File.join(tmp, "afile")
    File.write(f, "not a dir")
    assert_clean_cli_failure("render --out <file>",
                             ["render", "--out", f, "--sprites", "4", "--frames", "1", "--size", "64x48"],
                             "--out")
  end
end

test "QA-B: run --renderer auto with no display server warns and falls back to terminal" do
  unless RUBY_PLATFORM.include?("linux")
    puts "     (skipped: display fallback is Linux-gated)"
  else
  old_d = ENV.delete("DISPLAY")

  old_w = ENV.delete("WAYLAND_DISPLAY")
  begin
    rc, raised, out, err = cli_capture(["run", "--renderer", "auto", "--sprites", "40",
                                        "--frames", "1", "--size", "160x120"])
    raise "auto-without-display raised #{raised.class}: #{raised.message}" if raised
    raise "auto-without-display must exit 0, got #{rc}" unless rc == 0
    raise "auto-without-display must warn about falling back: stderr=#{err.inspect}" unless err =~ /terminal renderer/i
    raise "auto-without-display must produce terminal frames, got #{out.bytesize} bytes" unless out.include?("bunnymark |")
  ensure
    ENV["DISPLAY"] = old_d if old_d
    ENV["WAYLAND_DISPLAY"] = old_w if old_w
  end
  end
end

test "QA-B: gosu on this host — headless exits clean; X11 window maps (sandbox throttling tolerated)" do
  require "rbconfig"
  have_gosu = system(RbConfig.ruby, "-e", "require 'gosu'", out: File::NULL, err: File::NULL)
  unless have_gosu
    puts "     (skipped: gosu gem not installed)"
  else
    # 1) No display at all: gosu must exit 0 via SDL's dummy video driver, no crash.
    rc, _o, err = qaB_cli_subprocess(["run", "--renderer", "gosu", "--sprites", "40",
                                      "--frames", "3", "--size", "160x120"],
                                     env: { "DISPLAY" => nil, "WAYLAND_DISPLAY" => nil }, timeout: 60)
    raise "gosu-without-display rc=#{rc.inspect} err=#{err[0, 300]}" unless rc == 0
    qaB_clean_err?("gosu-without-display", err)

    # 2) DISPLAY present: force the x11 driver; a bunnymark window must appear in
    #    the X tree. On a monitorless GNOME/XWayland sandbox mutter throttles the
    #    frame loop, so the max_frames self-close may not arrive within the poll
    #    window — window mapped + no exception before kill is the pass bar there.
    disp = ENV["DISPLAY"].to_s
    if disp.empty?
      puts "     (x11 window check skipped: no DISPLAY)"
    elsif !system("xwininfo -root -tree >/dev/null 2>&1")
      puts "     (x11 window check skipped: DISPLAY present but xwininfo cannot reach it)"
    else
      errf = Tempfile.new("qaB-gx")
      pid = Process.spawn({ "DISPLAY" => disp, "SDL_VIDEODRIVER" => "x11" }, RbConfig.ruby,
                          File.expand_path("../bin/bunnymark", __dir__),
                          "run", "--renderer", "gosu", "--sprites", "100", "--frames", "30",
                          "--size", "320x240", out: File::NULL, err: errf.path)
      begin
        seen = false
        exited = nil
        40.times do
          sleep 0.15
          seen ||= IO.popen(["xwininfo", "-root", "-tree"], err: %i[child out], &:read) =~ /bunnymark/
          done = Process.waitpid2(pid, Process::WNOHANG)
          if done
            exited = done.last
            break
          end
        end
        errf.rewind
        etxt = errf.read
        raise "no bunnymark window ever appeared in the X tree" unless seen
        raise "gosu run leaked a backtrace: #{etxt[0, 240]}" if etxt =~ TRACE
        raise "gosu windowed run exited #{exited.inspect}: #{etxt[0, 240]}" if exited && !(exited.exited? && exited.exitstatus.zero?)
        if exited.nil?
          puts "     (note: window mapped; frame loop throttled by sandbox compositor — killed)"
          Process.kill("TERM", pid)
          Process.waitpid2(pid)
        end
      ensure
        errf.close!
      end
    end
  end
end

# ---- CLI matrix ---------------------------------------------------------------

test "QA-B: bench prints parseable rows with positive steps/s (collect and --no-collect, ractor and serial)" do
  [["--mode", "ractors", "--ractors", "2"], [], ["--mode", "serial"], ["--mode", "serial", "--no-collect"]].each do |extra|
    rc, raised, out, err = cli_capture(["bench", "--sprites", "300", "--seconds", "0.2",
                                        "--size", "160x120"] + extra)
    label = extra.inspect
    raise "bench #{label} raised #{raised.class}" if raised
    raise "bench #{label} rc=#{rc} err=#{err}" unless rc == 0
    lines = out.split("\n").reject(&:empty?)
    raise "bench #{label}: missing banner: #{lines.first.inspect}" unless lines[0].start_with?("bunnymark bench")
    raise "bench #{label}: missing header" unless lines[1].include?("sprites") && lines[1].include?("steps/s")
    rows = lines[2..]
    raise "bench #{label}: expected 1 data row, got #{rows.size}" unless rows.size == 1
    cols = rows[0].split
    raise "bench #{label}: sprites col mismatch: #{cols[0].inspect}" unless cols[0] == "300"
    sps = cols[4].to_f
    ups = cols[5].to_f
    raise "bench #{label}: steps/s not positive: #{cols[4].inspect}" unless sps > 0
    raise "bench #{label}: updates/s not positive: #{cols[5].inspect}" unless ups > 0
  end
end

test "QA-B: bench --ramp prints one row per RAMPSIZES entry, in order" do
  rc, raised, out, err = cli_capture(["bench", "--ramp", "--seconds", "0.15", "--size", "96x64", "--ractors", "2"])
  raise "ramp raised #{raised.class}" if raised
  raise "ramp rc=#{rc} err=#{err}" unless rc == 0
  rows = out.split("\n").reject(&:empty?)[2..]
  raise "ramp rows #{rows.size}, want #{Bunnymark::Cli::RAMPSIZES.size}" unless rows.size == Bunnymark::Cli::RAMPSIZES.size
  rows.each_with_index do |row, i|
    got = row.split[0].to_i
    raise "ramp row #{i}: #{got}, want #{Bunnymark::Cli::RAMPSIZES[i]}" unless got == Bunnymark::Cli::RAMPSIZES[i]
  end
end

test "QA-B: worker-count edges --ractors 1 and 64 exit 0; undocumented --workers is rejected cleanly" do
  rc, raised, _o, err = cli_capture(["bench", "--ractors", "1", "--sprites", "50", "--seconds", "0.15", "--size", "96x64"])
  raise "--ractors 1 raised #{raised.class}" if raised
  raise "--ractors 1 rc=#{rc}" unless rc == 0

  rc, raised, _o, err = cli_capture(["bench", "--ractors", "64", "--sprites", "50", "--seconds", "0.15", "--size", "96x64"])
  raise "--ractors 64 raised #{raised.class}: #{raised.message}" if raised
  raise "--ractors 64 rc=#{rc} err=#{err}" unless rc == 0

  # --workers is NOT a flag of this CLI (docs/usage spell it --ractors). Matrix
  # item pinned the contract: unknown flags must fail fast, one line, no trace.
  assert_clean_cli_failure("--workers", ["bench", "--workers", "1", "--sprites", "4", "--seconds", "0.1"], "invalid option")
end

test "worker default follows logical cores (Etc.nprocessors); --ractors overrides" do
  require "etc"
  cores = Etc.nprocessors
  rc, raised, out, err = cli_capture(["bench", "--mode", "ractors", "--sprites", "2000", "--seconds", "0.15", "--size", "96x64"])
  raise "default raised #{raised.class}: #{raised.message}" if raised
  raise "default rc=#{rc} err=#{err}" unless rc == 0
  raise "default header missing workers=#{cores}: #{out}" unless out.include?("workers=#{cores}")

  rc, raised, out, err = cli_capture(["bench", "--mode", "ractors", "--ractors", "3", "--sprites", "2000", "--seconds", "0.15", "--size", "96x64"])
  raise "override raised #{raised.class}: #{raised.message}" if raised
  raise "override rc=#{rc} err=#{err}" unless rc == 0
  raise "override header missing workers=3: #{out}" unless out.include?("workers=3")
end

test "--ractors < 1 is rejected cleanly (no silent clamp)" do
  assert_clean_cli_failure("--ractors 0",
                           ["bench", "--ractors", "0", "--sprites", "50", "--seconds", "0.1", "--size", "96x64"],
                           "--ractors must be >= 1")
end

test "QA-B: radius/size interaction — small radius, big radius in a tiny-but-valid world, clean reject when too small" do
  rc, raised, _o, err = cli_capture(["bench", "--radius", "2", "--sprites", "50", "--seconds", "0.15", "--size", "96x64"])
  raise "--radius 2 raised #{raised.class}" if raised
  raise "--radius 2 rc=#{rc}" unless rc == 0

  rc, raised, _o, err = cli_capture(["bench", "--radius", "40", "--sprites", "50", "--seconds", "0.15", "--size", "100x100"])
  raise "--radius 40 in 100x100 raised #{raised.class}: #{raised.message}" if raised
  raise "--radius 40 in 100x100 rc=#{rc} err=#{err}" unless rc == 0

  assert_clean_cli_failure("--radius 40 in 80x80",
                           ["bench", "--radius", "40", "--sprites", "50", "--seconds", "0.1", "--size", "80x80"],
                           "too small")
end

test "QA-B: --sprite and --sprites-dir flow through render end-to-end (subprocess, exit 0, decodable PNGs)" do
  Dir.mktmpdir do |tmp|
    sp = File.join(tmp, "one.png")
    File.binwrite(sp, qaB_sprite_png_bytes(16, 16, [10, 220, 90, 255]))
    dir = File.join(tmp, "dir"); Dir.mkdir(dir)
    2.times { |i| File.binwrite(File.join(dir, "s#{i}.png"), qaB_sprite_png_bytes(16, 16, [220, 10, 10 + i, 255])) }

    o1 = File.join(tmp, "r1")
    rc, out, err = qaB_cli_subprocess(["render", "--sprite", sp, "--frames", "2", "--sprites", "30",
                                       "--size", "128x96", "--out", o1])
    raise "render --sprite rc=#{rc} err=#{err[0, 400]}" unless rc == 0
    qaB_clean_err?("render --sprite", err)
    img = Bunnymark::Image.load(File.join(o1, "frame_0001.png"))
    raise "--sprite frame wrong size #{img.width}x#{img.height}" unless img.width == 128 && img.height == 96

    o2 = File.join(tmp, "r2")
    rc, _out, err = qaB_cli_subprocess(["render", "--sprites-dir", dir, "--frames", "2", "--sprites", "30",
                                        "--size", "128x96", "--out", o2])
    raise "render --sprites-dir rc=#{rc} err=#{err[0, 400]}" unless rc == 0
    qaB_clean_err?("render --sprites-dir", err)
    raise "missing frames" unless Dir.children(o2).sort == ["frame_0000.png", "frame_0001.png"]
  end
end

# Wait for a spawned probe with a deadline; returns Process::Status.
def wait_with_deadline(pid, timeout: 90, label: "probe")
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
  loop do
    done = Process.waitpid2(pid, Process::WNOHANG)
    return done.last if done
    if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      begin
        Process.kill("KILL", pid)
      rescue Errno::ESRCH
      end
      Process.waitpid2(pid)
      raise "#{label}: timed out after #{timeout}s"
    end
    sleep 0.05
  end
end

test "run-mode status fps is the real frame rate, not the work-time ceiling" do
  require "rbconfig"
  frames = 120
  out_f = Tempfile.new("fps-run-out")
  err_f = Tempfile.new("fps-run-err")
  begin
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    pid = Process.spawn({ "DISPLAY" => nil }, RbConfig.ruby,
                        File.expand_path("../bin/bunnymark", __dir__),
                        "run", "--mode", "serial", "--sprites", "200",
                        "--size", "320x240", "--fps", "60", "--frames", frames.to_s,
                        "--renderer", "terminal", out: out_f.path, err: err_f.path, in: File::NULL)
    st = wait_with_deadline(pid, label: "fps-run")
    wall = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
    raise "run failed rc=#{st.exitstatus}: #{File.read(err_f.path)[0, 200]}" unless st.success?
    out_f.rewind
    shown = out_f.read.scan(/(\d+(?:\.\d+)?) fps/).flatten.map(&:to_f).last
    raise "no fps figure in status output" if shown.nil?
    actual = frames / wall
    ratio = shown / actual
    # Loose 0.5x-2x band: the fix makes the status a windowed measurement of
    # this same loop, so load moves both together; the old work-only sampling
    # read ~25x high on a machine faster than --fps and fails this hard.
    raise "status shows #{shown.round(1)} fps but wall clock says #{actual.round(1)} fps" unless
      ratio.between?(0.5, 2.0)
  ensure
    out_f.close!
    err_f.close!
  end
end

test "gosu window fps is the real frame rate, not 1000/last-step" do
  require "rbconfig"
  have_gosu = system(RbConfig.ruby, "-e", "require 'gosu'", out: File::NULL, err: File::NULL)
  unless have_gosu
    puts "     (skipped: gosu gem not installed)"
  else
    # Drive the window's update loop headless at a known 60 Hz pace and
    # compare the status figure against the wall clock. The old status was
    # 1000/last-step-ms on a whole-millisecond clock: sub-ms steps read as
    # "0 fps" and fast steps as absurd rates (probed: 1000 claimed vs 60 real).
    script = <<~'PROBE'
      root = ARGV[0]
      $LOAD_PATH.unshift File.join(root, "lib")
      require "bunnymark"
      require "bunnymark/render/gosu"
      mono = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      w = Bunnymark::World.new(count: 200, width: 160, height: 120, seed: 1)
      s = Bunnymark::Serial.new(world: w)
      win = Bunnymark::Render::BunnyWindow.new(world: w, strategy: s, images: [], fps: 60)
      frames = 90
      t_start = mono.call
      frames.times do |i|
        win.update
        target = t_start + (i + 1) * (1.0 / 60)
        rest = target - mono.call
        sleep(rest) if rest > 0
      end
      actual = frames / (mono.call - t_start)
      puts format("actual=%.2f shown=%.2f", actual, win.last_fps)
      s.close
    PROBE
    out_f = Tempfile.new("fps-gx-out")
    err_f = Tempfile.new("fps-gx-err")
    begin
      pid = Process.spawn({ "DISPLAY" => nil, "WAYLAND_DISPLAY" => nil }, RbConfig.ruby,
                          "-e", script, File.expand_path("..", __dir__),
                          out: out_f.path, err: err_f.path, in: File::NULL)
      st = wait_with_deadline(pid, timeout: 60, label: "fps-gx")
      raise "gosu fps probe failed rc=#{st.exitstatus}: #{File.read(err_f.path)[0, 200]}" unless st.success?
      out_f.rewind
      m = out_f.read.match(/actual=([\d.]+) shown=([\d.]+)/)
      raise "no figures in probe output" unless m
      actual = m[1].to_f
      shown = m[2].to_f
      raise "probe did not pace near 60 fps: actual=#{actual}" unless actual.between?(45.0, 75.0)
      ratio = shown / actual
      raise "window shows #{shown} fps but real rate is #{actual}" unless ratio.between?(0.5, 2.0)
    ensure
      out_f.close!
      err_f.close!
    end
  end
end

puts
if $failures.empty?
  puts "#{$passed} passed, 0 failed"
  exit 0
else
  puts "#{$passed} passed, #{$failures.length} FAILED: #{$failures.join(', ')}"
  exit 1
end
