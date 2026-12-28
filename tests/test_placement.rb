# Checks that create_component puts a part's own origin where it was asked for.
#
# The shapes used to be drawn at the requested position inside a group whose
# origin stayed at 0,0,0. measure then reported position_cm as 0,0,0, and
# transform_component's absolute "position" landed off by the original offset.
#
# Runs outside SketchUp, against stand-ins that keep what was drawn.

$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)

require "fake_geometry"

$failures = 0
def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label} -- #{detail}")
  $failures += 1 unless ok
end

def near?(actual, expected)
  actual.length == expected.length && actual.zip(expected).all? { |a, b| (a - b).abs < 0.001 }
end

server = SU_MCP::Server.new
[["cube", {}], ["cylinder", {}], ["sphere", {}], ["cone", {}],
 ["frustum", { "top_diameter" => 6 }], ["cube", { "top_dimensions" => [6, 8] }]].each do |type, extra|
  model = FakeModel.new
  Sketchup.define_singleton_method(:active_model) { model }
  result = server.send(:create_component, { "type" => type,
                       "position" => [30, -20, 5], "dimensions" => [10, 10, 10] }.merge(extra))

  group  = model.active_entities.groups.first
  origin = group.transformation.offset.map { |v| v * 2.54 }
  world  = group.entities.points.map { |p| p.zip(group.transformation.offset).map { |a, b| (a + b) * 2.54 } }
  min    = world.transpose.map(&:min)
  max    = world.transpose.map(&:max)

  check("#{type}: its origin is the requested position", near?(origin, [30, -20, 5]), origin.inspect)
  check("#{type}: it still spans the requested space",
        near?(min, [30, -20, 5]) && near?(max, [40, -10, 15]), "#{min.inspect}..#{max.inspect}")

  # Returned so that confirming the part needs no measure round trip.
  after = result[:result] || {}
  bounds = after[:bounds_cm] || {}
  check("#{type}: returns its id", result[:id] == group.entityID && after[:id] == group.entityID, result.inspect)
  check("#{type}: returns where it is", near?(after[:position_cm] || [], [30, -20, 5]), after[:position_cm].inspect)
  check("#{type}: returns what it spans",
        near?(bounds[:min] || [], [30, -20, 5]) && near?(bounds[:max] || [], [40, -10, 15]), bounds.inspect)
  check("#{type}: returns solid state", after[:manifold] == true && after.key?(:volume_cm3), after.inspect)
end

puts "\n#{$failures.zero? ? 'ALL TESTS PASSED' : "#{$failures} FAILURE(S)"}"
exit($failures.zero? ? 0 : 1)
