# Checks what the tools that change an entity return, and what eval_ruby does.
#
# transform_component, set_material and delete_component returned only the id,
# so confirming each edit cost a measure round trip. eval_ruby repeated its
# value as inspect and sent an empty stdout on every call.
#
# Runs outside SketchUp, against a stand-in part.

$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)

module Geom
  Vector3d = Struct.new(:x, :y, :z)
  Point3d  = Struct.new(:x, :y, :z) do
    def -(other); Geom::Vector3d.new(x - other.x, y - other.y, z - other.z); end
  end
  class Transformation
    attr_reader :offset
    def initialize(offset); @offset = offset; end
    def self.translation(vector); new([vector.x, vector.y, vector.z]); end
    def origin; Geom::Point3d.new(*@offset); end
  end
end

module Sketchup
  class Group; end
  class ComponentInstance; end
  class Face; end
  Color = Struct.new(:red, :green, :blue)
end

FakeBounds = Struct.new(:min, :max) do
  def width;  max.x - min.x; end
  def height; max.y - min.y; end
  def depth;  max.z - min.z; end
end

FakeMaterial = Struct.new(:display_name, :color)

class FakeMaterials
  def initialize; @all = {}; end
  def [](name); @all[name]; end
  def add(name); @all[name] = FakeMaterial.new(name, nil); end
end

# A 10 cm cube, held in inches as SketchUp does.
class Part < Sketchup::Group
  attr_accessor :material
  def initialize; @offset = [0.0, 0.0, 0.0]; @valid = true; end
  def entityID; 7; end
  def name; "part"; end
  def valid?; @valid; end
  def erase!; @valid = false; end
  def manifold?; true; end
  def volume; (10 / 2.54)**3; end
  def entities; self; end
  def grep(_klass); []; end
  def transformation; Geom::Transformation.new(@offset); end
  def transformation=(t); @offset = t.offset; end
  def transform!(t); @offset = @offset.zip(t.offset).map { |a, b| a + b }; end
  def bounds
    FakeBounds.new(Geom::Point3d.new(*@offset), Geom::Point3d.new(*@offset.map { |v| v + 10 / 2.54 }))
  end
end

class FakeModel
  attr_reader :materials
  def initialize(part); @part = part; @materials = FakeMaterials.new; end
  def find_entity_by_id(id); id == @part.entityID ? @part : nil; end
  def start_operation(*); end
  def commit_operation; end
  def abort_operation; end
end

$failures = 0
def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label} -- #{detail}")
  $failures += 1 unless ok
end

def near?(actual, expected)
  actual.length == expected.length && actual.zip(expected).all? { |a, b| (a - b).abs < 0.001 }
end

server = SU_MCP::Server.new
part = Part.new
model = FakeModel.new(part)
Sketchup.define_singleton_method(:active_model) { model }

puts "transform_component returns where the part ended up"
after = server.send(:transform_component, "id" => 7, "translate" => [5, 0, 0])[:result]
check("position_cm", near?(after[:position_cm], [5, 0, 0]), after[:position_cm].inspect)
check("bounds_cm", near?(after[:bounds_cm][:min], [5, 0, 0]) && near?(after[:bounds_cm][:max], [15, 10, 10]),
      after[:bounds_cm].inspect)
check("solid state", after[:manifold] == true && (after[:volume_cm3] - 1000).abs < 0.01, after.inspect)
after = server.send(:transform_component, "id" => "7", "position" => [20, 0, 0])[:result]
check("absolute move, string id", near?(after[:position_cm], [20, 0, 0]), after[:position_cm].inspect)

puts "\nset_material returns the material it applied"
after = server.send(:set_material, "id" => 7, "material" => "red")[:result]
check("material", after[:material] == { name: "red", color: [255, 0, 0] }, after[:material].inspect)
check("position_cm", near?(after[:position_cm], [20, 0, 0]), after[:position_cm].inspect)

puts "\nmeasure returns the solid state the editing tools do"
measured = server.send(:measure, "id" => 7)[:result]
check("manifold and volume", measured[:manifold] == true && (measured[:volume_cm3] - 1000).abs < 0.01,
      measured.inspect)

puts "\nbatch sends each result once"
response = server.send(:handle_tool_call,
                       "params" => { "name" => "batch",
                                     "arguments" => { "calls" => [{ "tool" => "measure", "args" => { "id" => 7 } }] } },
                       "id" => 1)
entry = response[:result][:structured][:results][0]
check("the result is the payload itself", entry[:result] == measured, entry.inspect)

puts "\ndelete_component returns what it deleted"
result = server.send(:delete_component, "id" => 7)
deleted = result[:result]
check("id", result[:id] == 7 && deleted[:id] == 7, result.inspect)
check("deleted, read back from the entity", deleted[:deleted] == true && deleted[:valid] == false, deleted.inspect)
check("where it was", near?(deleted[:bounds_cm][:min], [20, 0, 0]), deleted[:bounds_cm].inspect)

puts "\neval_ruby sends the value once"
def eval_wire(server, code)
  response = server.send(:handle_tool_call,
                         "params" => { "name" => "eval_ruby", "arguments" => { "code" => code, "timeout" => 5 } },
                         "id" => 1)
  response[:result]
end

wire = eval_wire(server, "{a: 1}")
check("hash value", wire[:structured] == { value: { a: 1 }, class: "Hash" }, wire[:structured].inspect)
check("text carries it once", wire[:content][0][:text] == '{"value":{"a":1},"class":"Hash"}', wire[:content][0][:text])

wire = eval_wire(server, '"plain"')
check("string value, no inspect or empty stdout", wire[:structured] == { value: "plain", class: "String" },
      wire[:structured].inspect)

wire = eval_wire(server, 'puts "hi"; 3')
check("stdout when something was printed", wire[:structured][:stdout] == "hi\n" && wire[:structured][:value] == 3,
      wire[:structured].inspect)

wire = eval_wire(server, "Float::NAN")
check("inspect stands in for a value JSON can't hold",
      wire[:structured][:value].nil? && wire[:structured][:inspect] == "NaN", wire[:structured].inspect)

puts "\ncheck_model explains only what it found"
# Faces whose edges each bound only one of them.
OpenEdge = Struct.new(:faces)
OpenFace = Struct.new(:edges)
class OpenPart < Part
  def manifold?; false; end
  def grep(_klass); [OpenFace.new([OpenEdge.new([:a])])] * 4; end
end
loose = []
model.define_singleton_method(:entities) { loose }
def server.each_world_face(_model); []; end
def server.interpenetrations(_model); { pairs: [], checked: 0, skipped: 0 }; end
def notes(result)
  [result[:coplanar_overlaps], result[:interpenetrations], result[:open_shells]].flat_map { |c| c.keys.grep(/note/) }
end

clean = server.send(:check_model, {})[:result]
check("clean: no notes", notes(clean).empty?, notes(clean).inspect)
wire = { success: true, result: clean }.to_json
check("clean: under 300 bytes", wire.bytesize < 300, "#{wire.bytesize} bytes")

verbose = server.send(:check_model, "verbose" => true)[:result]
check("verbose: every note", notes(verbose).length == 5, notes(verbose).inspect)

# A board holding a screw in a sub-group: SketchUp calls it not manifold, but
# its own faces close (#130). cut_list counts it as a part, so must this.
class BoardWithScrew < OpenPart
  def grep(_klass); [OpenFace.new([OpenEdge.new([:a, :b])])] * 4; end
end
loose << BoardWithScrew.new
found = server.send(:check_model, {})[:result]
check("a board holding hardware is not an open shell", found[:open_shells][:count] == 0,
      found[:open_shells].inspect)

loose.replace([OpenPart.new])
found = server.send(:check_model, {})[:result]
check("an open shell: its note, and only its note", notes(found) == [:note] && found[:open_shells][:note],
      notes(found).inspect)

puts "\n#{$failures.zero? ? 'ALL TESTS PASSED' : "#{$failures} FAILURE(S)"}"
exit($failures.zero? ? 0 : 1)
