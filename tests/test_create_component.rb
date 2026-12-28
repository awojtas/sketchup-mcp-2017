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

# A frustum is a round taper: a furniture leg with a smaller foot, or one that
# flares. Its diameter is the base; top_diameter is the other end.
[[[4.5, 4.5, 24], 3, "tapered leg"], [[10, 10, 1], 14, "squat flare"]].each do |dims, top, what|
  model = fresh_model
  server.send(:create_component, "type" => "frustum", "dimensions" => dims, "top_diameter" => top)
  group = model.active_entities.groups.first
  check("frustum, #{what}: comes out solid", group.manifold?)
  check("frustum, #{what}: is one undo step",
        model.operations == [[:start, "MCP create_component"], [:commit]], model.operations.inspect)

  wide = [dims[0], top].max
  size = group.bounds.to_a[2, 3].map { |v| (v * 2.54).round(3) }
  check("frustum, #{what}: spans its widest end and height", size == [wide, wide, dims[2]], size.inspect)
  corner = group.entities.points.transpose.map { |c| (c.min * 2.54).round(3) }
  check("frustum, #{what}: its corner is at the position", corner == [0, 0, 0], corner.inspect)
  ends = [0, dims[2]].map do |z|
    xs = group.entities.points.select { |p| (p[2] * 2.54 - z).abs < 1e-6 }.map { |p| p[0] * 2.54 }
    (xs.max - xs.min).round(3)
  end
  check("frustum, #{what}: base and top are the diameters asked for", ends == [dims[0], top], ends.inspect)

  caps, sides = group.entities.faces.partition { |f| f.normal.z.abs > 0.999 }
  check("frustum, #{what}: two caps and a side per segment", caps.length == 2 && sides.length == 24,
        "#{caps.length} caps, #{sides.length} sides")
  edges = group.entities.edges
  between_sides = edges.select { |e| e.faces.all? { |f| sides.include?(f) } }
  check("frustum, #{what}: the sides are softened", between_sides.all? { |e| e.soft && e.smooth })
  check("frustum, #{what}: the rims stay hard", (edges - between_sides).none?(&:soft))

  centre = [wide / 2.0, wide / 2.0, dims[2] / 2.0].map { |v| v / 2.54 }
  outward = group.entities.faces.all? do |f|
    mid = f.points.transpose.map { |c| c.inject(:+) / c.length }
    f.normal % Geom::Vector3d.new(*mid.zip(centre).map { |a, b| a - b }) > 0
  end
  check("frustum, #{what}: every face points outward", outward)
end

model = fresh_model
server.send(:create_component, "type" => "frustum", "dimensions" => [1.8, 1.8, 9.6],
                               "top_diameter" => 1.2, "units" => "in")
ends = [0, 9.6].map do |z|
  xs = model.active_entities.groups.first.entities.points.select { |p| (p[2] - z).abs < 1e-6 }.map(&:first)
  (xs.max - xs.min).round(3)
end
check("frustum: top_diameter follows units", ends == [1.8, 1.2], ends.inspect)

[[{ "type" => "frustum", "dimensions" => [4, 4, 20] }, "top_diameter"],
 [{ "type" => "frustum", "dimensions" => [4, 4, 20], "top_diameter" => 0 }, "top_diameter"],
 [{ "type" => "frustum", "dimensions" => [4, 4, 20], "top_diameter" => "3" }, "top_diameter"],
 [{ "type" => "frustum", "dimensions" => [4, 3, 20], "top_diameter" => 3 }, "equal"],
 [{ "type" => "cone", "dimensions" => [4, 4, 20], "top_diameter" => 3 }, "frustum"]].each do |spec, says|
  model = fresh_model
  err = attempt(server, :create_component, spec)
  check("refuses #{spec.inspect}", err && err.include?(says), err.inspect)
  check("#{spec.inspect}: nothing drawn or opened",
        model.active_entities.groups.empty? && model.operations.empty?)
end

model = fresh_model
server.send(:create_components, "items" => [
  { "type" => "frustum", "dimensions" => [4.5, 4.5, 24], "top_diameter" => 3 }
])
check("create_components builds a frustum", model.active_entities.groups.first.manifold?)

# A cube with top_dimensions is a square taper: a leg 4.5 cm square narrowing
# to 3 cm, or a top that flares past the base on one axis.
[[[4.5, 4.5, 24], [3, 3], "tapered leg"], [[4, 6, 10], [8, 5], "flared one way"]].each do |dims, top, what|
  model = fresh_model
  server.send(:create_component, "type" => "cube", "dimensions" => dims, "top_dimensions" => top)
  group = model.active_entities.groups.first
  check("tapered cube, #{what}: comes out solid", group.manifold?)
  check("tapered cube, #{what}: is one undo step",
        model.operations == [[:start, "MCP create_component"], [:commit]], model.operations.inspect)

  wide = [[dims[0], top[0]].max, [dims[1], top[1]].max]
  size = group.bounds.to_a[2, 3].map { |v| (v * 2.54).round(3) }
  check("tapered cube, #{what}: spans its widest end and height", size == wide + [dims[2]], size.inspect)
  corner = group.entities.points.transpose.map { |c| (c.min * 2.54).round(3) }
  check("tapered cube, #{what}: its corner is at the position", corner == [0, 0, 0], corner.inspect)
  ends = [0, dims[2]].map do |z|
    at = group.entities.points.select { |p| (p[2] * 2.54 - z).abs < 1e-6 }.map { |p| p.map { |v| v * 2.54 } }
    [0, 1].map { |a| [(at.map { |p| p[a] }.max - at.map { |p| p[a] }.min).round(3),
                      ((at.map { |p| p[a] }.max + at.map { |p| p[a] }.min) / 2).round(3)] }
  end
  check("tapered cube, #{what}: base and top are the sizes asked for, centred on each other",
        ends == [[[dims[0], wide[0] / 2.0], [dims[1], wide[1] / 2.0]],
                 [[top[0], wide[0] / 2.0], [top[1], wide[1] / 2.0]]], ends.inspect)
  check("tapered cube, #{what}: six faces", group.entities.faces.length == 6, group.entities.faces.length)
  check("tapered cube, #{what}: every edge stays hard", group.entities.edges.none?(&:soft))

  centre = (wide + [dims[2]]).map { |v| v / 2.0 / 2.54 }
  outward = group.entities.faces.all? do |f|
    mid = f.points.transpose.map { |c| c.inject(:+) / c.length }
    f.normal % Geom::Vector3d.new(*mid.zip(centre).map { |a, b| a - b }) > 0
  end
  check("tapered cube, #{what}: every face points outward", outward)
end

model = fresh_model
server.send(:create_component, "type" => "cube", "dimensions" => [1.8, 1.8, 9.6],
                               "top_dimensions" => [1.2, 1.2], "units" => "in")
xs = model.active_entities.groups.first.entities.points.select { |p| (p[2] - 9.6).abs < 1e-6 }.map(&:first)
check("tapered cube: top_dimensions follow units", (xs.max - xs.min).round(3) == 1.2, xs.inspect)

[[{ "type" => "cube", "top_dimensions" => [3] }, "top_dimensions"],
 [{ "type" => "cube", "top_dimensions" => [0, 3] }, "top_dimensions"],
 [{ "type" => "cube", "top_dimensions" => ["3", 3] }, "top_dimensions"],
 [{ "type" => "cube", "top_dimensions" => 3 }, "top_dimensions"],
 [{ "type" => "cylinder", "top_dimensions" => [3, 3] }, "cube"],
 [{ "type" => "frustum", "top_diameter" => 3, "top_dimensions" => [3, 3] }, "cube"]].each do |spec, says|
  model = fresh_model
  err = attempt(server, :create_component, spec)
  check("refuses #{spec.inspect}", err && err.include?(says), err.inspect)
  check("#{spec.inspect}: nothing drawn or opened",
        model.active_entities.groups.empty? && model.operations.empty?)
end

model = fresh_model
server.send(:create_components, "items" => [
  { "type" => "cube", "dimensions" => [4.5, 4.5, 24], "top_dimensions" => [3, 3] }
])
check("create_components builds a tapered cube", model.active_entities.groups.first.manifold?)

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

# component: true draws the part into a definition of that name and places an
# instance, so array_copy can repeat it as instances that share it.
class FakeDefinition
  attr_reader :name, :entities
  def initialize(name); @name = name; @entities = FakeEntities.new; @instances = 0; end
  def count_instances; @instances; end
  def placed(n); @instances += n; end
  def valid?; true; end
end

class FakeDefinitions
  attr_reader :added
  def initialize; @all = {}; @added = []; end
  def [](name); @all[name]; end
  def add(name); @added << name; @all[name] = FakeDefinition.new(name); end
end

class FakeInstance < Sketchup::ComponentInstance
  attr_reader :definition, :transformation
  def initialize(parent, definition, transformation)
    @parent, @definition, @transformation = parent, definition, transformation
  end
  def entityID; object_id; end
  def valid?; @parent.instances.include?(self); end
  def erase!; @parent.instances.delete(self); @definition.placed(-1); end
  def manifold?
    !@definition.entities.faces.empty? && @definition.entities.edges.all? { |e| e.faces.length == 2 }
  end
end

class FakeEntities
  def instances; @instances ||= []; end
  def length; @faces.length; end
  def clear!; @faces.clear; end
  def add_instance(definition, transformation)
    definition.placed(1)
    instances << FakeInstance.new(self, definition, transformation)
    instances.last
  end
end

class FakeModel
  def definitions; @definitions ||= FakeDefinitions.new; end
end

# What create_component reports back is test_return_values.rb's concern.
server.define_singleton_method(:after_state) { |entity| { id: entity.entityID } }

model = fresh_model
result = server.send(:create_component, "type" => "cube", "name" => "Leg", "component" => true,
                     "position" => [30, 0, 0], "dimensions" => [5, 5, 70])
leg = model.active_entities.instances.first
check("component: placed as an instance of a definition of that name",
      model.definitions.added == ["Leg"] && leg && leg.definition.name == "Leg",
      model.definitions.added.inspect)
check("component: no group is left behind", model.active_entities.groups.empty?)
check("component: its geometry is in the definition, and solid", leg && leg.manifold?)
check("component: the id returned is the instance's", leg && result[:id] == leg.entityID)
check("component: the instance is at the position asked for",
      leg && leg.transformation.offset.map { |v| (v * 2.54).round(3) } == [30, 0, 0],
      leg && leg.transformation.offset.inspect)

err = attempt(server, :create_component, "type" => "cube", "name" => "Leg", "component" => true)
check("component: a name already in use is refused",
      err && err.include?("already exists") && model.definitions.added == ["Leg"], err.inspect)

model = fresh_model
err = attempt(server, :create_component, "type" => "cube", "component" => true)
check("component without a name: refused before anything is made",
      err && err.include?("needs a name") && model.operations.empty?, err.inspect)
err = attempt(server, :create_component, "type" => "cube", "name" => "Leg", "component" => "yes")
check("component must be true or false", err && err.include?("true or false"), err.inspect)

# A failed part inside a transaction isn't undone by an abort the caller may
# never send, so its definition is emptied and the name can be used again.
model = fresh_model
server.send(:transaction, "action" => "start")
err = attempt(server, :create_component, "type" => "sphere", "name" => "Knob", "component" => true,
              "dimensions" => [0.00001] * 3)
check("component in a transaction: a failed part is removed",
      !err.nil? && model.active_entities.instances.empty?, err.inspect)
server.send(:create_component, "type" => "sphere", "name" => "Knob", "component" => true,
            "dimensions" => [3, 3, 3])
server.send(:transaction, "action" => "commit")
check("component in a transaction: its name can be used again",
      model.active_entities.instances.length == 1 && model.definitions.added == ["Knob"],
      model.definitions.added.inspect)

puts "\n#{$failures.zero? ? 'ALL TESTS PASSED' : "#{$failures} FAILURE(S)"}"
exit($failures.zero? ? 0 : 1)
