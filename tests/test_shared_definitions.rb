# Checks that an edit to one instance of a shared definition never reaches
# the others without the caller saying so (#71).
#
# Every instance of a component shares its definition, so cutting one cuts
# them all. The editing tools refuse that unless told all_instances (and then
# say which parts changed) or make_unique (and then change only this one).
#
# Runs outside SketchUp: the cut is stubbed, the instances are stand-ins.

$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)
require "fake_geometry"

$failures = 0
def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label} -- #{detail}")
  $failures += 1 unless ok
end

class FakeDefinition < Sketchup::ComponentDefinition
  attr_reader :name, :instances, :entities
  def initialize(name); @name = name; @instances = []; @entities = FakeEntities.new; end
end

class FakeInstance < Sketchup::ComponentInstance
  attr_reader :definition, :entityID, :parent
  @@next_id = 100
  # parent is the definition the instance sits in; :model for the top level.
  def initialize(definition, parent = :model)
    @entityID = (@@next_id += 1)
    @definition = definition
    @parent = parent
    definition.instances << self
  end

  def make_unique
    @definition.instances.delete(self)
    @definition = FakeDefinition.new("#{@definition.name}#1")
    @definition.instances << self
    self
  end
end

def slats(count, parent = :model)
  definition = FakeDefinition.new("Slat")
  (1..count).map { FakeInstance.new(definition, parent) }
end

# A door, its own definition's only instance, inside a cabinet placed
# `cabinets` times.
def door_in_cabinets(cabinets)
  cabinet = FakeDefinition.new("Cabinet")
  placed = (1..cabinets).map { FakeInstance.new(cabinet) }
  [slats(1, cabinet)[0], placed]
end

server = SU_MCP::Server.new
model = FakeModel.new
Sketchup.define_singleton_method(:active_model) { model }

# cut_pocket with the geometry stubbed: records which definition it cut.
$target = nil
$cut_into = nil
class << server
  def resolve_solid(_model, _id, _role); $target; end
  def world_cm_to_local(_target, p); p; end
  def draw_profile(_entities, _pts); :face; end
  def solid_stats(_entity)
    { manifold: true, volume_cm3: $cut_into ? 990.0 : 1000.0 }
  end
end
server.define_singleton_method(:pushpull_into) { |_face, entities, _depth| $cut_into = entities }
POCKET = { "id" => 1, "points" => [[0, 0, 10], [1, 0, 10], [1, 1, 10]], "depth" => 1 }

def pocket(server, target, extra = {})
  $target = target
  $cut_into = nil
  server.send(:cut_pocket, POCKET.merge(extra))
rescue StandardError => e
  e.message
end

puts "cut_pocket on a shared component"

parts = slats(5)
err = pocket(server, parts[1])
check("refused without all_instances or make_unique",
      err.is_a?(String) && err.include?("5 instances") && err.include?("Slat"), err.inspect)
check("refusal names the other instances",
      err.is_a?(String) && parts.reject { |p| p.equal?(parts[1]) }.all? { |p| err.include?("##{p.entityID}") },
      err.inspect)
check("refusal cuts nothing", $cut_into.nil?)

parts = slats(5)
result = pocket(server, parts[1], "all_instances" => true)
check("all_instances cuts the shared definition",
      result.is_a?(Hash) && $cut_into.equal?(parts[0].definition.entities), result.inspect)
check("all_instances reports how many parts changed, and which",
      result.is_a?(Hash) && result[:result][:instances_affected] == 5 &&
        result[:result][:instance_ids] == parts.map(&:entityID), result.inspect)

parts = slats(5)
shared = parts[0].definition
result = pocket(server, parts[1], "make_unique" => true)
check("make_unique splits the instance off first",
      result.is_a?(Hash) && !parts[1].definition.equal?(shared) && shared.instances.length == 4,
      result.inspect)
check("make_unique cuts only the new definition",
      $cut_into.equal?(parts[1].definition.entities) && !$cut_into.equal?(shared.entities))
check("make_unique names the new definition",
      result.is_a?(Hash) && result[:result][:made_unique] == "Slat#1", result.inspect)

parts = slats(5)
err = pocket(server, parts[1], "all_instances" => true, "make_unique" => true)
check("all_instances and make_unique together are refused",
      err.is_a?(String) && err.include?("not both"), err.inspect)

parts = slats(1)
result = pocket(server, parts[0])
check("a lone instance is cut without either flag",
      result.is_a?(Hash) && !result[:result].key?(:instances_affected), result.inspect)

puts "\nchamfer and fillet on a shared component"

parts = slats(3)
$target = parts[0]
begin
  server.send(:chamfer_edges, "id" => 1, "edges" => [[[0, 0, 0], [1, 0, 0]]], "distance" => 0.5)
  err = nil
rescue StandardError => e
  err = e.message
end
check("chamfer_edges refused without a flag",
      err.is_a?(String) && err.include?("3 instances"), err.inspect)

begin
  server.send(:fillet_edges, "id" => 1, "edges" => [[[0, 0, 0], [1, 0, 0]]], "radius" => 0.5)
  err = nil
rescue StandardError => e
  err = e.message
end
check("fillet_edges refused without a flag",
      err.is_a?(String) && err.include?("3 instances"), err.inspect)

puts "\njoinery on shared components"

joiner = SU_MCP::Server.new
class << joiner
  attr_accessor :boards
  def resolve_solid(_model, id, _role); boards[id.to_i]; end
  def world_bounds_cm(board)
    board.entityID == boards[1].entityID ?
      { :min => [0.0, 0.0, 0.0], :max => [10.0, 2.0, 10.0] } :
      { :min => [8.0, 0.0, 0.0], :max => [18.0, 2.0, 10.0] }
  end
  def apply_joint_cut(*); end
  def solid_stats(_board); { :manifold => true, :volume_cm3 => 200.0 }; end
end

def finger(joiner, a, b, extra = {})
  joiner.boards = { 1 => a, 2 => b }
  joiner.send(:create_finger_joint, { "board1_id" => "1", "board2_id" => "2" }.merge(extra))
rescue StandardError => e
  e.message
end

legs = slats(4)
rail = slats(1)[0]
err = finger(joiner, legs[0], rail)
check("a joint into a shared board is refused without a flag",
      err.is_a?(String) && err.include?("4 instances"), err.inspect)

pair = slats(2)
err = finger(joiner, pair[0], pair[1], "all_instances" => true)
check("a joint between two instances of one definition needs make_unique",
      err.is_a?(String) && err.include?("make_unique"), err.inspect)

pair = slats(2)
shared = pair[0].definition
finger(joiner, pair[0], pair[1], "make_unique" => true)
check("make_unique leaves the two boards on different definitions",
      !pair[0].definition.equal?(pair[1].definition) && !pair[0].definition.equal?(shared))

# The joint itself can't interlock against these stand-ins, so the result is
# read off a joint whose volume check is stubbed to pass.
class << joiner
  attr_accessor :cut
  def apply_joint_cut(*); self.cut = true; end
  def solid_stats(_board); { :manifold => true, :volume_cm3 => cut ? 180.0 : 200.0 }; end
end
pair = slats(2)
joiner.cut = false
result = finger(joiner, pair[0], pair[1], "make_unique" => true)
boards = result.is_a?(Hash) ? result[:result][:boards] : []
check("only the board that was split off reports made_unique",
      boards.length == 2 && boards[0][:made_unique] == "Slat#1" && !boards[1].key?(:made_unique),
      result.inspect)

puts "
cut_pocket on a part nested in a repeated component (#95)"

door, cabinets = door_in_cabinets(2)
err = pocket(server, door)
check("refused without all_instances",
      err.is_a?(String) && err.include?("Cabinet") && err.include?("2 places"), err.inspect)
check("refusal names the enclosing instances",
      err.is_a?(String) && cabinets.all? { |c| err.include?("##{c.entityID}") }, err.inspect)
check("refusal cuts nothing", $cut_into.nil?)

door, _cabinets = door_in_cabinets(2)
err = pocket(server, door, "make_unique" => true)
check("make_unique is refused: it cannot split the enclosing component",
      err.is_a?(String) && err.include?("Cabinet") && $cut_into.nil?, err.inspect)

door, cabinets = door_in_cabinets(3)
result = pocket(server, door, "all_instances" => true)
check("all_instances cuts the door",
      result.is_a?(Hash) && $cut_into.equal?(door.definition.entities), result.inspect)
check("all_instances reports every copy and the enclosing component",
      result.is_a?(Hash) && result[:result][:instances_affected] == 3 &&
        result[:result][:shared_parents] == [{ definition: "Cabinet", instance_ids: cabinets.map(&:entityID) }],
      result.inspect)

# Two drawers sharing a definition in a cabinet placed twice: four drawers.
cabinet = FakeDefinition.new("Cabinet")
2.times { FakeInstance.new(cabinet) }
drawers = slats(2, cabinet)
result = pocket(server, drawers[0], "all_instances" => true)
check("counts multiply through the nesting",
      result.is_a?(Hash) && result[:result][:instances_affected] == 4, result.inspect)

# The door's cabinet sits in a room placed twice, beside a second, loose
# cabinet: the door shows up three times.
room = FakeDefinition.new("Room")
2.times { FakeInstance.new(room) }
cabinet = FakeDefinition.new("Cabinet")
FakeInstance.new(cabinet, room)
FakeInstance.new(cabinet)
door = slats(1, cabinet)[0]
err = pocket(server, door)
check("counts every route up to the model",
      err.is_a?(String) && err.include?("3 places") && err.include?("Room"), err.inspect)

cabinet = FakeDefinition.new("Cabinet")
FakeInstance.new(cabinet)
door = slats(1, cabinet)[0]
result = pocket(server, door)
check("a part inside a component placed once is cut without a flag",
      result.is_a?(Hash) && !result[:result].key?(:instances_affected), result.inspect)

cabinet = FakeDefinition.new("Cabinet")
2.times { FakeInstance.new(cabinet) }
pair = slats(2, cabinet)
result = pocket(server, pair[0], "make_unique" => true)
check("make_unique on a nested shared part is still refused",
      result.is_a?(String) && result.include?("Cabinet"), result.inspect)

cabinet = FakeDefinition.new("Cabinet")
2.times { FakeInstance.new(cabinet) }
legs = slats(4, cabinet)
rail = slats(1)[0]
err = finger(joiner, legs[0], rail, "make_unique" => true)
check("a joint into a board in a repeated component is refused",
      err.is_a?(String) && err.include?("Cabinet"), err.inspect)

puts
if $failures.zero?
  puts "All shared definition tests passed."
else
  puts "#{$failures} shared definition test(s) failed."
  exit 1
end
