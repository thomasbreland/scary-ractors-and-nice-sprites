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

puts
if $failures.empty?
  puts "#{$passed} passed, 0 failed"
  exit 0
else
  puts "#{$passed} passed, #{$failures.length} FAILED: #{$failures.join(', ')}"
  exit 1
end
