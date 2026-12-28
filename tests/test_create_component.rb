# Checks what create_component builds: closed solids, one undo step, the
# dimensions asked for or a refusal, smooth round faces, and an optional name.
#
# Runs outside SketchUp, against stand-ins that keep the faces drawn.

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

def attempt(server, tool, params)
  server.send(tool, params)
  nil
rescue StandardError => e
  e.message
end

server = SU_MCP::Server.new

%w[cube cylinder sphere cone].each do |type|
  model = fresh_model
  server.send(:create_component, "type" => type, "dimensions" => [10, 10, 10])
  group = model.active_entities.groups.first
  check("#{type}: comes out solid", group.manifold?)
  check("#{type}: is one undo step",
        model.operations == [[:start, "MCP create_component"], [:commit]], model.operations.inspect)

  size = group.bounds.to_a[2, 3].map { |v| (v * 2.54).round(3) }
  check("#{type}: spans 10 x 10 x 10 cm", size == [10, 10, 10], size.inspect)

  facets = group.entities.edges.select { |e| e.faces.length == 2 &&
    e.faces[0].normal.angle_between(e.faces[1].normal) < Math::PI / 4 }
  hard = facets.reject(&:soft)
  check("#{type}: facets between curved faces are softened", hard.empty?, "#{hard.length} hard")
  corners = group.entities.edges.select { |e| e.soft } - facets
  check("#{type}: corners stay hard", corners.empty?, "#{corners.length} softened")

  outward = group.entities.faces.all? do |f|
    centre = f.points.transpose.map { |c| c.inject(:+) / c.length }
    mid = [5, 5, 5].map { |v| v / 2.54 }
    f.normal % Geom::Vector3d.new(*centre.zip(mid).map { |a, b| a - b }) > 0
  end
  check("#{type}: every face points outward", outward)
end

# The same oversized request for each round type, which used to come out as
# a 10 x 10 part with nothing said.
{ "cylinder" => [10, 6, 10], "cone" => [10, 6, 10], "sphere" => [10, 10, 6] }.each do |type, dims|
  model = fresh_model
  err = attempt(server, :create_component, "type" => type, "dimensions" => dims)
  check("#{type} #{dims.inspect}: refused", err && err.include?("equal"), err.inspect)
  check("#{type} #{dims.inspect}: nothing drawn", model.active_entities.groups.empty?)
end

[[[10, -5, 0], "negative"], [[10, 10], "short"], [[10, "ten", 10], "non-numeric"],
 [[10, 10, 0.0 / 0], "NaN"]].each do |dims, what|
  model = fresh_model
  err = attempt(server, :create_component, "type" => "cube", "dimensions" => dims)
  check("cube with #{what} dimensions: refused", err && err.include?("dimensions"), err.inspect)
  check("cube with #{what} dimensions: nothing drawn or opened",
        model.active_entities.groups.empty? && model.operations.empty?)
end

[{ "position" => [0, 0] }, { "units" => "mm" }, { "type" => "torus" }, { "name" => 7 }].each do |bad|
  model = fresh_model
  err = attempt(server, :create_component, { "type" => "cube" }.merge(bad))
  check("refuses #{bad.inspect}", !err.nil?, "accepted")
  check("#{bad.inspect}: nothing drawn", model.active_entities.groups.empty?)
end

# A part that can't come out solid is taken back rather than left behind.
model = fresh_model
err = attempt(server, :create_component, "type" => "sphere", "dimensions" => [0.00001] * 3)
check("degenerate sphere: refused", !err.nil?, "accepted")
check("degenerate sphere: operation aborted", model.operations.last == [:abort], model.operations.inspect)

model = fresh_model
server.send(:create_component, "type" => "cube", "name" => "Left side")
check("name is given to the group", model.active_entities.groups.first.name == "Left side")
model = fresh_model
server.send(:create_component, "type" => "cube")
check("no name leaves the group unnamed", model.active_entities.groups.first.name == "")

# create_components still runs as ONE operation, not one per part.
model = fresh_model
server.send(:create_components, "items" => [
  { "type" => "cube", "name" => "a" }, { "type" => "sphere", "dimensions" => [4, 4, 4] }
])
check("create_components is one undo step",
      model.operations == [[:start, "MCP create_components"], [:commit]], model.operations.inspect)
check("create_components names its parts", model.active_entities.groups.map(&:name) == ["a", ""])

model = fresh_model
err = attempt(server, :create_components, "items" => [{ "type" => "cone", "dimensions" => [10, 6, 10] }])
check("create_components refuses an oval cone", err && err.include?("items[0]"), err.inspect)
check("create_components refused before opening an operation", model.operations.empty?)

# Inside batch or a transaction, create_component joins the operation that's
# already open. SketchUp doesn't nest them, so opening its own would commit
# theirs and leave their abort with nothing to undo.
model = fresh_model
server.send(:batch, "calls" => [{ "tool" => "create_component", "args" => { "type" => "cube" } },
                                { "tool" => "create_component", "args" => { "type" => "cone" } }])
check("in a batch: only the batch's operation is opened",
      model.operations == [[:start, "MCP batch"], [:commit]], model.operations.inspect)
check("in a batch: both parts drawn", model.active_entities.groups.length == 2)

model = fresh_model
server.send(:transaction, "action" => "start")
server.send(:create_component, "type" => "cube")
err = attempt(server, :create_component, "type" => "sphere", "dimensions" => [0.00001] * 3)
server.send(:transaction, "action" => "abort")
check("in a transaction: only the transaction's operation is opened",
      model.operations == [[:start, "MCP transaction"], [:abort]], model.operations.inspect)
check("in a transaction: a failed part is removed, the good one kept",
      !err.nil? && model.active_entities.groups.length == 1, model.active_entities.groups.length)

model = fresh_model
server.send(:create_component, "type" => "cube")
check("after the transaction: create_component opens its own again",
      model.operations == [[:start, "MCP create_component"], [:commit]], model.operations.inspect)

puts "\n#{$failures.zero? ? 'ALL TESTS PASSED' : "#{$failures} FAILURE(S)"}"
exit($failures.zero? ? 0 : 1)
