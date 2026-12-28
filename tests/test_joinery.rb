# Checks where the joinery tools cut, for the ways boards actually meet.
#
# Runs outside SketchUp: the cuts are recorded instead of made, then checked
# by sampling points in the overlap. Each must be left in exactly one board.
# scripts/verify_joinery.py checks the real geometry in a running SketchUp.

$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)

class FakeModel
  def start_operation(*); end
  def commit_operation; end
  def abort_operation; end
end

class Board
  attr_reader :entityID, :min, :max, :cuts
  def initialize(id, position, size)
    @entityID = id
    @min = position.map(&:to_f)
    @max = position.zip(size).map { |p, s| (p + s).to_f }
    @cuts = []
  end

  def definition; @definition ||= Struct.new(:name, :instances).new("Board", [self]); end
  def parent; nil; end

  # A cut is a flat profile on one of the board's faces, pushed inward.
  def cut(points, depth)
    axis = (0..2).find { |i| points.map { |p| p[i] }.uniq.length == 1 }
    plane = points[0][axis]
    from_low = (plane - @min[axis]).abs < 1e-6
    unless from_low || (plane - @max[axis]).abs < 1e-6
      raise "profile is not on a face of board #{@entityID}: #{points.inspect}"
    end
    raise "cut goes out the far side" if depth > @max[axis] - @min[axis] + 1e-6
    span = from_low ? [plane, plane + depth] : [plane - depth, plane]
    @cuts << { :axis => axis, :span => span, :flat => (0..2).to_a - [axis], :points => points, :depth => depth }
  end

  def solid_at?(point)
    @cuts.none? do |c|
      point[c[:axis]].between?(*c[:span]) && inside?(point, c[:points], *c[:flat])
    end
  end

  def volume
    whole = (0..2).inject(1.0) { |v, i| v * (@max[i] - @min[i]) }
    whole - @cuts.inject(0.0) { |v, c| v + area(c[:points], *c[:flat]) * c[:depth] }
  end

  private

  def edges(points)
    points.each_index.map { |i| [points[i], points[(i + 1) % points.length]] }
  end

  def area(points, u, v)
    edges(points).inject(0.0) { |a, (p, q)| a + p[u] * q[v] - q[u] * p[v] }.abs / 2.0
  end

  def inside?(point, points, u, v)
    edges(points).count do |p, q|
      (p[v] > point[v]) != (q[v] > point[v]) &&
        point[u] < (q[u] - p[u]) * (point[v] - p[v]) / (q[v] - p[v]) + p[u]
    end.odd?
  end
end

$failures = 0
def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label} -- #{detail}")
  $failures += 1 unless ok
end

$server = SU_MCP::Server.new
class << $server
  attr_accessor :boards
  def resolve_solid(_model, id, _role); boards[id.to_i]; end
  def world_bounds_cm(board); { :min => board.min, :max => board.max }; end
  def apply_joint_cut(board, points, depth); board.cut(points, depth); end
  def solid_stats(board); { :manifold => true, :volume_cm3 => board.volume }; end
end
model = FakeModel.new
Sketchup.define_singleton_method(:active_model) { model }

def joint(tool, ids, board1, board2, options = {})
  a = Board.new(1, *board1)
  b = Board.new(2, *board2)
  $server.boards = { 1 => a, 2 => b }
  result = $server.send(tool, { ids[0] => "1", ids[1] => "2" }.merge(options))
  [a, b, result[:result]]
end

FINGER   = [:create_finger_joint, %w[board1_id board2_id]]
MORTISE  = [:create_mortise_tenon, %w[mortise_id tenon_id]]
DOVETAIL = [:create_dovetail, %w[tail_id pin_id]]

def works(label, tool, board1, board2, axis, options = {})
  a, b, result = joint(tool[0], tool[1], board1, board2, options)
  min = (0..2).map { |i| [a.min[i], b.min[i]].max }
  max = (0..2).map { |i| [a.max[i], b.max[i]].min }
  steps = 17
  wrong = (0...steps**3).count do |n|
    point = [n % steps, n / steps % steps, n / steps / steps].each_with_index.map do |s, i|
      min[i] + (max[i] - min[i]) * (s + 0.4871) / steps
    end
    a.solid_at?(point) == b.solid_at?(point)
  end
  check("#{label}: every point is in exactly one board", wrong.zero?, "#{wrong} of #{steps**3} are not")
  check("#{label}: both boards are cut", !a.cuts.empty? && !b.cuts.empty?)
  check("#{label}: meets along #{axis}", result[:axis] == axis, result[:axis])
rescue StandardError => e
  check(label, false, e.message)
end

def refused(label, tool, board1, board2)
  joint(tool[0], tool[1], board1, board2)
  check("#{label}: refused", false, "it was cut")
rescue StandardError
  check("#{label}: refused", true)
end

puts "end to end"
left, right = [[0, 40, 0], [30, 1.9, 14]], [[28.1, 40, 0], [30, 1.9, 14]]
works("finger", FINGER, left, right, "x")
works("dovetail", DOVETAIL, left, right, "x")
works("dovetail, tails on the other board", DOVETAIL, right, left, "x")
works("mortise", MORTISE, left, right, "x")

puts "\nbox corners"
long = [[0, 0, 0], [30, 1.9, 14]]
{ "near right" => [28.1, 0, 0], "near left" => [0, 0, 0],
  "far right" => [28.1, -18.1, 0], "far left" => [0, -18.1, 0] }.each do |corner, at|
  side = [at, [1.9, 20, 14]]
  works("finger, #{corner}", FINGER, long, side, "x")
  works("finger, #{corner}, boards swapped", FINGER, side, long, "y")
  works("dovetail, #{corner}", DOVETAIL, long, side, "x")
  works("dovetail, #{corner}, tails on the side", DOVETAIL, side, long, "y")
end
works("finger, short side", FINGER, long, [[28.1, 0, 0], [1.9, 5, 14]], "x")
works("finger, upright corner", FINGER, [[0, 0, 0], [30, 14, 1.9]], [[28.1, 0, 0], [1.9, 14, 20]], "x")

puts "\nrail into post"
post = [[50, 0, 0], [4.2, 4.2, 40]]
{ "middle" => 16, "near the top" => 30, "flush with the top" => 32, "at the foot" => 0 }.each do |where, z|
  works("rail #{where}", MORTISE, post, [[22, 1.1, z], [30, 2, 8]], "x")
end
works("rail from the other side", MORTISE, post, [[52.2, 1.1, 30], [30, 2, 8]], "x")
works("rail right through the post", MORTISE, post, [[24.2, 1.1, 30], [30, 2, 8]], "x")
works("rail flush with the post's face", MORTISE, post, [[22, 0, 30], [30, 2, 8]], "x")

puts "\nthe result summarises each board unless verbose"
[FINGER, MORTISE, DOVETAIL].each do |tool|
  _, _, result = joint(tool[0], tool[1], left, right)
  board = result[:boards][0]
  check("#{tool[0]}: no before or after", !board.key?(:before) && !board.key?(:after), board.keys.inspect)
  check("#{tool[0]}: removed, manifold and volume",
        board[:removed_cm3] && board[:manifold] == true && board[:volume_cm3], board.inspect)
  _, _, result = joint(tool[0], tool[1], left, right, "verbose" => true)
  board = result[:boards][0]
  check("#{tool[0]}, verbose: before and after", board[:before] && board[:after], board.keys.inspect)
end

puts "\nboards that don't make a joint"
refused("boards that never touch", FINGER, [[0, 0, 0], [10, 10, 2]], [[40, 0, 0], [10, 10, 2]])
refused("one inside the other", FINGER, [[0, 0, 0], [40, 10, 2]], [[10, 0, 0], [10, 10, 2]])
refused("two rails crossing", MORTISE, [[0, 0, 0], [40, 4, 4]], [[18, -18, 0], [4, 40, 4]])

# A profile drawn the opposite way round to its face, and sharing an edge with
# it, does not split the face in SketchUp. Both orders must come out matching.
class Point
  attr_reader :x, :y, :z
  def initialize(x, y, z); @x, @y, @z = x, y, z; end
  def distance_to_plane(plane); [x, y, z][plane[0]] - plane[1]; end
end
module Geom
  Vector3d = Struct.new(:x, :y, :z) do
    def %(other); x * other.x + y * other.y + z * other.z; end
  end
end
module Sketchup
  Face = Struct.new(:plane, :normal)
end
class FaceList < Array
  def add_face(points); points; end
end

puts "\nprofiles run the same way round as their face"
(0..2).each do |axis|
  u, v = [0, 1, 2] - [axis]
  [[0, -1], [10, 1]].each do |plane, out|
    normal = [0, 0, 0]
    normal[axis] = out
    face = Sketchup::Face.new([axis, plane], Geom::Vector3d.new(*normal))
    loop1 = [[0, 3], [3, 3], [3, 7], [0, 7]].map do |cu, cv|
      c = [0, 0, 0]
      c[axis], c[u], c[v] = plane, cu, cv
      Point.new(*c)
    end
    [loop1, loop1.reverse].each_with_index do |points, i|
      drawn = $server.send(:draw_profile, FaceList.new([face]), points)
      p, q, r = drawn
      a = [q.x - p.x, q.y - p.y, q.z - p.z]
      b = [r.x - q.x, r.y - q.y, r.z - q.z]
      cross = [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]]
      check("#{%w[x y z][axis]}=#{plane}, order #{i + 1}", cross[axis] * out > 0, cross.inspect)
    end
  end
end

puts "\n#{$failures.zero? ? 'ALL TESTS PASSED' : "#{$failures} FAILURE(S)"}"
exit($failures.zero? ? 0 : 1)
