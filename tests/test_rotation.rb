# Checks where transform_component turns a part.
#
# rotation always turned about the part's bounds centre, which is rarely the
# pivot furniture needs: a backrest leans about its bottom edge, a door swings
# on its hinge line, a leg splays about its top. pivot sets the point, and
# axis with angle turns about one arbitrary direction.
#
# Runs outside SketchUp, against a stand-in part whose corners are carried
# through a real rigid transform, so the bounds it reports are where it went.

$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)

module Geom
  Vector3d = Struct.new(:x, :y, :z)
  Point3d  = Struct.new(:x, :y, :z) do
    def -(other); Geom::Vector3d.new(x - other.x, y - other.y, z - other.z); end
  end

  # p' = m * p + t, with m a 3x3 row-major matrix.
  class Transformation
    attr_reader :m, :t
    def initialize(m, t); @m = m; @t = t; end
    def self.translation(v); new([[1, 0, 0], [0, 1, 0], [0, 0, 1]], [v.x, v.y, v.z]); end

    # Rodrigues, right-handed, as SketchUp's own is.
    def self.rotation(point, vector, angle)
      len = Math.sqrt(vector.x**2 + vector.y**2 + vector.z**2)
      x, y, z = vector.x / len, vector.y / len, vector.z / len
      c, s, k = Math.cos(angle), Math.sin(angle), 1 - Math.cos(angle)
      m = [[c + x * x * k,     x * y * k - z * s, x * z * k + y * s],
           [y * x * k + z * s, c + y * y * k,     y * z * k - x * s],
           [z * x * k - y * s, z * y * k + x * s, c + z * z * k]]
      p = [point.x, point.y, point.z]
      moved = apply(m, p)
      new(m, p.zip(moved).map { |a, b| a - b })
    end

    def self.apply(m, p); m.map { |row| row.zip(p).map { |a, b| a * b }.reduce(:+) }; end
    def call(p); self.class.apply(@m, p).zip(@t).map { |a, b| a + b }; end
    def origin; Geom::Point3d.new(*@t); end
  end
end

module Sketchup
  class Group; end
  class ComponentInstance; end
  class Face; end
end

FakeBounds = Struct.new(:min, :max) do
  def width;  max.x - min.x; end
  def height; max.y - min.y; end
  def depth;  max.z - min.z; end
  def center; Geom::Point3d.new((min.x + max.x) / 2, (min.y + max.y) / 2, (min.z + max.z) / 2); end
end

# A board 40 x 2 x 60 cm standing on the origin, held in inches.
class Part < Sketchup::Group
  SIZE = [40, 2, 60].map { |v| v / 2.54 }
  def initialize; reset; end
  def reset
    @origin = [0.0, 0.0, 0.0]
    @corners = [0, 1].product([0, 1], [0, 1]).map { |c| c.each_with_index.map { |b, i| b * SIZE[i] } }
    @moves = 0
  end
  attr_reader :moves
  def entityID; 7; end
  def name; "backrest"; end
  def valid?; true; end
  def manifold?; true; end
  def volume; SIZE.reduce(:*); end
  def entities; self; end
  def grep(_klass); []; end
  def definition; nil; end
  def transformation; Geom::Transformation.new(nil, @origin); end
  def transform!(t)
    @moves += 1
    @origin = t.call(@origin)
    @corners = @corners.map { |c| t.call(c) }
  end
  def bounds
    lo = (0..2).map { |i| @corners.map { |c| c[i] }.min }
    hi = (0..2).map { |i| @corners.map { |c| c[i] }.max }
    FakeBounds.new(Geom::Point3d.new(*lo), Geom::Point3d.new(*hi))
  end
end

class FakeModel
  def initialize(part); @part = part; end
  def find_entity_by_id(id); id == @part.entityID ? @part : nil; end
end

$failures = 0
def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label} -- #{detail}")
  $failures += 1 unless ok
end

def near?(actual, expected)
  actual.length == expected.length && actual.zip(expected).all? { |a, b| (a - b).abs < 0.01 }
end

def refused(server, part, args, words)
  part.reset
  server.send(:transform_component, { "id" => 7 }.merge(args))
  check("refuses #{args.inspect}", false, "it was accepted")
rescue RuntimeError => e
  check("refuses #{args.inspect}", e.message.include?(words) && part.moves == 0,
        "#{e.message} (moves: #{part.moves})")
end

server = SU_MCP::Server.new
part = Part.new
Sketchup.define_singleton_method(:active_model) { FakeModel.new(part) }

s = Math.sin(10 * Math::PI / 180)
c = Math.cos(10 * Math::PI / 180)

# Front view looks along +Y, so the back is +Y and leaning back is -10 about X.
puts "rotation leans about the back bottom edge through pivot"
after = server.send(:transform_component, "id" => 7, "rotation" => [-10, 0, 0], "pivot" => [0, 2, 0])[:result]
check("the bottom edge stays on the floor", near?(after[:bounds_cm][:min], [0, 2 - 2 * c, 0]),
      after[:bounds_cm].inspect)
check("the top leans back 10 degrees", near?(after[:bounds_cm][:max], [40, 2 + 60 * s, 2 * s + 60 * c]),
      after[:bounds_cm].inspect)
check("the origin turned with it", near?(after[:position_cm], [0, 2 - 2 * c, 2 * s]), after[:position_cm].inspect)

puts "\nthe same lean about one axis, in one call"
part.reset
by_axis = server.send(:transform_component, "id" => 7, "axis" => [1, 0, 0], "angle" => -10,
                      "pivot" => [0, 2, 0])[:result]
check("matches rotation about X", by_axis[:bounds_cm] == after[:bounds_cm], by_axis[:bounds_cm].inspect)

puts "\nwithout pivot, rotation still turns about the bounds centre"
part.reset
centred = server.send(:transform_component, "id" => 7, "rotation" => [0, 0, 180])[:result]
check("a half turn lands on the same footprint", near?(centred[:bounds_cm][:min], [0, 0, 0]) &&
      near?(centred[:bounds_cm][:max], [40, 2, 60]), centred[:bounds_cm].inspect)
check("the origin moved to the far corner", near?(centred[:position_cm], [40, 2, 0]), centred[:position_cm].inspect)

puts "\naxis without pivot turns about the bounds centre too"
part.reset
quarter = server.send(:transform_component, "id" => 7, "rotation" => [0, 0, 90])[:result]
part.reset
spun = server.send(:transform_component, "id" => 7, "axis" => [0, 0, 1], "angle" => 90)[:result]
check("same as rotation about Z", near?(spun[:bounds_cm][:min], [19, -19, 0]) &&
      spun[:bounds_cm] == quarter[:bounds_cm], spun[:bounds_cm].inspect)

puts "\na door swings 90 degrees on its hinge line"
part.reset
door = server.send(:transform_component, "id" => 7, "axis" => [0, 0, 1], "angle" => 90,
                   "pivot" => [40, 0, 0])[:result]
check("swings out from the hinge", near?(door[:bounds_cm][:min], [38, -40, 0]) &&
      near?(door[:bounds_cm][:max], [40, 0, 60]), door[:bounds_cm].inspect)

puts "\npivot is applied after translate, in the same coordinates"
part.reset
moved = server.send(:transform_component, "id" => 7, "translate" => [100, 0, 0],
                    "rotation" => [0, 0, 90], "pivot" => [100, 0, 0])[:result]
check("turned about the moved corner", near?(moved[:bounds_cm][:min], [98, 0, 0]) &&
      near?(moved[:bounds_cm][:max], [100, 40, 60]), moved[:bounds_cm].inspect)

puts "\nbad arguments are refused before anything moves"
refused(server, part, { "translate" => [5, 0, 0], "pivot" => [0, 0, 0] }, "pivot only applies to a turn")
refused(server, part, { "pivot" => [0, 0], "rotation" => [10, 0, 0] }, "pivot must be [x, y, z]")
refused(server, part, { "translate" => [5, 0, 0], "rotation" => [10, "0", 0] }, "rotation must be")
refused(server, part, { "rotation" => [10, 0, 0], "axis" => [1, 0, 0], "angle" => 5 }, "not both")
refused(server, part, { "axis" => [0, 0, 0], "angle" => 5 }, "not all zero")
refused(server, part, { "axis" => [1, 0, 0] }, "axis needs angle")
refused(server, part, { "angle" => 5 }, "angle needs axis")

puts
if $failures.zero?
  puts "All rotation checks passed."
else
  puts "#{$failures} rotation check(s) FAILED."
  exit 1
end
