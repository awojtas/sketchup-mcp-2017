# Checks the profile cut_groove and cut_rebate hand to cut_pocket: which face
# it lies on, where it sits across and along it, and what is refused before
# anything is cut. cut_pocket itself is stubbed; its own tests cover the cut.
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

$box = nil
$pocket = nil
$target = model.active_entities.add_group
class << server
  def world_bounds_cm(_target); $box; end
  def cut_pocket(params, tool); $pocket = params; $tool = tool; { success: true, result: { id: 1 } }; end
end

# The four corners as a set, rounded: the order is cut_pocket's concern.
def corners(points)
  points.map { |p| p.map { |v| v.round(6) } }.sort
end

def run(server, tool, params)
  $pocket = nil
  [server.send(tool, { "id" => $target.entityID }.merge(params)), nil]
rescue StandardError => e
  [nil, e.message]
end

puts "cut_groove"

# The box-bottom groove from the issue: on the inside face of a 1.2 cm front
# board, 0.6 cm up from the bottom edge, stopped 1.2 cm short of each end.
$box = { min: [0.0, 0.0, 0.0], max: [30.0, 1.2, 10.0] }
result, err = run(server, :cut_groove, "face" => "+y", "along" => "x", "from_edge" => "-z",
                  "offset" => 0.6, "width" => 0.6, "depth" => 0.6,
                  "start" => 1.2, "end" => 28.8)
check("box-bottom groove: the profile worked out by hand in the issue",
      $pocket && corners($pocket["points"]) ==
        corners([[1.2, 1.2, 0.6], [28.8, 1.2, 0.6], [28.8, 1.2, 1.2], [1.2, 1.2, 1.2]]),
      err || $pocket.inspect)
check("box-bottom groove: cut_pocket is told the caller was cut_groove", $tool == "cut_groove", $tool.inspect)
check("box-bottom groove: depth passed through", $pocket && $pocket["depth"] == 0.6, $pocket.inspect)
check("box-bottom groove: the result names the profile",
      result && result[:result][:profile_cm].length == 4, result.inspect)

# Measured from the far side, and full length by default.
$box = { min: [10.0, 5.0, 0.0], max: [40.0, 25.0, 1.8] }
_, err = run(server, :cut_groove, "face" => "+z", "along" => "x", "from_edge" => "+y",
             "offset" => 2, "width" => 1, "depth" => 0.5)
check("groove from +y edge, full length, on a part away from the origin",
      $pocket && corners($pocket["points"]) ==
        corners([[10, 22, 1.8], [40, 22, 1.8], [40, 23, 1.8], [10, 23, 1.8]]),
      err || $pocket.inspect)

_, err = run(server, :cut_groove, "face" => "-z", "along" => "y",
             "offset" => 3, "width" => 1, "depth" => 0.5)
check("groove on -z, from_edge defaults to the negative side",
      $pocket && corners($pocket["points"]) ==
        corners([[13, 5, 0], [14, 5, 0], [14, 25, 0], [13, 25, 0]]),
      err || $pocket.inspect)

_, err = run(server, :cut_groove, "face" => "+z", "along" => "x", "offset" => 1,
             "width" => 1, "depth" => 0.5, "make_unique" => true)
check("make_unique is passed on to cut_pocket",
      $pocket && $pocket["make_unique"] == true && !$pocket.key?("all_instances"),
      err || $pocket.inspect)

refusals = [
  [{ "face" => "z", "along" => "x" }, /face must be one of/],
  [{ "face" => "+z", "along" => "z" }, /along must lie in the face/],
  [{ "face" => "+z", "along" => "x", "from_edge" => "+x" }, /from_edge .* y axis/],
  [{ "face" => "+z", "along" => "x", "depth" => 1.8 }, /reaches through the part/],
  [{ "face" => "+z", "along" => "x", "offset" => 19.5 }, /runs off the face/],
  [{ "face" => "+z", "along" => "x", "offset" => -1 }, /offset must not be negative/],
  [{ "face" => "+z", "along" => "x", "width" => 0 }, /width must be greater than 0/],
  [{ "face" => "+z", "along" => "x", "start" => 20, "end" => 10 }, /0 <= start < end <= 30/],
  [{ "face" => "+z", "along" => "x", "end" => 31 }, /0 <= start < end/],
  [{ "face" => "+z", "along" => "x", "stop" => 3 }, /unknown argument\(s\): stop/]
]
refusals.each do |extra, pattern|
  _, err = run(server, :cut_groove, { "offset" => 1, "width" => 1, "depth" => 0.5 }.merge(extra))
  check("refused before cutting: #{extra.inspect}",
        err && err =~ pattern && $pocket.nil?, err.inspect)
end

_, err = run(server, :cut_groove, "face" => "+z", "along" => "x", "width" => 1, "depth" => 0.5)
check("refused before cutting: no offset", err && err.include?("offset is required") && $pocket.nil?, err.inspect)

puts "cut_rebate"

# A back-panel rebate on the inside face of a cabinet side.
$box = { min: [0.0, 0.0, 0.0], max: [1.8, 30.0, 70.0] }
_, err = run(server, :cut_rebate, "face" => "+x", "edge" => "+y", "width" => 1.2, "depth" => 0.6)
check("back-panel rebate: along the +y edge of the +x face, full height",
      $pocket && corners($pocket["points"]) ==
        corners([[1.8, 28.8, 0], [1.8, 30, 0], [1.8, 30, 70], [1.8, 28.8, 70]]),
      err || $pocket.inspect)

_, err = run(server, :cut_rebate, "face" => "+x", "edge" => "-z", "width" => 2,
             "depth" => 0.6, "start" => 5, "end" => 25)
check("stopped rebate along the bottom edge",
      $pocket && corners($pocket["points"]) ==
        corners([[1.8, 5, 0], [1.8, 25, 0], [1.8, 25, 2], [1.8, 5, 2]]),
      err || $pocket.inspect)

_, err = run(server, :cut_rebate, "face" => "+x", "edge" => "-x", "width" => 1, "depth" => 0.5)
check("rebate edge on the face's own axis refused",
      err && err.include?("another axis") && $pocket.nil?, err.inspect)

_, err = run(server, :cut_rebate, "face" => "+x", "edge" => "+y", "width" => 1,
             "depth" => 0.5, "offset" => 1)
check("a rebate takes no offset", err && err.include?("unknown argument(s): offset"), err.inspect)

# A part turned on the spot has bounds that are not its faces.
$box = { min: [0.0, 0.0, 0.0], max: [10.0, 10.0, 2.0] }
turned = Geom::Transformation.new([0.0, 0.0, 0.0])
s = Math.sqrt(0.5)
turned.define_singleton_method(:xaxis) { Geom::Vector3d.new(s, s, 0) }
turned.define_singleton_method(:yaxis) { Geom::Vector3d.new(-s, s, 0) }
$target.transformation = turned
_, err = run(server, :cut_rebate, "face" => "+z", "edge" => "+y", "width" => 1, "depth" => 0.5)
check("rotated part refused", err && err.include?("rotated off the world axes") && $pocket.nil?, err.inspect)

# A quarter turn leaves it square to the axes.
turned.define_singleton_method(:xaxis) { Geom::Vector3d.new(0, 1, 0) }
turned.define_singleton_method(:yaxis) { Geom::Vector3d.new(-1, 0, 0) }
_, err = run(server, :cut_rebate, "face" => "+z", "edge" => "+y", "width" => 1, "depth" => 0.5)
check("quarter-turned part accepted", err.nil? && $pocket, err.inspect)

puts "dispatch"
$target.transformation = Geom::Transformation.new([0.0, 0.0, 0.0])
%w[cut_groove cut_rebate].each do |tool|
  args = tool == "cut_groove" ? { "face" => "+z", "along" => "x", "offset" => 1 } : { "face" => "+z", "edge" => "+y" }
  $pocket = nil
  resp = server.send(:handle_tool_call, "params" => { "name" => tool,
                     "arguments" => { "id" => $target.entityID, "width" => 1, "depth" => 0.5 }.merge(args) }, "id" => 1)
  check("#{tool} is dispatched", resp[:error].nil? && $pocket, resp.inspect)
end

puts($failures.zero? ? "\nAll passed." : "\n#{$failures} failed.")
exit($failures.zero? ? 0 : 1)
