# Checks that create_component puts a part's own origin where it was asked for.
#
# The shapes used to be drawn at the requested position inside a group whose
# origin stayed at 0,0,0. measure then reported position_cm as 0,0,0, and
# transform_component's absolute "position" landed off by the original offset.
#
# Runs outside SketchUp, against stand-ins that record what was drawn.

$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)

module Geom
  Vector3d = Struct.new(:x, :y, :z)
  class Transformation
    attr_reader :offset
    def initialize(offset); @offset = offset; end
    def self.translation(vector); new([vector.x, vector.y, vector.z]); end
  end
end

module Sketchup
  module Tools; end
end

class FakeFace
  def initialize(entities); @entities = entities; end
  def normal; Geom::Vector3d.new(0, 0, 1); end
  def pushpull(distance)
    @entities.points.concat(@entities.points.map { |x, y, z| [x, y, z + distance] })
  end
end

class FakeEntities
  attr_reader :points, :groups
  def initialize; @points = []; @groups = []; end
  def add_face(*points)
    points = points.first if points.length == 1
    @points.concat(points)
    FakeFace.new(self)
  end
  def add_group; @groups << FakeGroup.new; @groups.last; end
end

class FakeGroup
  attr_reader :entities
  attr_accessor :transformation
  def initialize
    @entities = FakeEntities.new
    @transformation = Geom::Transformation.new([0.0, 0.0, 0.0])
  end
  def entityID; 1; end
end

FakeModel = Struct.new(:active_entities)

$failures = 0
def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label} -- #{detail}")
  $failures += 1 unless ok
end

def near?(actual, expected)
  actual.zip(expected).all? { |a, b| (a - b).abs < 0.001 }
end

server = SU_MCP::Server.new
%w[cube cylinder sphere cone].each do |type|
  model = FakeModel.new(FakeEntities.new)
  Sketchup.define_singleton_method(:active_model) { model }
  server.send(:create_component, "type" => type,
              "position" => [30, -20, 5], "dimensions" => [10, 10, 10])

  group  = model.active_entities.groups.first
  origin = group.transformation.offset.map { |v| v * 2.54 }
  world  = group.entities.points.map { |p| p.zip(group.transformation.offset).map { |a, b| (a + b) * 2.54 } }
  min    = world.transpose.map(&:min)
  max    = world.transpose.map(&:max)

  check("#{type}: its origin is the requested position", near?(origin, [30, -20, 5]), origin.inspect)
  check("#{type}: it still spans the requested space",
        near?(min, [30, -20, 5]) && near?(max, [40, -10, 15]), "#{min.inspect}..#{max.inspect}")
end

puts "\n#{$failures.zero? ? 'ALL TESTS PASSED' : "#{$failures} FAILURE(S)"}"
exit($failures.zero? ? 0 : 1)
