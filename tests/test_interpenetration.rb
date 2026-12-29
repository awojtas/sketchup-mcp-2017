# Checks check_model finds closed parts that share volume (#60) and leaves
# parts that merely touch alone.
#
# - a tenon running 2 mm past the bottom of its mortise is reported, with
#   the overrun's extent, although no face pair is coplanar;
# - the same tenon seated exactly is not;
# - parts placed through each other, buried one inside another, or
#   duplicated in place are reported;
# - parts stacked face to face, or apart, are not.
#
# Runs outside SketchUp, against axis-aligned stand-ins: every face is a
# rectangle, optionally with rectangular holes, and transforms are
# translations.

$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)

module Geom
  class Point3d
    attr_reader :x, :y, :z
    def initialize(x, y, z); @x = x.to_f; @y = y.to_f; @z = z.to_f; end
    def to_a; [x, y, z]; end
    def transform(t); Point3d.new(x + t.offset[0], y + t.offset[1], z + t.offset[2]); end
  end

  class Vector3d
    attr_reader :x, :y, :z
    def initialize(x, y, z); @x = x.to_f; @y = y.to_f; @z = z.to_f; end
  end

  class Transformation
    attr_reader :offset
    def initialize(offset = [0, 0, 0]); @offset = offset.map(&:to_f); end
    def *(other); Transformation.new((0..2).map { |i| offset[i] + other.offset[i] }); end
    def inverse; Transformation.new(offset.map { |v| -v }); end
  end

end

module Sketchup
  class Face
    PointUnknown = 0
    PointInside = 1
    PointOnVertex = 2
    PointOnEdge = 4
    PointOutside = 16
    PointNotOnPlane = 32
  end
  class Edge; end
  class Group; end
  class ComponentInstance; end
end

Vertex = Struct.new(:position)

class RectFace < Sketchup::Face
  EPS = 1e-9
  # axis: the axis the face is perpendicular to, at `at`; sign: which way it
  # faces. lo and hi span the other two axes in order; holes likewise.
  def initialize(axis, at, sign, lo, hi, holes = [])
    @axis = axis; @at = at.to_f; @sign = sign; @lo = lo; @hi = hi; @holes = holes
    @others = [0, 1, 2] - [axis]
  end

  def normal
    n = [0, 0, 0]; n[@axis] = @sign
    Geom::Vector3d.new(*n)
  end

  def vertices
    p = [0, 0, 0]; p[@axis] = @at; p[@others[0]] = @lo[0]; p[@others[1]] = @lo[1]
    [Vertex.new(Geom::Point3d.new(*p))]
  end

  Loop = Struct.new(:vertices)

  # Wound so Newell's method gives back `normal`.
  def outer_loop
    ring = corners(@lo, @hi)
    flip = (@axis == 1 ? -1 : 1) != @sign
    Loop.new((flip ? ring.reverse : ring).map { |c| Vertex.new(Geom::Point3d.new(*c)) })
  end

  def edges
    @edges ||= ([[@lo, @hi]] + @holes).flat_map do |lo, hi|
      ring = corners(lo, hi)
      ring.each_with_index.map { |c, i| SegEdge.new(c, ring[(i + 1) % 4]) }
    end
  end

  def classify_point(pt)
    c = pt.to_a
    return PointNotOnPlane if (c[@axis] - @at).abs > 1e-6
    uv = @others.map { |i| c[i] }
    @holes.each do |hlo, hhi|
      case rect(uv, hlo, hhi)
      when :in then return PointOutside
      when :edge then return PointOnEdge
      when :vertex then return PointOnVertex
      end
    end
    { in: PointInside, edge: PointOnEdge, vertex: PointOnVertex, out: PointOutside }[rect(uv, @lo, @hi)]
  end

  private

  def corners(lo, hi)
    [[lo[0], lo[1]], [hi[0], lo[1]], [hi[0], hi[1]], [lo[0], hi[1]]].map do |u, v|
      c = [0, 0, 0]; c[@axis] = @at; c[@others[0]] = u; c[@others[1]] = v
      c
    end
  end

  def rect(uv, lo, hi)
    return :out if (0..1).any? { |i| uv[i] < lo[i] - EPS || uv[i] > hi[i] + EPS }
    on = (0..1).count { |i| (uv[i] - lo[i]).abs <= EPS || (uv[i] - hi[i]).abs <= EPS }
    [:in, :edge, :vertex][on]
  end
end

class SegEdge < Sketchup::Edge
  attr_reader :start, :end
  attr_accessor :faces
  def key; [start.position.to_a, self.end.position.to_a].sort; end
  def initialize(a, b); @start = Vertex.new(Geom::Point3d.new(*a)); @end = Vertex.new(Geom::Point3d.new(*b)); end
end

class Part < Sketchup::Group
  attr_reader :entityID, :name, :entities, :transformation
  def initialize(id, name, origin, faces, edges)
    @entityID = id; @name = name; @entities = faces + edges
    @transformation = Geom::Transformation.new(origin)
    # Each face's edges learn every face that shares them, as SketchUp's do.
    by_key = Hash.new { |h, k| h[k] = [] }
    faces.each { |f| f.edges.each { |e| by_key[e.key] << f } }
    faces.each { |f| f.edges.each { |e| e.faces = by_key[e.key] } }
  end
  # Like SketchUp's, false for a part holding a sub-group, closed or not.
  def manifold?; @entities.none? { |e| e.is_a?(Sketchup::Group) }; end
end

# A group holding only other groups: never a solid itself.
class Assembly < Part
  def initialize(id, origin, children); super(id, "Assembly", origin, [], []); @entities = children; end
  def manifold?; false; end
end

def box_edges(lo, hi)
  edges = []
  [0, 1, 2].each do |axis|
    others = [0, 1, 2] - [axis]
    [lo[others[0]], hi[others[0]]].each do |u|
      [lo[others[1]], hi[others[1]]].each do |v|
        a = [0, 0, 0]; b = [0, 0, 0]
        a[axis] = lo[axis]; b[axis] = hi[axis]
        a[others[0]] = b[others[0]] = u
        a[others[1]] = b[others[1]] = v
        edges << SegEdge.new(a, b)
      end
    end
  end
  edges
end

# holed_x: rectangular holes in the +X face.
def box_faces(size, holed_x = [])
  [0, 1, 2].flat_map do |axis|
    others = [0, 1, 2] - [axis]
    hi = others.map { |i| size[i] }
    [RectFace.new(axis, 0, -1, [0, 0], hi),
     RectFace.new(axis, size[axis], 1, [0, 0], hi, axis == 0 ? holed_x : [])]
  end
end

def box(id, name, origin, size)
  Part.new(id, name, origin, box_faces(size), box_edges([0, 0, 0], size))
end

# A 4 x 4 x 10 stile with a mortise cut into its +X face: 2 deep, 2 wide
# (y 1..3) and 2 high (z 4..6).
def mortised_stile(id)
  size = [4, 4, 10]
  faces = box_faces(size, [[[1, 4], [3, 6]]])
  faces << RectFace.new(0, 2, 1, [1, 4], [3, 6])       # mortise bottom
  faces << RectFace.new(1, 1, 1, [2, 4], [4, 6])       # its walls face into it
  faces << RectFace.new(1, 3, -1, [2, 4], [4, 6])
  faces << RectFace.new(2, 4, 1, [2, 1], [4, 3])
  faces << RectFace.new(2, 6, -1, [2, 1], [4, 3])
  Part.new(id, "Stile", [0, 0, 0], faces,
           box_edges([0, 0, 0], size) + box_edges([2, 1, 4], [4, 3, 6]))
end

FakeModel = Struct.new(:entities)

$failures = 0
def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label} -- #{detail}")
  $failures += 1 unless ok
end

server = SU_MCP::Server.new
scan = lambda do |*parts|
  server.send(:interpenetrations, FakeModel.new(parts))
end

two_mm = 0.2 / 2.54

# A 2 x 2 tenon on a rail 8 long, seated exactly in the mortise.
seated = scan.call(mortised_stile(1), box(2, "Rail", [2, 1, 4], [8, 2, 2]))
check("a tenon seated in its mortise is not reported",
      seated[:pairs].empty? && seated[:checked] == 1, seated.inspect)

# The same tenon 2 mm too long: its end runs into the stile past the
# mortise bottom, and no face of it is coplanar with a face of the stile.
long = scan.call(mortised_stile(1), box(2, "Rail", [2 - two_mm, 1, 4], [8 + two_mm, 2, 2]))
pair = long[:pairs][0]
check("a tenon 2 mm too long is reported", long[:pairs].length == 1, long.inspect)
if pair
  check("the pair is named by id", [pair[:a][:id], pair[:b][:id]].sort == [1, 2], pair.inspect)
  size = pair[:overlap_cm][:size]
  check("the overrun's extent is 2 mm along the rail", (size[0] - 0.2).abs < 0.01, size.inspect)
  check("and spans the tenon's cross-section",
        (size[1] - 2 * 2.54).abs < 0.01 && (size[2] - 2 * 2.54).abs < 0.01, size.inspect)
end

check("two boxes stacked face to face are not reported",
      scan.call(box(1, "A", [0, 0, 0], [4, 4, 4]), box(2, "B", [0, 0, 4], [4, 4, 4]))[:pairs].empty?)

check("two boxes side by side, edges touching, are not reported",
      scan.call(box(1, "A", [0, 0, 0], [4, 4, 4]), box(2, "B", [4, 4, 0], [4, 4, 4]))[:pairs].empty?)

check("two boxes apart are not compared",
      scan.call(box(1, "A", [0, 0, 0], [4, 4, 4]), box(2, "B", [10, 0, 0], [4, 4, 4]))[:checked] == 0)

through = scan.call(box(1, "Post", [0, 0, 0], [2, 2, 10]), box(2, "Beam", [-3, 0.5, 4], [8, 1, 1]))
check("a beam pushed through a post is reported", through[:pairs].length == 1, through.inspect)

buried = scan.call(box(1, "Block", [0, 0, 0], [10, 10, 10]), box(2, "Dowel", [3, 3, 3], [1, 1, 4]))
check("a part buried whole inside another is reported", buried[:pairs].length == 1, buried.inspect)
if buried[:pairs][0]
  check("with the buried part's extent", buried[:pairs][0][:overlap_cm][:size] == [2.54, 2.54, 10.16],
        buried[:pairs][0].inspect)
end

check("a part duplicated in place is reported",
      scan.call(box(1, "A", [0, 0, 0], [4, 4, 4]), box(2, "A copy", [0, 0, 0], [4, 4, 4]))[:pairs].length == 1)

check("a part shifted half its length into another, faces flush, is reported",
      scan.call(box(1, "A", [0, 0, 0], [4, 4, 4]), box(2, "B", [2, 0, 0], [4, 4, 4]))[:pairs].length == 1)

# Parts grouped into an assembly, the assembly moved: still found, and
# reported where they sit in the world.
nested = scan.call(Assembly.new(10, [100, 0, 0], [box(1, "Post", [0, 0, 0], [2, 2, 10]),
                                                  box(2, "Beam", [-3, 0.5, 4], [8, 1, 1])]))
check("parts inside an assembly are compared", nested[:pairs].length == 1, nested.inspect)
if nested[:pairs][0]
  check("in world coordinates", nested[:pairs][0][:overlap_cm][:min][0] == 254.0,
        nested[:pairs][0].inspect)
end

across = scan.call(Assembly.new(10, [0, 0, 0], [box(1, "Post", [0, 0, 0], [2, 2, 10])]),
                   box(2, "Beam", [-3, 0.5, 4], [8, 1, 1]))
check("a part in an assembly against a loose part is compared", across[:pairs].length == 1, across.inspect)

board = box(1, "Board", [0, 0, 0], [10, 10, 2])
board.entities << box(2, "Screw", [4, 4, 0], [1, 1, 2])
check("hardware set into a part is not reported against it",
      scan.call(board)[:pairs].empty?)
# SketchUp calls the board not manifold for holding the screw (#130); its own
# faces still close, so it is still a part to check.
check("a part holding hardware is still checked against others",
      scan.call(board, box(3, "Rail", [5, 5, 1], [10, 2, 2]))[:pairs].length == 1)
board_faces = server.send(:each_world_face, FakeModel.new([board])).select { |f| f[:path] == ["Board#1"] }
check("its faces are a solid's, so back-to-back contact is not an overlap",
      board_faces.length == 6 && board_faces.all? { |f| f[:solid] }, board_faces.map { |f| f[:solid] }.inspect)

# A box missing its top.
open_shell = Part.new(2, "Panel", [1, 1, 1], box_faces([1, 1, 1])[0..-2], box_edges([0, 0, 0], [1, 1, 1]))
open_shell.define_singleton_method(:manifold?) { false }
check("a part that is not a closed solid is left to open_shells",
      scan.call(box(1, "A", [0, 0, 0], [4, 4, 4]), open_shell)[:checked] == 0)

def with_const(name, value)
  old = SU_MCP::Server.const_get(name)
  SU_MCP::Server.send(:remove_const, name)
  SU_MCP::Server.const_set(name, value)
  yield
ensure
  SU_MCP::Server.send(:remove_const, name)
  SU_MCP::Server.const_set(name, old)
end

# A divider pushed through a shelf, no wider than it: no edge of either lies
# inside the other. Square to the axes the samples happen to land in the
# shared strip; rotated they would miss it, so they are turned off here and
# the faces crossing must find it alone.
with_const(:SOLID_SAMPLES, 0) do
  divider = scan.call(box(1, "Shelf", [0, 0, 4], [20, 20, 0.5]), box(2, "Divider", [0, 9.75, 0], [20, 0.5, 10]))
  check("a divider through a shelf is found by its faces crossing", divider[:pairs].length == 1, divider.inspect)
  if divider[:pairs][0]
    check("with the shared strip's extent", divider[:pairs][0][:overlap_cm][:size] == [50.8, 1.27, 1.27],
          divider[:pairs][0].inspect)
  end
  check("parts stacked face to face still are not, without samples",
        scan.call(box(1, "A", [0, 0, 0], [4, 4, 4]), box(2, "B", [1, 1, 4], [2, 2, 4]))[:pairs].empty?)
  check("a tenon seated in its mortise still is not, without samples",
        scan.call(mortised_stile(1), box(2, "Rail", [2, 1, 4], [8, 2, 2]))[:pairs].empty?)
end

stub_const = SU_MCP::Server.const_get(:SOLID_BUDGET)
SU_MCP::Server.send(:remove_const, :SOLID_BUDGET)
SU_MCP::Server.const_set(:SOLID_BUDGET, 10)
over = scan.call(box(1, "A", [0, 0, 0], [4, 4, 4]), box(2, "B", [2, 0, 0], [4, 4, 4]))
check("a pair over the work budget is counted as skipped, not passed as clean",
      over[:skipped] == 1 && over[:checked] == 0 && over[:pairs].empty?, over.inspect)
SU_MCP::Server.send(:remove_const, :SOLID_BUDGET)
SU_MCP::Server.const_set(:SOLID_BUDGET, stub_const)

puts "\n#{$failures.zero? ? 'ALL TESTS PASSED' : "#{$failures} FAILURE(S)"}"
exit($failures.zero? ? 0 : 1)
