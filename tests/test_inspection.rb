# Checks the inspection tools report what the model actually is.
#
# - ping's solid_tools must be false on Make. Make defines Group#subtract and
#   friends, then raises "'subtract' is a Pro only feature" when they are
#   called, so the method being present proves nothing.
# - list_definitions must not call a group's definition a component.
# - list_instances' bounds filter is in centimetres, like every other length.
# - check_model must not report two closed solids that merely touch: their
#   back-to-back faces are buried inside the pair, so nothing can flicker.
#
# Runs outside SketchUp, against stand-ins.

$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)

Pt = Struct.new(:x, :y, :z) do
  def to_a; [x, y, z]; end
end
Box = Struct.new(:min, :max)
Vec = Struct.new(:x, :y, :z) do
  def %(other); x * other.x + y * other.y + z * other.z; end
end

module Sketchup
  class Group
    attr_reader :entityID, :name, :bounds
    def initialize(id, name, bounds); @entityID = id; @name = name; @bounds = bounds; end
    def subtract(*); raise "'subtract' is a Pro only feature."; end
    def union(*); raise "'union' is a Pro only feature."; end
  end
  class ComponentInstance; end
end

FakeDefinition = Struct.new(:name, :is_group, :is_image) do
  def guid; "g-#{name}"; end
  def count_instances; 1; end
  def group?; is_group; end
  def image?; is_image; end
end

FakeModel = Struct.new(:definitions, :entities)

$failures = 0
def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label} -- #{detail}")
  $failures += 1 unless ok
end

server = SU_MCP::Server.new

# ── #42: solid_tools ────────────────────────────────────────────────────
Sketchup.define_singleton_method(:is_pro?) { false }
check("Make: solid_tools is false although Group#subtract exists",
      server.send(:solid_tools_available?) == false)
Sketchup.define_singleton_method(:is_pro?) { true }
check("Pro (or the Make trial): solid_tools is true",
      server.send(:solid_tools_available?) == true)
Sketchup.define_singleton_method(:is_pro?) { raise NoMethodError }
check("is_pro? unanswerable: solid_tools is false, not assumed",
      server.send(:solid_tools_available?) == false)
Sketchup.define_singleton_method(:is_pro?) { false }

# ── #50: list_definitions ───────────────────────────────────────────────
model = FakeModel.new([FakeDefinition.new("Chair", false, false),
                       FakeDefinition.new("Group#1", true, false),
                       FakeDefinition.new("Photo", false, true)], [])
Sketchup.define_singleton_method(:active_model) { model }
defs = server.send(:list_definitions, "include_bounds" => false)[:result][:definitions]
by_name = Hash[defs.map { |d| [d[:name], d[:is_component]] }]
check("a component definition is a component", by_name["Chair"] == true, by_name.inspect)
check("a group's definition is not a component", by_name["Group#1"] == false, by_name.inspect)
check("an image's definition is not a component", by_name["Photo"] == false, by_name.inspect)

# ── #51: list_instances bounds filter in cm ─────────────────────────────
# A 10 cm cube at 100..110 cm on x, i.e. 39.37..43.31 in.
inch = 1 / 2.54
cube = Sketchup::Group.new(7, "Cube", Box.new(Pt.new(100 * inch, 0, 0), Pt.new(110 * inch, 10 * inch, 10 * inch)))
model.entities.replace([cube])
found = lambda do |bounds|
  server.send(:list_instances, "bounds" => bounds)[:result][:instances].map { |i| i[:id] }
end
check("a cm window around the cube finds it",
      found.call("min" => [95, -5, -5], "max" => [105, 5, 5]) == [7])
check("a window that covers it only if read as inches does not",
      found.call("min" => [40, 0, 0], "max" => [45, 10, 10]) == [])
begin
  server.send(:list_instances, "bounds" => { "min" => [0, 0, 0] })
  check("a bounds filter missing max is refused, not ignored", false, "no error")
rescue RuntimeError => e
  check("a bounds filter missing max is refused, not ignored", e.message.include?("bounds"), e.message)
end
model.entities.replace([])
begin
  server.send(:list_instances, "bounds" => { "min" => [0, 0, 0] })
  check("a bad bounds filter is refused on an empty model too", false, "no error")
rescue RuntimeError => e
  check("a bad bounds filter is refused on an empty model too", e.message.include?("bounds"), e.message)
end

# ── #49: check_model, parts that touch ──────────────────────────────────
up   = Vec.new(0, 0, 1)
down = Vec.new(0, 0, -1)
check("two solids back to back are contact, not an overlap",
      server.send(:solid_contact?, { normal: up, solid: true }, { normal: down, solid: true }))
check("two solids facing the same way share volume: still reported",
      !server.send(:solid_contact?, { normal: up, solid: true }, { normal: up, solid: true }))
check("a loose face on a solid can still flicker: still reported",
      !server.send(:solid_contact?, { normal: up, solid: true }, { normal: down, solid: false }))

puts "\n#{$failures.zero? ? 'ALL TESTS PASSED' : "#{$failures} FAILURE(S)"}"
exit($failures.zero? ? 0 : 1)
