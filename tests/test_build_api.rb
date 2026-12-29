# Checks SU_MCP::Build, the tools' geometry code as a build script loaded
# with eval_ruby calls it: that each call reaches its tool with the lengths
# and IDs the tool expects, returns entities, and joins eval_ruby's operation
# so the script stays one undo step.
#
# Runs outside SketchUp, against a model that records its operations.

$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)
require "fake_geometry"

$failures = 0
def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label} -- #{detail}")
  $failures += 1 unless ok
end

def fresh_model
  model = FakeModel.new
  Sketchup.define_singleton_method(:active_model) { model }
  model
end

def script(server, code)
  server.send(:eval_ruby, "code" => code)[:result][:value]
rescue StandardError => e
  e.message
end

server = SU_MCP::Server.new

# cut_pocket against a stand-in solid, as in test_operations.rb: the volume
# after the cut decides whether it is accepted. The profile and depth it
# draws with are kept for checking.
$after_volume = 900.0
class << server
  def world_cm_to_local(_target, p); p; end
  def draw_profile(_entities, pts); $profile = pts; :face; end
  def pushpull_into(_face, _entities, depth); $pushed = depth; $cut_done = true; end
  def hole_faces(_target); $faces; end
  def solid_stats(group)
    volume = $cut_done ? $after_volume : 1000.0
    { manifold: true, volume_cm3: volume, bounds_cm: { min: [0, 0, 0], max: [10, 10, 10] } }
  end
end

# A named part, made by create_component's own code, inside the script's
# operation.
model = fresh_model
id = script(server, 'SU_MCP::Build.part("Rail", [0, 0, 40], [60, 4, 8]).entityID')
rail = model.active_entities.groups.first
check("part: returns the entity create_component made", rail && id == rail.entityID, id.inspect)
check("part: named", rail && rail.name == "Rail", rail && rail.name.inspect)
check("part: centimetres", rail && (rail.bounds.width - 60 / 2.54).abs < 1e-9 &&
                           (rail.bounds.depth - 8 / 2.54).abs < 1e-9, rail && rail.bounds.inspect)
check("part: one operation, the script's",
      model.operations == [[:start, "MCP eval_ruby"], [:commit]], model.operations.inspect)

model = fresh_model
script(server, 'SU_MCP::Build.part("Rail", [0, 0, 400], [600, 40, 80], units: "mm")')
rail = model.active_entities.groups.first
check("part: millimetres", rail && (rail.bounds.width - 60 / 2.54).abs < 1e-9 &&
                           (rail.bounds.min.z - 40 / 2.54).abs < 1e-9, rail && rail.bounds.inspect)

err = script(server, 'SU_MCP::Build.part("Rail", [0, 0, 0], [1, 1, 1], units: "in")')
check("part: units other than cm and mm are refused", err.to_s.include?('"cm" or "mm"'), err.inspect)

# A frustum: the same part the create_component tool makes, top_diameter
# scaled like the other lengths.
model = fresh_model
server.send(:create_component, "type" => "frustum", "position" => [0, 0, 0],
                               "dimensions" => [4, 4, 40], "top_diameter" => 2.5)
tool_points = model.active_entities.groups.first.entities.points
[['SU_MCP::Build.part("Leg", [0, 0, 0], [4, 4, 40], type: "frustum", top_diameter: 2.5)', "cm"],
 ['SU_MCP::Build.part("Leg", [0, 0, 0], [40, 40, 400], type: "frustum", top_diameter: 25, units: "mm")',
  "mm"]].each do |code, units|
  model = fresh_model
  result = script(server, code)
  leg = model.active_entities.groups.first
  check("part: a frustum in #{units}, as create_component makes it",
        leg && leg.entities.points.length == tool_points.length &&
        leg.entities.points.zip(tool_points).all? { |a, b| a.to_a.zip(b.to_a).all? { |p, q| (p - q).abs < 1e-9 } },
        result.inspect)
end

# A bore: cut_hole's round profile on the face, pushed in by cut_pocket.
model = fresh_model
$cut_done = false
$faces = hole_box([0, 0, 0], [60, 4, 8])
script(server, <<-RUBY)
  b = SU_MCP::Build
  rail = b.part("Rail", [0, 0, 0], [60, 4, 8])
  b.bore(rail, [300, 20, 80], [0, 0, -1], 8, 30, units: "mm")
RUBY
check("bore: a round profile", $profile && $profile.length == SU_MCP::Server::ROUND_SEGMENTS, $profile.inspect)
check("bore: lying on the face, centred where asked, at the diameter asked",
      $profile && $profile.all? { |p| (p[2] - 8).abs < 1e-9 && (Math.hypot(p[0] - 30, p[1] - 2) - 0.4).abs < 1e-9 },
      $profile.inspect)
check("bore: to the depth asked", $pushed && ($pushed - 3 / 2.54).abs < 1e-9, $pushed.inspect)
check("bore: still one operation",
      model.operations == [[:start, "MCP eval_ruby"], [:commit]], model.operations.inspect)

model = fresh_model
$cut_done = false
$faces = [hole_face([1, 1, 0], [[-10, 30, 0], [30, -10, 0], [30, -10, 40], [-10, 30, 40]])]
script(server, 'r = SU_MCP::Build.part("Side", [0, 0, 0], [2, 40, 40]); SU_MCP::Build.bore(r, [0, 20, 20], [1, 1, 0], 1, 1)')
on_plane = $profile && $profile.all? { |p| (p[0] + p[1] - 20).abs < 1e-9 }
check("bore: an oblique face's plane", on_plane, $profile.inspect)

model = fresh_model
$cut_done = false
$pushed = nil
$faces = hole_box([0, 0, 0], [60, 4, 8])
script(server, 'r = SU_MCP::Build.part("Rail", [0, 0, 0], [60, 4, 8]); SU_MCP::Build.bore(r, [30, 0, 4], [0, 1, 0], 0.8, through: true)')
check("bore: through, to the far side", $pushed && ($pushed - 4 / 2.54).abs < 1e-9, $pushed.inspect)

model = fresh_model
$cut_done = false
$profile = nil
err = script(server, 'r = SU_MCP::Build.part("Rail", [0, 0, 0], [60, 4, 8]); SU_MCP::Build.bore(r, [30, 0.2, 8], [0, 0, 1], 0.8, 1)')
check("bore: a circle off the face's edge is refused, as cut_hole refuses it",
      $profile.nil? && err.to_s.include?("past the edge of the +z face") &&
        model.operations == [[:start, "MCP eval_ruby"], [:abort]], [err, model.operations].inspect)
# Refused before cut_hole opened anything, so eval_ruby's own abort undid the
# part; the message has to say so all the same (#131).
check("bore: a refusal says the whole script was undone",
      err.to_s.include?("undid everything the script had done"), err.inspect)

# A failed cut undoes the whole script, once, and says so.
model = fresh_model
$cut_done = false
$faces = hole_box([0, 0, 0], [60, 4, 8])
$after_volume = 1000.0  # removed nothing: refused after the cut was made
err = script(server, 'r = SU_MCP::Build.part("Rail", [0, 0, 0], [60, 4, 8]); SU_MCP::Build.bore(r, [30, 2, 8], [0, 0, 1], 1, 1)')
check("failed bore: the script's operation is aborted once",
      model.operations == [[:start, "MCP eval_ruby"], [:abort]], model.operations.inspect)
check("failed bore: the error is the tool's, and says the script was undone",
      err.include?("removed no material") && err.include?("undid everything the script had done"), err.inspect)

# A script that rescues the failure and carries on is still refused.
model = fresh_model
$cut_done = false
err = script(server, 'r = SU_MCP::Build.part("Rail", [0, 0, 0], [60, 4, 8]); ' \
                     'begin; SU_MCP::Build.bore(r, [30, 2, 8], [0, 0, 1], 1, 1); rescue; end; 1')
check("rescued failure: still reported, and the operation aborted once",
      err.to_s.include?("cut_hole failed") && model.operations == [[:start, "MCP eval_ruby"], [:abort]] &&
        !err.to_s.include?("undid everything the script had done"),
      [err, model.operations].inspect)
$after_volume = 900.0

# A failed part erases only itself; the script's error aborts the operation.
model = fresh_model
err = script(server, 'SU_MCP::Build.part("A", [0, 0, 0], [1, 1, 1]); SU_MCP::Build.part("B", [0, 0, 0], [0.00001] * 3, type: "sphere")')
check("failed part: the script's operation is aborted once",
      err.is_a?(String) && model.operations == [[:start, "MCP eval_ruby"], [:abort]],
      [err, model.operations].inspect)

# After a failure, scripts and tools open their own operations again.
model = fresh_model
script(server, 'SU_MCP::Build.part("A", [0, 0, 0], [1, 1, 1])')
server.send(:create_component, "type" => "cube")
check("after a failure: the next script and tool each open their own",
      model.operations == [[:start, "MCP eval_ruby"], [:commit], [:start, "MCP create_component"], [:commit]],
      model.operations.inspect)

# Joints go to the joint tools with IDs and centimetres, and give back the
# boards. The cuts themselves are test_joinery.rb's.
calls = []
server.define_singleton_method(:create_mortise_tenon) do |params|
  calls << params
  { success: true, result: { boards: [{ id: params["mortise_id"] }, { id: params["tenon_id"] }] } }
end
server.define_singleton_method(:create_dovetail) do |params|
  calls << params
  { success: true, result: { boards: [{ id: params["tail_id"] }, { id: params["pin_id"] }] } }
end
model = fresh_model
same = script(server, <<-RUBY)
  b = SU_MCP::Build
  leg  = b.part("Leg", [0, 0, 0], [4, 4, 48])
  rail = b.part("Rail", [0, 0, 40], [60, 4, 8])
  joined = b.mortise_tenon(leg, rail, width: 20, units: "mm")
  tails = b.dovetail(leg.entityID, rail, angle: 8)
  joined.map(&:entityID) == [leg.entityID, rail.entityID] && tails.map(&:entityID) == joined.map(&:entityID)
RUBY
leg, rail = model.active_entities.groups
check("mortise_tenon: returns the boards", same == true, same.inspect)
check("mortise_tenon: by ID, in centimetres, unset options left to the tool",
      calls[0] == { "mortise_id" => leg.entityID, "tenon_id" => rail.entityID, "width" => 2.0 }, calls[0].inspect)
check("dovetail: an ID or an entity, angle passed as is",
      calls[1] == { "tail_id" => leg.entityID, "pin_id" => rail.entityID, "angle" => 8 }, calls[1].inspect)

# instance names a definition by GUID, which, unlike its name, is unique.
placed = nil
server.define_singleton_method(:place_instance) do |params|
  placed = params
  { id: Sketchup.active_model.active_entities.add_group.entityID, success: true }
end
model = fresh_model
defn = Struct.new(:name, :guid).new("Leg", "guid-leg")
result = SU_MCP::Build.with_server(server) { SU_MCP::Build.instance(defn, [100, 0, 0], rotation: [0, 0, 90], units: "mm") }
check("instance: by GUID, in centimetres, returning the instance",
      placed == { "definition" => "guid-leg", "position" => [10.0, 0.0, 0.0], "rotation" => [0, 0, 90] } &&
        result == model.active_entities.groups.first, [placed, result].inspect)
SU_MCP::Build.with_server(server) { SU_MCP::Build.instance("Leg", [0, 0, 0]) }
check("instance: or by name", placed["definition"] == "Leg", placed.inspect)

# Inside a batch, a script's calls join the batch's operation.
model = fresh_model
server.send(:batch, "calls" => [{ "tool" => "eval_ruby", "args" => { "code" => 'SU_MCP::Build.part("A", [0, 0, 0], [1, 1, 1])' } }])
check("in a batch: only the batch's operation is opened",
      model.operations == [[:start, "MCP batch"], [:commit]], model.operations.inspect)

# From the Ruby Console, there's no script: the extension's own server runs
# the tool, which opens its own operation.
model = fresh_model
console = SU_MCP::Build.part("A", [0, 0, 0], [1, 1, 1])
check("from the console: the extension's server, its own operation",
      console && SU_MCP::Build.server.equal?(SU_MCP.server) &&
        model.operations == [[:start, "MCP create_component"], [:commit]], model.operations.inspect)

puts
if $failures.zero?
  puts "ALL TESTS PASSED"
else
  puts "#{$failures} FAILED"
  exit 1
end
