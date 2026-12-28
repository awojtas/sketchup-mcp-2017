# Checks place_instance: that an existing definition lands where it was asked,
# turned and mirrored as asked, still sharing that definition.
#
# array_copy was the only way to add an instance, and it steps along one
# vector, so legs at the corners of a frame or a handed part meant eval_ruby.
#
# Runs outside SketchUp, against a transformation that really composes.

$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)

module Geom
  class Point3d
    attr_reader :x, :y, :z
    def initialize(x, y, z); @x, @y, @z = x.to_f, y.to_f, z.to_f; end
    def to_a; [x, y, z]; end
  end

  class Vector3d < Point3d; end

  # A 3x3 matrix and an offset: enough to compose moves, turns and flips.
  class Transformation
    attr_reader :m, :t
    def initialize(m, t); @m, @t = m, t; end
    def self.translation(v); new([[1, 0, 0], [0, 1, 0], [0, 0, 1]], v.to_a); end
    def self.scaling(_origin, sx, sy, sz); new([[sx, 0, 0], [0, sy, 0], [0, 0, sz]], [0, 0, 0]); end
    def self.rotation(_origin, axis, angle)
      c, s = Math.cos(angle), Math.sin(angle)
      m = case axis.to_a
          when [1.0, 0.0, 0.0] then [[1, 0, 0], [0, c, -s], [0, s, c]]
          when [0.0, 1.0, 0.0] then [[c, 0, s], [0, 1, 0], [-s, 0, c]]
          else                      [[c, -s, 0], [s, c, 0], [0, 0, 1]]
          end
      new(m, [0, 0, 0])
    end
    def apply(p); (0..2).map { |r| (0..2).inject(t[r]) { |sum, k| sum + m[r][k] * p[k] } }; end
    def *(other)
      product = (0..2).map { |r| (0..2).map { |c| (0..2).inject(0) { |sum, k| sum + m[r][k] * other.m[k][c] } } }
      Transformation.new(product, apply(other.t))
    end
  end
end

class FakeDefinition
  attr_reader :name, :entities
  def initialize(name, kind = :component); @name = name; @kind = kind; @entities = [:geometry]; end
  def group?; @kind == :group; end
  def image?; @kind == :image; end
end

class FakeDefinitions
  def initialize(defs); @defs = defs; end
  def [](key); @defs.find { |d| d.name == key || "guid-#{d.name}" == key }; end
end

class FakeInstance
  attr_reader :definition, :transformation, :name
  def initialize(parent, definition, transformation)
    @parent, @definition, @transformation = parent, definition, transformation
  end
  def entityID; object_id; end
  def valid?; @parent.placed.include?(self); end
  def erase!; @parent.placed.delete(self); end
  def name=(value)
    raise "name refused" if value == "boom"
    @name = value
  end
  # World position in cm of a point given in the part's own cm.
  def world(local); transformation.apply(local.map { |v| v / 2.54 }).map { |v| (v * 2.54).round(6) }; end
end

class FakeEntities
  attr_reader :placed
  def initialize; @placed = []; end
  def add_instance(definition, transformation)
    @placed << FakeInstance.new(self, definition, transformation)
    @placed.last
  end
end

class FakeModel
  attr_reader :definitions, :active_entities, :operations
  attr_accessor :active_path
  def initialize(defs)
    @definitions = FakeDefinitions.new(defs)
    @active_entities = FakeEntities.new
    @operations = []
    @active_path = nil
  end
  def start_operation(name, *); @operations << [:start, name]; end
  def commit_operation; @operations << [:commit]; end
  def abort_operation; @operations << [:abort]; end
end

$failures = 0
def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label} -- #{detail}")
  $failures += 1 unless ok
end

def near?(a, b); a.zip(b).all? { |x, y| (x - y).abs < 1e-6 }; end

server = SU_MCP::Server.new
# What a mutating tool reports back is test_return_values.rb's concern.
server.define_singleton_method(:after_state) { |entity| { id: entity.entityID } }

leg = FakeDefinition.new("Leg")
model = nil
fresh = lambda do
  model = FakeModel.new([leg, FakeDefinition.new("Group#1", :group)])
  Sketchup.define_singleton_method(:active_model) { model }
end

place = lambda do |args|
  fresh.call
  result = server.send(:place_instance, { "definition" => "Leg" }.merge(args))
  [result, model.active_entities.placed.last]
end

puts "placement"
result, part = place.call("position" => [100, 50, 0])
check("an instance of the definition is added",
      part && part.definition.equal?(leg) && model.active_entities.placed.length == 1)
check("  its origin lands at position, in cm", near?(part.world([0, 0, 0]), [100, 50, 0]), part.world([0, 0, 0]).inspect)
check("  unturned, its far corner is where the part's size puts it",
      near?(part.world([5, 5, 70]), [105, 55, 70]), part.world([5, 5, 70]).inspect)
check("  returned as the other mutating tools return a part",
      result[:success] && result[:id] == part.entityID && result[:result] == { id: part.entityID }, result.inspect)
check("  in one undo step", model.operations == [[:start, "MCP place_instance"], [:commit]], model.operations.inspect)

_, part = place.call("position" => [0, 0, 0], "definition" => "guid-Leg")
check("a GUID finds the definition too", part && part.definition.equal?(leg))

_, part = place.call("position" => [10, 0, 0], "rotation" => [0, 0, 90])
check("a turn about Z swings +X onto +Y, about the origin",
      near?(part.world([5, 0, 0]), [10, 5, 0]) && near?(part.world([0, 0, 0]), [10, 0, 0]),
      part.world([5, 0, 0]).inspect)

_, part = place.call("position" => [0, 0, 0], "rotation" => [90, 0, 90])
check("turns apply about X, then Y, then Z",
      near?(part.world([0, 1, 0]), [0, 0, 1]) && near?(part.world([0, 0, 1]), [1, 0, 0]) &&
        near?(part.world([1, 0, 0]), [0, 1, 0]),
      [part.world([1, 0, 0]), part.world([0, 1, 0]), part.world([0, 0, 1])].inspect)

_, part = place.call("position" => [60, 0, 0], "mirror" => "x")
check("mirror x flips the part along its own X, so it runs back from position",
      near?(part.world([5, 2, 3]), [55, 2, 3]), part.world([5, 2, 3]).inspect)

_, part = place.call("position" => [0, 0, 0], "mirror" => "x", "rotation" => [0, 0, 90])
check("the flip comes before the turn", near?(part.world([5, 0, 0]), [0, -5, 0]), part.world([5, 0, 0]).inspect)

_, part = place.call("position" => [0, 0, 0], "name" => "front left leg")
check("name names the instance", part.name == "front left leg", part.name.inspect)

puts "\nrefusals leave nothing behind"
[[{ "definition" => "Shelf" }, /No component definition named 'Shelf'/],
 [{ "definition" => "Group#1" }, /a group's definition can't be placed/],
 [{ "definition" => nil }, /definition must be the name or GUID/],
 [{ "position" => [1, 2] }, /position must be \[x, y, z\] in cm/],
 [{ "position" => nil }, /position must be/],
 [{ "rotation" => [0, 0, "90"] }, /rotation must be \[rx, ry, rz\] in degrees/],
 [{ "mirror" => "xy" }, /mirror must be one of x, y, z/],
 [{ "name" => 7 }, /name must be a string/],
 [{ "scale" => [1, 1, 1] }, /unknown argument\(s\): scale/]].each do |args, pattern|
  message = begin
    place.call({ "position" => [0, 0, 0] }.merge(args))
    "did not raise"
  rescue StandardError => e
    e.message
  end
  check("refused: #{args.inspect}", message =~ pattern && model.active_entities.placed.empty? &&
                                    model.operations.empty?, message)
end

fresh.call
model.active_path = [FakeInstance.new(model.active_entities, leg, nil)]
message = begin
  server.send(:place_instance, "definition" => "Leg", "position" => [0, 0, 0])
  "did not raise"
rescue StandardError => e
  e.message
end
check("refused inside one of its own instances", message =~ /open for editing/ &&
                                                  model.active_entities.placed.empty?, message)

puts "\na failure after placing"
fresh.call
begin
  server.send(:place_instance, "definition" => "Leg", "position" => [0, 0, 0], "name" => "boom")
rescue StandardError
end
check("on its own, the operation is aborted", model.operations.last == [:abort], model.operations.inspect)

fresh.call
server.instance_variable_set(:@outer_operation, :batch)
begin
  server.send(:place_instance, "definition" => "Leg", "position" => [0, 0, 0], "name" => "boom")
rescue StandardError
end
server.instance_variable_set(:@outer_operation, nil)
check("inside a batch, the instance is erased and the batch left open",
      model.active_entities.placed.empty? && model.operations.empty? &&
        !server.instance_variable_get(:@outer_aborted), model.operations.inspect)
check("  and the definition keeps its geometry, though it has no instances left",
      leg.entities == [:geometry], leg.entities.inspect)

puts
if $failures.zero?
  puts "all checks passed"
else
  puts "#{$failures} FAILED"
  exit 1
end
