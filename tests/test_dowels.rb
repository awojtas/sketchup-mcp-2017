# Checks where create_dowel_joint bores and where it puts the dowels, for
# butted boards meeting along each axis.
#
# Runs outside SketchUp: holes are recorded instead of bored, and dowels are
# placed through add_dowel's own transform. Then points are sampled around
# the joint: each one inside either board before must end up in exactly one
# of a board or a dowel, and no dowel may stick out of the boards.

$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)

module Geom
  class Point3d
    attr_reader :x, :y, :z
    def initialize(x, y, z); @x, @y, @z = x.to_f, y.to_f, z.to_f; end
  end

  class Vector3d
    attr_reader :x, :y, :z
    def initialize(x, y, z); @x, @y, @z = x.to_f, y.to_f, z.to_f; end
  end

  class Transformation
    attr_reader :origin, :axes
    def self.axes(origin, x, y, z)
      t = new
      t.instance_variable_set(:@origin, origin)
      t.instance_variable_set(:@axes, [x, y, z])
      t
    end
  end
end

class FakeModel
  attr_reader :operations
  def initialize; @operations = []; end
  def start_operation(name, *); @operations << [:start, name]; end
  def commit_operation; @operations << [:commit]; end
  def abort_operation; @operations << [:abort]; end
  def active_entities; $placed; end
end

class Board
  attr_reader :entityID, :min, :max, :cuts
  def initialize(id, min, max)
    @entityID = id
    @min = min.map(&:to_f)
    @max = max.map(&:to_f)
    @cuts = []
  end

  def definition; @definition ||= Struct.new(:name, :instances).new("Board", [self]); end
  def parent; nil; end

  def cut(points, depth)
    axis = (0..2).find { |i| points.map { |p| p[i] }.uniq.length == 1 }
    plane = points[0][axis]
    from_low = (plane - @min[axis]).abs < 1e-6
    unless from_low || (plane - @max[axis]).abs < 1e-6
      raise "profile is not on a face of board #{@entityID}: #{points.inspect}"
    end
    raise "hole goes out the far side" if depth > @max[axis] - @min[axis] + 1e-6
    span = from_low ? [plane, plane + depth] : [plane - depth, plane]
    @cuts << { :axis => axis, :span => span, :flat => (0..2).to_a - [axis], :points => points, :depth => depth }
  end

  def inside?(point)
    (0..2).all? { |i| point[i].between?(@min[i], @max[i]) }
  end

  def solid_at?(point)
    inside?(point) && @cuts.none? do |c|
      point[c[:axis]].between?(*c[:span]) && in_polygon?(point, c[:points], *c[:flat])
    end
  end

  def volume
    whole = (0..2).inject(1.0) { |v, i| v * (@max[i] - @min[i]) }
    whole - @cuts.inject(0.0) { |v, c| v + polygon_area(c[:points], *c[:flat]) * c[:depth] }
  end
end

def polygon_edges(points)
  points.each_index.map { |i| [points[i], points[(i + 1) % points.length]] }
end

def polygon_area(points, u, v)
  polygon_edges(points).inject(0.0) { |a, (p, q)| a + p[u] * q[v] - q[u] * p[v] }.abs / 2.0
end

def in_polygon?(point, points, u, v)
  polygon_edges(points).count do |p, q|
    (p[v] > point[v]) != (q[v] > point[v]) &&
      point[u] < (q[u] - p[u]) * (point[v] - p[v]) / (q[v] - p[v]) + p[u]
  end.odd?
end

# The dowel definition as dowel_definition draws it: the hole polygon in its
# own x-y, standing from z = 0 to z = length.
DowelDef = Struct.new(:name, :radius, :length)

class Dowel
  @@next = 100
  attr_reader :entityID, :points, :axis, :low, :high
  def initialize(definition, t)
    @entityID = (@@next += 1)
    to_cm = lambda { |v| [v.x, v.y, v.z].map { |c| c * 2.54 } }
    o = to_cm.call(t.origin)
    x, y, z = t.axes.map { |v| [v.x, v.y, v.z] }
    # A left-handed set would place a mirrored instance, which samples the
    # same since the polygon is symmetric.
    cross = [x[1] * y[2] - x[2] * y[1], x[2] * y[0] - x[0] * y[2], x[0] * y[1] - x[1] * y[0]]
    raise "dowel placed mirrored: axes #{t.axes.inspect}" unless cross == z
    r = definition.radius
    at = lambda { |lx, ly, lz| (0..2).map { |i| o[i] + lx * x[i] + ly * y[i] + lz * z[i] } }
    @points = (0...SU_MCP::Server::ROUND_SEGMENTS).map do |k|
      a = 2 * Math::PI * k / SU_MCP::Server::ROUND_SEGMENTS
      at.call(r * Math.cos(a), r * Math.sin(a), 0)
    end
    top = at.call(0, 0, definition.length)
    @axis = (0..2).find { |i| (top[i] - o[i]).abs > 1e-9 }
    @low, @high = [o[@axis], top[@axis]].sort
    corners = @points + @points.map { |p| q = p.dup; q[@axis] = top[@axis]; q }
    @min = (0..2).map { |i| corners.map { |c| c[i] }.min }
    @max = (0..2).map { |i| corners.map { |c| c[i] }.max }
  end
  attr_reader :min, :max

  def solid_at?(point)
    point[@axis].between?(@low, @high) && in_polygon?(point, @points, *((0..2).to_a - [@axis]))
  end

  def volume
    polygon_area(@points, *((0..2).to_a - [@axis])) * (@high - @low)
  end
end

class Placed < Array
  def add_instance(definition, t)
    d = Dowel.new(definition, t)
    self << d
    d
  end
end

$failures = 0
def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label} -- #{detail}")
  $failures += 1 unless ok
end

$server = SU_MCP::Server.new
class << $server
  attr_accessor :boards, :skip_cut, :shift_dowel
  def resolve_solid(_model, id, _role); boards[id.to_i]; end
  def world_bounds_cm(e); { :min => e.min, :max => e.max }; end
  def apply_joint_cut(board, points, depth)
    return if skip_cut == board.entityID
    board.cut(points, depth)
  end
  def solid_stats(e); { :manifold => true, :volume_cm3 => e.volume }; end
  def dowel_definition(_model, diameter, length, kind = "Dowel")
    DowelDef.new("#{kind} #{diameter}x#{length}", diameter / 2.0, length)
  end
  def add_dowel(entities, definition, origin, axis, across, side)
    origin = origin.dup
    origin[axis] += shift_dowel.to_f
    super(entities, definition, origin, axis, across, side)
  end
end
$model = FakeModel.new
Sketchup.define_singleton_method(:active_model) { $model }

def dowel(board1, board2, options = {})
  $placed = Placed.new
  a = Board.new(1, *board1)
  b = Board.new(2, *board2)
  $server.boards = { 1 => a, 2 => b }
  result = $server.send(:create_dowel_joint, { "board1_id" => "1", "board2_id" => "2" }.merge(options))
  [a, b, result[:result]]
end

BASE = { "count" => 3, "diameter" => 0.8, "depth_into_second" => 3 }.freeze

# Samples a box around the joint: every point that was in a board must now be
# in exactly one of the bored boards and the dowels, and every other point in
# none of them.
def works(label, board1, board2, options = {})
  a, b, result = dowel(board1, board2, BASE.merge(options))
  lo = (0..2).map { |i| [a.min[i], b.min[i]].min }
  hi = (0..2).map { |i| [a.max[i], b.max[i]].max }
  steps = 41
  wrong = (0...steps**3).count do |n|
    point = [n % steps, n / steps % steps, n / steps / steps].each_with_index.map do |s, i|
      lo[i] + (hi[i] - lo[i]) * (s + 0.4871) / steps
    end
    was = a.inside?(point) || b.inside?(point)
    now = [a, b].count { |x| x.solid_at?(point) } + $placed.count { |d| d.solid_at?(point) }
    now != (was ? 1 : 0)
  end
  check("#{label}: every point is in exactly one board or dowel", wrong.zero?, "#{wrong} of #{steps**3} are not")
  count = (options["count"] || BASE["count"])
  # A plug is placed, and its counterbore cut into board1, for each dowel.
  each = options["plug_diameter"] ? 2 : 1
  check("#{label}: #{count} dowels, each through both boards' holes",
        $placed.length == count * each && a.cuts.length == count * each && b.cuts.length == count,
        [$placed.length, a.cuts.length, b.cuts.length].inspect)
  check("#{label}: committed", $model.operations.last == [:commit], $model.operations.last.inspect)
  [a, b, result]
rescue StandardError => e
  check(label, false, "#{e.message}\n#{e.backtrace.first(3).join("\n")}")
  nil
end

def refused(label, board1, board2, options, pattern)
  $model.operations.clear
  dowel(board1, board2, BASE.merge(options))
  check("#{label}: refused", false, "it was bored")
rescue StandardError => e
  check("#{label}: refused", e.message =~ pattern, e.message)
  check("#{label}: nothing left behind", $model.operations.last != [:commit] && $placed.empty? ||
        $model.operations.last == [:abort], $model.operations.inspect)
end

# A frame corner as in the issue: board2's end against board1's inside face.
front = [[0, 0, 0], [30, 1.9, 14]]
side  = [[0, 1.9, 0], [1.9, 21.9, 14]]

puts "the corner from the issue"
_, _, result = works("three through-dowels", front, side, "through_first" => true)
if result
  check("through_first bores right through board1",
        result[:depth_into_first_cm] == 1.9 && result[:dowels][:length_cm] == 4.9, result.inspect)
  check("dowels run along y, spaced along z", result[:axis] == "y" && result[:across] == "z", result.inspect)
  check("the dowel ends are flush with board1's outer face",
        $placed.all? { |d| (d.low - 0.0).abs < 1e-9 }, $placed.map(&:low).inspect)
  check("evenly spaced across the joint",
        $placed.map { |d| ((d.min[2] + d.max[2]) / 2.0).round(6) } == [14 / 6.0, 7.0, 14 * 5 / 6.0].map { |v| v.round(6) },
        $placed.map(&:min).inspect)
  check("centred on the thickness", $placed.all? { |d| ((d.min[0] + d.max[0]) / 2.0 - 0.95).abs < 1e-9 },
        $placed.map(&:min).inspect)
  check("the result lists the dowel ids", result[:dowels][:ids] == $placed.map(&:entityID), result[:dowels].inspect)
end

_, _, result = works("blind, default depth", front, side)
if result
  check("defaults to two thirds of board1's thickness, to 0.1 mm, when that is shallower",
        result[:depth_into_first_cm] == 1.27 && !result[:through_first], result.inspect)
  check("blind holes stop inside board1", $placed.all? { |d| d.low > 0.6 }, $placed.map(&:low).inspect)
end
_, _, result = works("blind, depth_into_first", front, side, "depth_into_first" => 1.0)
check("depth_into_first is used", result && result[:depth_into_first_cm] == 1.0, result.inspect)
_, _, result = works("blind, default depth from depth_into_second", [[0, 0, 0], [30, 6, 14]],
                     [[0, 6, 0], [6, 26, 14]], "depth_into_second" => 2)
check("defaults to depth_into_second when that is shallower", result && result[:depth_into_first_cm] == 2.0,
      result.inspect)

puts "\nplugs over blind dowels"
PLUGS = { "plug_diameter" => 1.0, "plug_depth" => 0.5 }.freeze
_, _, result = works("three plugged dowels", front, side, PLUGS)
if result
  plugs = $placed.last(3)
  check("the plugs are flush with board1's outer face",
        plugs.all? { |d| d.low.abs < 1e-9 && (d.high - 0.5).abs < 1e-9 }, plugs.map { |d| [d.low, d.high] }.inspect)
  check("each plug is centred over its dowel",
        plugs.zip($placed.first(3)).all? { |p, d| [0, 2].all? { |i| ((p.min[i] + p.max[i]) - (d.min[i] + d.max[i])).abs < 1e-9 } },
        plugs.map(&:min).inspect)
  check("the dowels stay blind, below the plugs", $placed.first(3).all? { |d| d.low > 0.5 }, $placed.map(&:low).inspect)
  check("the result lists the plugs",
        result[:plugs] && result[:plugs][:definition] == "Dowel plug 1.0x0.5" && result[:plugs][:diameter_cm] == 1.0 &&
          result[:plugs][:depth_cm] == 0.5 && result[:plugs][:ids] == plugs.map(&:entityID),
        result[:plugs].inspect)
end
_, _, result = works("unplugged", front, side)
check("no plugs unless asked", result && !result.key?(:plugs), result.inspect)

puts "\nevery axis, both sides, both spacing directions"
(0..2).each do |axis|
  [1, -1].each do |toward|
    ((0..2).to_a - [axis]).each do |across|
      size1 = [20.0, 20.0, 20.0]
      size1[axis] = 2.0
      size2 = [20.0, 20.0, 20.0]
      size2[axis] = 10.0
      other = ((0..2).to_a - [axis, across])[0]
      size1[other] = size2[other] = 2.5
      min1 = [0.0, 0.0, 0.0]
      min2 = [0.0, 0.0, 0.0]
      min2[axis] = toward > 0 ? 2.0 : -10.0
      b1 = [min1, min1.zip(size1).map { |m, s| m + s }]
      b2 = [min2, min2.zip(size2).map { |m, s| m + s }]
      label = "board2 #{toward > 0 ? 'above' : 'below'} on #{%w[x y z][axis]}, spaced along #{%w[x y z][across]}"
      works("#{label}, through", b1, b2, "through_first" => true, "across" => %w[x y z][across])
      works("#{label}, blind", b1, b2, "across" => %w[x y z][across])
      works("#{label}, plugged", b1, b2, PLUGS.merge("across" => %w[x y z][across]))
    end
  end
end

puts "\nthe result summarises each board unless verbose"
_, _, result = dowel(front, side, BASE)
board = result[:boards][0]
check("no before or after", !board.key?(:before) && !board.key?(:after), board.keys.inspect)
check("removed, manifold and volume", board[:removed_cm3] > 0 && board[:manifold] == true && board[:volume_cm3],
      board.inspect)
_, _, result = dowel(front, side, BASE.merge("verbose" => true))
check("verbose: before and after", result[:boards][0][:before] && result[:boards][0][:after],
      result[:boards][0].keys.inspect)

puts "\nrefused before anything is bored"
refused("boards that overlap", front, [[0, 1.0, 0], [1.9, 21.9, 14]], {}, /overlap/)
refused("boards with a gap", front, [[0, 2.5, 0], [1.9, 21.9, 14]], {}, /do not touch/)
refused("boards meeting at an edge", front, [[30, 1.9, 0], [31.9, 21.9, 14]], {}, /along an edge/)
refused("a dowel wider than the joint", front, side, { "diameter" => 2.0 }, /does not fit/)
refused("too many dowels", front, side, { "count" => 20 }, /side by side/)
refused("holes breaking out of board2", front, side, { "depth_into_second" => 20 }, /break out of board2/)
refused("a blind hole breaking out of board1", front, side, { "depth_into_first" => 1.9 }, /break out of board1/)
refused("depth_into_first with through_first", front, side,
        { "depth_into_first" => 1, "through_first" => true }, /leave depth_into_first out/)
refused("no dowels", front, side, { "count" => 0 }, /count must be/)
refused("a fraction of a dowel", front, side, { "count" => 2.5 }, /count must be/)
refused("no diameter", front, side, { "diameter" => nil }, /diameter is required/)
refused("a negative depth", front, side, { "depth_into_second" => -1 }, /greater than 0/)
refused("spaced along the dowels", front, side, { "across" => "y" }, /across cannot be y/)
refused("an unknown argument", front, side, { "plugs" => true }, /unknown argument\(s\): plugs/)
refused("plugs over through-dowels", front, side, PLUGS.merge("through_first" => true), /through_first/)
refused("a plug with no depth", front, side, { "plug_diameter" => 1.0 }, /plug_depth/)
refused("a plug depth with no diameter", front, side, { "plug_depth" => 0.5 }, /plug_diameter/)
refused("a plug no wider than its dowel", front, side, PLUGS.merge("plug_diameter" => 0.8), /wider than the dowel/)
refused("a counterbore meeting the dowel hole", front, side, PLUGS.merge("depth_into_first" => 1.5), /meet/)
refused("a plug wider than the joint", front, side, PLUGS.merge("plug_diameter" => 2.0), /does not fit/)
refused("plugs too close together", front, side, PLUGS.merge("count" => 10, "plug_diameter" => 1.5), /side by side/)

# Holes in a shared board go into every copy, dowels only into this joint.
shared_board = Board.new(1, *front)
shared_board.definition.instances << Struct.new(:entityID).new(9)
begin
  $placed = Placed.new
  $server.boards = { 1 => shared_board, 2 => Board.new(2, *side) }
  $server.send(:create_dowel_joint, { "board1_id" => "1", "board2_id" => "2", "all_instances" => true }.merge(BASE))
  check("all_instances on a shared board: refused", false, "it was bored")
rescue StandardError => e
  check("all_instances on a shared board: refused",
        e.message.include?("dowels go only into this joint") && shared_board.cuts.empty?, e.message)
end

puts "\nchecked before commit"
$server.skip_cut = 2
refused("a board that lost no material", front, side, {}, /board2 #2 lost 0.0 cm3/)
$server.skip_cut = nil
$server.shift_dowel = 5
refused("dowels placed outside their holes", front, side, {}, /came out at/)
$server.shift_dowel = nil

puts "\ndispatch"
$placed = Placed.new
$server.boards = { 1 => Board.new(1, *front), 2 => Board.new(2, *side) }
resp = $server.send(:handle_tool_call, "params" => { "name" => "create_dowel_joint",
                    "arguments" => { "board1_id" => 1, "board2_id" => 2 }.merge(BASE) }, "id" => 1)
check("create_dowel_joint is dispatched", resp[:error].nil? && $placed.length == 3, resp.inspect)

puts "\none definition per dowel size"
Defs = Struct.new(:by_name) do
  def [](name); by_name[name]; end
  def add(name); raise "added #{name}"; end
end
existing = Struct.new(:name, :entities, :bounds).new("Dowel 8x40mm", [1],
                                                     Struct.new(:width, :height, :depth).new(0.8 / 2.54, 0.8 / 2.54, 4.0 / 2.54))
model = Struct.new(:definitions).new(Defs.new({ "Dowel 8x40mm" => existing }))
real = SU_MCP::Server.new
check("an existing dowel of that size is reused",
      real.send(:dowel_definition, model, 0.8, 4.0).equal?(existing))
# Lengths from the default depth can differ below 0.1 mm. The names must too,
# or the second is refused as a clash with the first.
begin
  real.send(:dowel_definition, Struct.new(:definitions).new(Defs.new({})), 0.8, 4.2667)
  check("the name carries the length to 0.01 mm", false, "nothing was added")
rescue StandardError => e
  check("the name carries the length to 0.01 mm", e.message == "added Dowel 8x42.67mm", e.message)
end
begin
  real.send(:dowel_definition, Struct.new(:definitions).new(Defs.new({ "Dowel 8x40.5mm" => existing })), 0.8, 4.05)
  check("a different part under a dowel's name is refused", false, "it was reused")
rescue StandardError => e
  check("a different part under a dowel's name is refused", e.message.include?("Rename it first"), e.message)
end

begin
  real.send(:dowel_definition, Struct.new(:definitions).new(Defs.new({})), 1.0, 0.5, "Dowel plug")
  check("plugs get their own definition", false, "nothing was added")
rescue StandardError => e
  check("plugs get their own definition", e.message == "added Dowel plug 10x5mm", e.message)
end

puts "\n#{$failures.zero? ? 'ALL TESTS PASSED' : "#{$failures} FAILURE(S)"}"
exit($failures.zero? ? 0 : 1)
