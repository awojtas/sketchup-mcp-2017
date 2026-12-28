# Stand-ins for the parts of SketchUp's geometry API that create_component
# draws with. Faces keep their points and winding, edges are derived from the
# faces that share them, and a group is manifold only when every edge borders
# exactly two faces -- enough to tell an open shell from a closed one.
#
# Like SketchUp, add_face refuses a loop with repeated points.

module Geom
  class Vector3d
    attr_reader :x, :y, :z
    def initialize(x, y, z); @x = x.to_f; @y = y.to_f; @z = z.to_f; end
    def %(other); x * other.x + y * other.y + z * other.z; end
    def length; Math.sqrt(self % self); end
    def reverse; Vector3d.new(-x, -y, -z); end
    def angle_between(other)
      Math.acos([[(self % other) / (length * other.length), 1.0].min, -1.0].max)
    end
  end

  class Transformation
    attr_reader :offset
    def initialize(offset); @offset = offset; end
    def self.translation(vector); new([vector.x, vector.y, vector.z]); end
    def origin; Struct.new(:x, :y, :z).new(*@offset); end
    def xaxis; Vector3d.new(1, 0, 0); end
    def yaxis; Vector3d.new(0, 1, 0); end
    def zaxis; Vector3d.new(0, 0, 1); end
  end
end

module Sketchup
  class Edge; end
  class Face; end
  class Group; end
  class ComponentInstance; end
end

class FakePoint
  attr_reader :position
  def initialize(position); @position = position; end
end

class FakeEdge < Sketchup::Edge
  attr_reader :faces
  attr_accessor :soft, :smooth
  def initialize(a, b); @start = FakePoint.new(a); @end = FakePoint.new(b); @faces = []; end
  def start; @start; end
end

class FakeFace < Sketchup::Face
  attr_reader :points
  def initialize(entities, points); @entities = entities; @points = points; end

  # Newell's method, so the normal follows the winding as SketchUp's does.
  def normal
    n = [0.0, 0.0, 0.0]
    @points.each_with_index do |a, i|
      b = @points[(i + 1) % @points.length]
      n[0] += (a[1] - b[1]) * (a[2] + b[2])
      n[1] += (a[2] - b[2]) * (a[0] + b[0])
      n[2] += (a[0] - b[0]) * (a[1] + b[1])
    end
    len = Math.sqrt(n.map { |v| v * v }.inject(:+))
    Geom::Vector3d.new(n[0] / len, n[1] / len, n[2] / len)
  end

  def reverse!; @points = @points.reverse; self; end

  # A free face pushed along its normal: it stays as the far cap, facing
  # back, and gains a cap and a side for every edge.
  def pushpull(distance)
    n = normal
    top = @points.map { |p| [p[0] + n.x * distance, p[1] + n.y * distance, p[2] + n.z * distance] }
    @points.each_with_index do |p, i|
      j = (i + 1) % @points.length
      @entities.add_face(p, @points[j], top[j], top[i])
    end
    @entities.add_face(*top)
    reverse!
  end
end

class FakeEntities
  attr_reader :groups, :faces
  def initialize; @groups = []; @faces = []; @edge_state = {}; end

  def add_face(*points)
    points = points.first if points.length == 1
    points = points.map { |p| p.is_a?(FakeEdge) ? p.start.position : p }
    if points.map { |p| key(p) }.uniq.length != points.length
      raise ArgumentError, "Points are not unique"
    end
    @faces << FakeFace.new(self, points)
    @faces.last
  end

  def add_circle(center, normal, radius, segments)
    raise ArgumentError, "fake add_circle is horizontal only" unless normal.z == 1
    pts = (0...segments).map do |i|
      a = 2 * Math::PI * i / segments
      [center[0] + radius * Math.cos(a), center[1] + radius * Math.sin(a), center[2]]
    end
    pts.each_with_index.map { |p, i| FakeEdge.new(p, pts[(i + 1) % segments]) }
  end

  def add_group; @groups << FakeGroup.new(self); @groups.last; end

  def edges
    by_key = Hash.new { |h, k| h[k] = [] }
    @faces.each do |f|
      f.points.each_with_index do |a, i|
        b = f.points[(i + 1) % f.points.length]
        by_key[[key(a), key(b)].sort] << [f, a, b]
      end
    end
    by_key.map do |k, uses|
      edge = (@edge_state[k] ||= FakeEdge.new(uses[0][1], uses[0][2]))
      edge.faces.replace(uses.map(&:first))
      edge
    end
  end

  def grep(klass)
    klass == Sketchup::Edge ? edges : (klass == Sketchup::Face ? @faces : [])
  end

  def points; @faces.flat_map(&:points); end

  private

  def key(p); p.map { |v| v.round(6) }; end
end

class FakeGroup < Sketchup::Group
  attr_reader :entities
  attr_accessor :transformation, :name
  def initialize(parent)
    @parent = parent
    @entities = FakeEntities.new
    @transformation = Geom::Transformation.new([0.0, 0.0, 0.0])
    @name = ""
  end
  def entityID; object_id; end
  def definition; @definition ||= Struct.new(:name, :instances).new("Group", [self]); end
  # At the top level of the model, inside no component.
  def parent; nil; end
  def valid?; @parent.groups.include?(self); end
  def erase!; @parent.groups.delete(self); end
  def manifold?; !@entities.faces.empty? && @entities.edges.all? { |e| e.faces.length == 2 }; end

  def bounds
    world = @entities.points.map { |p| p.zip(@transformation.offset).map { |a, b| a + b } }
    lo = world.transpose.map(&:min)
    hi = world.transpose.map(&:max)
    corner = Struct.new(:x, :y, :z)
    Struct.new(:min, :max, :width, :height, :depth)
          .new(corner.new(*lo), corner.new(*hi), hi[0] - lo[0], hi[1] - lo[1], hi[2] - lo[2])
  end
end

class FakeModel
  attr_reader :active_entities, :operations
  def initialize; @active_entities = FakeEntities.new; @operations = []; end
  def start_operation(name, *); @operations << [:start, name]; end
  def commit_operation; @operations << [:commit]; end
  def abort_operation; @operations << [:abort]; end
  def find_entity_by_id(id); @active_entities.groups.find { |g| g.entityID == id }; end
end

# A flat face as cut_hole's hole_faces gives it: world inches, the outward
# normal, its edges, and whether a point on its plane lies on it. corners are
# centimetres, in order round the face; a point is on it inside their bounds,
# which is exact for the rectangles these tests use.
def hole_face(normal, corners)
  pts = corners.map { |p| p.map { |v| v / 2.54 } }
  len = Math.sqrt(normal.map { |v| v * v }.inject(:+))
  n = normal.map { |v| v / len }
  lo = (0..2).map { |k| pts.map { |p| p[k] }.min }
  hi = (0..2).map { |k| pts.map { |p| p[k] }.max }
  { normal: n, d: (0..2).map { |k| n[k] * pts[0][k] }.inject(:+),
    edges: pts.each_with_index.map { |p, i| [p, pts[(i + 1) % pts.length]] },
    contains: lambda { |q| (0..2).all? { |k| q[k] >= lo[k] - 1e-6 && q[k] <= hi[k] + 1e-6 } } }
end

# The six faces of a box spanning min..max, in centimetres.
def hole_box(min, max)
  x0, y0, z0 = min
  x1, y1, z1 = max
  [hole_face([0, 0, 1], [[x0, y0, z1], [x1, y0, z1], [x1, y1, z1], [x0, y1, z1]]),
   hole_face([0, 0, -1], [[x0, y0, z0], [x0, y1, z0], [x1, y1, z0], [x1, y0, z0]]),
   hole_face([1, 0, 0], [[x1, y0, z0], [x1, y1, z0], [x1, y1, z1], [x1, y0, z1]]),
   hole_face([-1, 0, 0], [[x0, y0, z0], [x0, y0, z1], [x0, y1, z1], [x0, y1, z0]]),
   hole_face([0, 1, 0], [[x0, y1, z0], [x0, y1, z1], [x1, y1, z1], [x1, y1, z0]]),
   hole_face([0, -1, 0], [[x0, y0, z0], [x1, y0, z0], [x1, y0, z1], [x0, y0, z1]])]
end
