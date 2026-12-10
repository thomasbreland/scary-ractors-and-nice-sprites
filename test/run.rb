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

puts
if $failures.empty?
  puts "#{$passed} passed, 0 failed"
  exit 0
else
  puts "#{$passed} passed, #{$failures.length} FAILED: #{$failures.join(', ')}"
  exit 1
end
