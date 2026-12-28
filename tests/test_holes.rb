# Checks the ring cut_hole hands to cut_pocket -- on the face, centred, at the
# diameter and depth asked -- and what it refuses before anything is cut: a
# circle off the face's edge, a centre on no face, a depth through the far
# side, and a through hole with no parallel far face to come out of (#99).
# cut_pocket itself is stubbed; its own tests cover the cut.
#
# Runs outside SketchUp.

$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)
require "fake_geometry"

$failures = 0
def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label} -- #{detail}")
  $failures += 1 unless ok
end

model = FakeModel.new
Sketchup.define_singleton_method(:active_model) { model }
server = SU_MCP::Server.new

$faces = []
$pocket = nil
$target = model.active_entities.add_group
class << server
  def hole_faces(_target); $faces; end
  def cut_pocket(params, tool); $pocket = params; $tool = tool; { success: true, result: { id: 1, removed_cm3: 1.0 } }; end
end

def run(server, params)
  $pocket = nil
  [server.send(:cut_hole, { "id" => $target.entityID }.merge(params)), nil]
rescue StandardError => e
  [nil, e.message]
end

def on_circle?(points, centre, radius, axis)
  points.all? do |p|
    off = (0..2).reject { |k| k == axis }.map { |k| p[k] - centre[k] }
    (p[axis] - centre[axis]).abs < 1e-9 && (Math.hypot(*off) - radius).abs < 1e-9
  end
end

puts "cut_hole"

# The issue's dowel: Ø8 mm, 37 mm deep, into the top of a 4 x 4 cm leg.
$faces = hole_box([0, 0, 0], [4, 4, 48])
result, err = run(server, "centre" => [2, 2, 48], "normal" => [0, 0, 1], "diameter" => 0.8, "depth" => 3.7)
check("dowel hole: cut", err.nil? && $pocket, err.inspect)
check("dowel hole: cut_pocket is told the caller was cut_hole", $tool == "cut_hole", $tool.inspect)
check("dowel hole: a 24-sided ring", $pocket && $pocket["points"].length == 24, $pocket.inspect)
check("dowel hole: on the face, centred, at the diameter asked",
      $pocket && on_circle?($pocket["points"], [2, 2, 48], 0.4, 2), $pocket.inspect)
check("dowel hole: to the depth asked", $pocket && ($pocket["depth"] - 3.7).abs < 1e-9, $pocket.inspect)
check("dowel hole: result says what was bored",
      result && result[:result][:diameter_cm] == 0.8 && result[:result][:through] == false &&
        result[:result][:centre_cm] == [2.0, 2.0, 48.0] && result[:result][:removed_cm3] == 1.0,
      result.inspect)

_, err = run(server, "centre" => [2, 2, 48], "normal" => [0, 0, -5], "diameter" => 0.8, "depth" => 3.7)
check("normal's sign and length don't matter", err.nil? && $pocket, err.inspect)

_, err = run(server, "centre" => [2, 2, 48.0004], "normal" => [0, 0, 1], "diameter" => 0.8, "depth" => 1)
check("a centre a rounding error off the face is put back on it",
      err.nil? && $pocket && $pocket["points"].all? { |p| (p[2] - 48).abs < 1e-9 }, err.inspect)

_, err = run(server, "centre" => [2, 2, 48], "normal" => [0, 0, 1], "diameter" => 0.8, "depth" => 1, "segments" => 8)
check("segments", err.nil? && $pocket && $pocket["points"].length == 8, err.inspect)

# A side face: the ring lies in the y-z plane.
$faces = hole_box([0, 0, 0], [60, 4, 8])
_, err = run(server, "centre" => [60, 2, 4], "normal" => [1, 0, 0], "diameter" => 1, "depth" => 3)
check("end face: ring on x = 60", err.nil? && $pocket && on_circle?($pocket["points"], [60, 2, 4], 0.5, 0),
      err.inspect)

puts "through"
$faces = hole_box([0, 0, 0], [60, 4, 8])
result, err = run(server, "centre" => [30, 0, 4], "normal" => [0, -1, 0], "diameter" => 0.8, "through" => true)
check("through: bored to the far side", err.nil? && $pocket && ($pocket["depth"] - 4).abs < 1e-9,
      [err, $pocket].inspect)
check("through: said in the result", result && result[:result][:through] == true, result.inspect)

_, err = run(server, "centre" => [30, 0, 4], "normal" => [0, 1, 0], "diameter" => 0.8, "depth" => 2, "through" => true)
check("depth and through together refused", err.to_s.include?("depth or through"), err.inspect)

_, err = run(server, "centre" => [30, 0, 4], "normal" => [0, 1, 0], "diameter" => 0.8, "depth" => 4)
check("depth reaching the far side refused, pointing at through",
      err.to_s.include?("reaches the far side") && err.include?("through: true") && $pocket.nil?, err.inspect)

# A rebate along the bottom: the underside steps up from z = 0 to z = 2 at
# x = 30. A hole from the top just past the step would come out across it.
$faces = [hole_face([0, 0, 1], [[0, 0, 8], [60, 0, 8], [60, 4, 8], [0, 4, 8]]),
          hole_face([0, 0, -1], [[0, 0, 0], [0, 4, 0], [30, 4, 0], [30, 0, 0]]),
          hole_face([0, 0, -1], [[30, 0, 2], [30, 4, 2], [60, 4, 2], [60, 0, 2]]),
          hole_face([1, 0, 0], [[30, 0, 0], [30, 4, 0], [30, 4, 2], [30, 0, 2]])]
_, err = run(server, "centre" => [30.2, 2, 8], "normal" => [0, 0, 1], "diameter" => 0.8, "through" => true)
check("through across a step refused, naming the face it would come out of",
      err.to_s.include?("would come out 0.2 cm past") && err.include?("-z face spanning [30.0, 0.0, 2.0]") &&
        $pocket.nil?, err.inspect)
_, err = run(server, "centre" => [45, 2, 8], "normal" => [0, 0, 1], "diameter" => 0.8, "through" => true)
check("through clear of the step: bored to the step's underside",
      err.nil? && $pocket && ($pocket["depth"] - 6).abs < 1e-9, [err, $pocket].inspect)
_, err = run(server, "centre" => [45, 2, 8], "normal" => [0, 0, 1], "diameter" => 0.8, "depth" => 7)
check("depth past the step's underside refused", err.to_s.include?("reaches the far side, 6.0 cm"), err.inspect)

# A chamfered underside: the far side isn't parallel, so push/pull can't
# open it.
$faces = [hole_face([0, 0, 1], [[0, 0, 8], [60, 0, 8], [60, 4, 8], [0, 4, 8]]),
          hole_face([0, 3, -4], [[0, 0, 0], [60, 0, 0], [60, 4, 3], [0, 4, 3]])]
_, err = run(server, "centre" => [30, 2, 8], "normal" => [0, 0, 1], "diameter" => 0.8, "through" => true)
check("through to a sloping far side refused", err.to_s.include?("far side parallel") && $pocket.nil?, err.inspect)

puts "off the face"
$faces = hole_box([0, 0, 0], [60, 4, 8])
_, err = run(server, "centre" => [30, 0.2, 8], "normal" => [0, 0, 1], "diameter" => 0.8, "depth" => 1)
check("circle over the edge refused, naming the face and the overhang",
      err.to_s.include?("runs 0.2 cm past the edge of the +z face spanning [0.0, 0.0, 8.0] to [60.0, 4.0, 8.0]") &&
        $pocket.nil?, err.inspect)
_, err = run(server, "centre" => [30, 0.4, 8], "normal" => [0, 0, 1], "diameter" => 0.8, "depth" => 1)
check("circle touching the edge refused", err.to_s.include?("runs up to the edge") && $pocket.nil?, err.inspect)
_, err = run(server, "centre" => [30, 2, 9], "normal" => [0, 0, 1], "diameter" => 0.8, "depth" => 1)
check("centre off every face refused", err.to_s.include?("is not on a face") && $pocket.nil?, err.inspect)
_, err = run(server, "centre" => [30, 2, 8], "normal" => [1, 0, 0], "diameter" => 0.8, "depth" => 1)
check("normal not square to the face refused", err.to_s.include?("is not on a face") && $pocket.nil?, err.inspect)

# A hole already through the face: its rim is an edge of the face too.
$faces = hole_box([0, 0, 0], [60, 4, 8])
rim = (0...24).map { |i| a = 2 * Math::PI * i / 24; [(30 + 0.4 * Math.cos(a)) / 2.54, (2 + 0.4 * Math.sin(a)) / 2.54, 8 / 2.54] }
$faces[0][:edges] += rim.each_with_index.map { |p, i| [p, rim[(i + 1) % 24]] }
_, err = run(server, "centre" => [30.6, 2, 8], "normal" => [0, 0, 1], "diameter" => 0.8, "depth" => 1)
check("circle overlapping an existing hole refused", err.to_s.include?("past the edge") && $pocket.nil?, err.inspect)

puts "arguments"
$faces = hole_box([0, 0, 0], [60, 4, 8])
good = { "centre" => [30, 2, 8], "normal" => [0, 0, 1], "diameter" => 0.8, "depth" => 1 }
[[{ "diameter" => 0 }, "diameter must be greater than 0"],
 [{ "depth" => nil }, "depth must be greater than 0"],
 [{ "depth" => -1 }, "depth must be greater than 0"],
 [{ "centre" => [30, 2] }, "centre must be [x, y, z]"],
 [{ "normal" => [0, 0, 0] }, "normal must be a non-zero"],
 [{ "segments" => 4 }, "segments must be a whole number from 6 to 96"],
 [{ "segments" => 12.5 }, "segments must be a whole number from 6 to 96"],
 [{ "radius" => 1 }, "unknown argument(s): radius"]].each do |change, message|
  _, err = run(server, good.merge(change))
  check("refused: #{change.inspect}", err.to_s.include?(message) && $pocket.nil?, err.inspect)
end

_, err = run(server, good.merge("make_unique" => true))
check("make_unique is passed on to cut_pocket", err.nil? && $pocket && $pocket["make_unique"] == true, err.inspect)
_, err = run(server, good.merge("all_instances" => true))
check("all_instances is passed on to cut_pocket", err.nil? && $pocket && $pocket["all_instances"] == true, err.inspect)

puts "dispatch"
$pocket = nil
resp = server.send(:handle_tool_call, "params" => { "name" => "cut_hole",
                   "arguments" => { "id" => $target.entityID }.merge(good) }, "id" => 1)
check("cut_hole is dispatched", resp[:error].nil? && $pocket, resp.inspect)

puts($failures.zero? ? "\nAll passed." : "\n#{$failures} failed.")
exit($failures.zero? ? 0 : 1)
