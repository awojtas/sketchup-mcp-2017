# Checks set_material's colour handling, snapshot's standard views, array_copy
# of component instances, and how chamfer_edges and fillet_edges group edges.
#
# set_material turned any name it did not know into a wood colour; snapshot
# could only render the current camera; and array_copy called #copy, which a
# ComponentInstance does not have.
#
# Runs outside SketchUp, against stand-ins that record what was asked of them.

$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)

module Geom
  class Point3d
    attr_reader :x, :y, :z
    def initialize(x, y, z); @x, @y, @z = x.to_f, y.to_f, z.to_f; end
    def offset(v, d); Point3d.new(x + v.x * d, y + v.y * d, z + v.z * d); end
    def distance(o); Math.sqrt((x - o.x)**2 + (y - o.y)**2 + (z - o.z)**2); end
    def to_a; [x, y, z]; end
  end

  class Vector3d
    attr_reader :x, :y, :z
    def initialize(x, y, z); @x, @y, @z = x.to_f, y.to_f, z.to_f; end
    def normalize
      l = Math.sqrt(x * x + y * y + z * z)
      Vector3d.new(x / l, y / l, z / l)
    end
    def to_a; [x, y, z]; end
  end

  class BoundingBox
    def initialize; @pts = []; end
    def add(other); @pts.concat(other.points); self; end
    def points; @pts; end
    def empty?; @pts.empty?; end
    def corner(i)
      lo = (0..2).map { |a| @pts.map { |p| p.to_a[a] }.min }
      hi = (0..2).map { |a| @pts.map { |p| p.to_a[a] }.max }
      Point3d.new(*(0..2).map { |a| i[a] == 1 ? hi[a] : lo[a] })
    end
    def center
      Point3d.new(*(0..2).map { |i| @pts.map { |p| p.to_a[i] }.minmax.inject(:+) / 2.0 })
    end
    def diagonal
      lo = (0..2).map { |i| @pts.map { |p| p.to_a[i] }.min }
      hi = (0..2).map { |i| @pts.map { |p| p.to_a[i] }.max }
      Math.sqrt((0..2).inject(0.0) { |s, i| s + (hi[i] - lo[i])**2 })
    end
  end

  class Transformation
    def self.translation(v); new; end
  end
end

def box(*pts)
  b = Geom::BoundingBox.new
  b.points.concat(pts.map { |p| Geom::Point3d.new(*p) })
  b
end

module Sketchup
  class Color
    attr_reader :rgb
    def initialize(*rgb); @rgb = rgb; end
  end

  class Camera
    attr_reader :eye, :target, :up, :fov
    attr_accessor :height
    def initialize(eye, target, up, perspective = true, fov = 30.0)
      @eye, @target, @up, @perspective, @fov = eye, target, up, perspective, fov
    end
    def perspective?; @perspective; end
  end

  class Group; end
  class ComponentInstance; end
  class Face; end
end

class FakeMaterial
  attr_accessor :color, :alpha
  attr_reader :name
  def initialize(name); @name = name; end
end

class FakeMaterials
  attr_reader :added
  def initialize(existing = {}); @all = existing; @added = []; end
  def [](name); @all[name]; end
  def add(name); @added << name; @all[name] = FakeMaterial.new(name); end
end

class FakeLayer
  def initialize(visible); @visible = visible; end
  def visible?; @visible; end
end

class FakePart
  attr_accessor :material, :hidden, :layer
  attr_reader :entityID
  def initialize(id, bounds = nil); @entityID = id; @bounds = bounds; end
  def bounds; @bounds; end
  def visible?; !hidden; end
end

class FakeView
  attr_reader :camera, :cameras, :zoomed, :rendered_with
  def initialize(camera); @camera = camera; @cameras = []; @zoomed = []; end
  def camera=(c); @cameras << c; @camera = c; end
  def zoom(ents); @zoomed << ents; end
  def zoom_extents; @zoomed << :extents; end
  def write_image(path, *)
    @rendered_with = @camera
    File.write(path, "png")
    true
  end
end

class FakeSelection
  def initialize(items); @items = items; end
  def to_a; @items; end
end

class FakeModel
  attr_reader :materials, :active_view, :selection
  attr_accessor :parts
  attr_writer :bounds, :entities
  def initialize(materials: FakeMaterials.new, view: nil, selection: [], parts: {})
    @materials = materials
    @active_view = view
    @selection = FakeSelection.new(selection)
    @parts = parts
  end
  def find_entity_by_id(id); @parts[id]; end
  def bounds; @bounds || box([0, 0, 0], [100, 50, 20]); end
  def entities; @entities || [FakePart.new(1, bounds)]; end
end

$failures = 0
def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label} -- #{detail}")
  $failures += 1 unless ok
end

def raises(pattern)
  yield
  [false, "did not raise"]
rescue StandardError => e
  [e.message =~ pattern ? true : false, e.message]
end

server = SU_MCP::Server.new
# What set_material reports back is test_return_values.rb's concern.
server.define_singleton_method(:after_state) { |entity| { id: entity.entityID } }

puts "set_material"
part = FakePart.new(7)
model = FakeModel.new(parts: { 7 => part })
Sketchup.define_singleton_method(:active_model) { model }

ok, msg = raises(/No material named 'Walnut'/) { server.send(:set_material, "id" => 7, "material" => "Walnut") }
check("an unknown name with no colour is refused", ok, msg)
check("  and nothing was created", model.materials.added.empty?, model.materials.added.inspect)
check("  and nothing was applied", part.material.nil?, part.material.inspect)

server.send(:set_material, "id" => 7, "material" => "Walnut", "color" => [92, 64, 51])
check("an unknown name with a colour is created in it",
      part.material && part.material.name == "Walnut" && part.material.color.rgb == [92, 64, 51],
      part.material && part.material.color.inspect)

server.send(:set_material, "id" => 7, "material" => "Glass", "color" => "#a0c8f0", "alpha" => 0.3)
check("a hex colour and alpha are applied",
      part.material.color.rgb == [160, 200, 240] && part.material.alpha == 0.3,
      [part.material.color.rgb, part.material.alpha].inspect)

server.send(:set_material, "id" => 7, "material" => "red")
check("a colour name still works", part.material.color.rgb == [255, 0, 0], part.material.color.inspect)

server.send(:set_material, "id" => 7, "material" => "#00ff80")
check("a hex name still works", part.material.color.rgb == [0, 255, 128], part.material.color.inspect)

oak = FakeMaterial.new("Oak")
oak.color = Sketchup::Color.new(1, 2, 3)
model = FakeModel.new(materials: FakeMaterials.new("Oak" => oak), parts: { 7 => part })
server.send(:set_material, "id" => 7, "material" => "Oak")
check("an existing material is applied unchanged",
      part.material.equal?(oak) && oak.color.rgb == [1, 2, 3], oak.color.inspect)
server.send(:set_material, "id" => 7, "material" => "Oak", "alpha" => 0.5)
check("alpha alone changes only the alpha", oak.color.rgb == [1, 2, 3] && oak.alpha == 0.5,
      [oak.color.rgb, oak.alpha].inspect)

[[{ "color" => [300, 0, 0] }, /color must be/],
 [{ "color" => "red" }, /color must be/],
 [{ "alpha" => 1.5 }, /alpha must be/],
 [{ "colour" => [1, 2, 3] }, /unknown argument/]].each do |extra, pattern|
  ok, msg = raises(pattern) { server.send(:set_material, { "id" => 7, "material" => "X" }.merge(extra)) }
  check("refused: #{extra.inspect}", ok, msg)
end
ok, msg = raises(/Entity not found/) { server.send(:set_material, "id" => 99, "material" => "red") }
check("a missing entity is refused before any material is made", ok && model.materials.added.empty?, msg)

puts "\nsnapshot"
def fresh(selection: [], parts: {})
  user = Sketchup::Camera.new(Geom::Point3d.new(1, 2, 3), Geom::Point3d.new(0, 0, 0),
                              Geom::Vector3d.new(0, 0, 1), true, 35.0)
  model = FakeModel.new(view: FakeView.new(user), selection: selection, parts: parts)
  Sketchup.define_singleton_method(:active_model) { model }
  [model, user]
end

# How far across the frame the boxes reach: 1.0 touches the nearer edge, over
# 1.0 is cut off. Works the projection out from the camera alone, so it holds
# whatever way the code under test arrived at that camera.
def fill(cam, boxes, aspect = 1.6)
  sub = lambda { |a, b| (0..2).map { |i| a[i] - b[i] } }
  dot = lambda { |a, b| (0..2).inject(0.0) { |s, i| s + a[i] * b[i] } }
  cross = lambda { |a, b| [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]] }
  unit = lambda { |a| l = Math.sqrt(dot[a, a]); a.map { |v| v / l } }
  d = unit[sub[cam.eye.to_a, cam.target.to_a]]
  r = unit[cross[cam.up.to_a, d]]
  u = cross[d, r]
  boxes.flat_map { |b| (0..7).map { |i| b.corner(i).to_a } }.map do |p|
    if cam.perspective?
      rel = sub[p, cam.eye.to_a]
      depth = -dot[rel, d]
      t = Math.tan(cam.fov * Math::PI / 360)
      [dot[rel, r].abs / (depth * t * aspect), dot[rel, u].abs / (depth * t)].max
    else
      rel = sub[p, cam.target.to_a]
      [dot[rel, r].abs / (cam.height / 2 * aspect), dot[rel, u].abs / (cam.height / 2)].max
    end
  end.max
end

def snug?(f); f > 0.85 && f <= 1.0; end

# Where the boxes land in the image, as [[left, right], [bottom, top]] with
# the frame's edges at -1 and +1. fill only reports the side nearest an edge,
# so a subject pushed into one corner with a wide margin opposite passed it.
def spans(cam, boxes, aspect = 1.6)
  sub = lambda { |a, b| (0..2).map { |i| a[i] - b[i] } }
  dot = lambda { |a, b| (0..2).inject(0.0) { |s, i| s + a[i] * b[i] } }
  cross = lambda { |a, b| [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]] }
  unit = lambda { |a| l = Math.sqrt(dot[a, a]); a.map { |v| v / l } }
  d = unit[sub[cam.eye.to_a, cam.target.to_a]]
  r = unit[cross[cam.up.to_a, d]]
  u = cross[d, r]
  t = Math.tan(cam.fov * Math::PI / 360)
  pts = boxes.flat_map { |b| (0..7).map { |i| b.corner(i).to_a } }.map do |p|
    rel = sub[p, cam.eye.to_a]
    depth = -dot[rel, d]
    [dot[rel, r] / (depth * t * aspect), dot[rel, u] / (depth * t)]
  end
  [pts.map(&:first).minmax, pts.map(&:last).minmax]
end

# Centred on both axes, and reaching the 5% margin on the tighter one.
def framed?(s)
  centred = s.all? { |lo, hi| (lo + hi).abs < 0.01 }
  centred && s.map { |lo, hi| hi - lo }.max.between?(2 / 1.1 - 0.01, 2 / 1.1 + 1e-9)
end

model, user = fresh
server.send(:snapshot, "view" => "front")
view = model.active_view
shot = view.rendered_with
check("front: rendered looking along +Y",
      shot.eye.y < shot.target.y && (shot.eye.x - shot.target.x).abs < 1e-9 &&
        (shot.eye.z - shot.target.z).abs < 1e-9,
      [shot.eye.to_a, shot.target.to_a].inspect)
check("front: orthographic", !shot.perspective?)
f = fill(shot, [model.bounds])
check("front: the whole model fills the frame", snug?(f), f)
check("front: centred on the model",
      shot.target.to_a.zip([50, 25, 10]).all? { |a, b| (a - b).abs < 1e-9 }, shot.target.to_a.inspect)
check("front: the user's camera is put back",
      view.camera.eye.to_a == user.eye.to_a && view.camera.fov == 35.0 && view.camera.perspective?,
      view.camera.eye.to_a.inspect)

model, = fresh
server.send(:snapshot, "view" => "top")
shot = model.active_view.rendered_with
check("top: looking down with +Y up", shot.eye.z > shot.target.z && shot.up.to_a == [0, 1, 0],
      [shot.eye.to_a, shot.up.to_a].inspect)

model, = fresh
server.send(:snapshot, "view" => "ISO")
shot = model.active_view.rendered_with
check("iso: case-insensitive, from front-right above, in perspective",
      shot.perspective? && shot.eye.x > 50 && shot.eye.y < 25 && shot.eye.z > 10,
      shot.eye.to_a.inspect)

leg = FakePart.new(5, box([200, 200, 0], [210, 210, 70]))
model, = fresh(parts: { 5 => leg })
server.send(:snapshot, "view" => "iso", "zoom" => [5])
view = model.active_view
f = fill(view.rendered_with, [leg.bounds])
check("zoom ids: those entities fill the frame", snug?(f), f)
# Issue #127: perspective drew near corners bigger than far ones, so aiming
# at the middle of the box left the subject low and to one side.
s = spans(view.rendered_with, [leg.bounds])
check("zoom ids: centred in the image and filling it", framed?(s), s.inspect)

# Issue #70: five 10 cm parts in a row, and a lone flat box. View#zoom fitted
# a sphere round them, so the row took a quarter of the frame and the box 35%.
row = (0..4).map { |i| FakePart.new(10 + i, box([i * 20, 0, 0], [i * 20 + 10, 10, 10])) }
%w[front iso].each do |name|
  model, = fresh(parts: Hash[row.map { |p| [p.entityID, p] }])
  server.send(:snapshot, "view" => name, "zoom" => row.map(&:entityID))
  f = fill(model.active_view.rendered_with, row.map(&:bounds))
  check("#{name}: a row of parts fills the frame", snug?(f), f)
  next unless name == "iso"
  s = spans(model.active_view.rendered_with, row.map(&:bounds))
  check("iso: the row is centred and fills the frame", framed?(s), s.inspect)
end

model, = fresh
model.bounds = box([0, 0, 0], [30, 20, 10])
server.send(:snapshot, "view" => "iso", "zoom" => "extents")
f = fill(model.active_view.rendered_with, [model.bounds])
check("iso extents: a lone box fills the frame", snug?(f), f)
s = spans(model.active_view.rendered_with, [model.bounds])
check("iso extents: the box is centred and fills the frame", framed?(s), s.inspect)

# Issue #127: with the rest hidden, extents still framed the whole model.
shown = FakePart.new(1, box([0, 0, 0], [30, 20, 10]))
hidden = FakePart.new(2, box([500, 500, 0], [900, 900, 200]))
hidden.hidden = true
tagged_off = FakePart.new(3, box([-900, -900, 0], [-500, -500, 200]))
tagged_off.layer = FakeLayer.new(false)
model, = fresh
model.entities = [shown, hidden, tagged_off]
server.send(:snapshot, "view" => "iso", "zoom" => "extents")
s = spans(model.active_view.rendered_with, [shown.bounds])
check("iso extents: hidden parts and hidden layers are left out", framed?(s), s.inspect)

model, = fresh
model.bounds = box([0, 0, 0], [30, 20, 10])
server.send(:snapshot, "view" => "top", "width" => 600, "height" => 1200)
f = fill(model.active_view.rendered_with, [model.bounds], 0.5)
check("top: a tall image still fits the width", snug?(f), f)

model, user = fresh
server.send(:snapshot, "zoom" => "extents")
shot = model.active_view.rendered_with
heading = lambda do |cam|
  v = (0..2).map { |i| cam.eye.to_a[i] - cam.target.to_a[i] }
  l = Math.sqrt(v.inject(0.0) { |s, c| s + c * c })
  v.map { |c| c / l }
end
was, now = heading[user], heading[shot]
check("zoom alone: keeps the camera's direction",
      was.zip(now).all? { |a, b| (a - b).abs < 1e-9 }, [was, now].inspect)
f = fill(shot, [model.bounds])
check("zoom alone: the whole model fills the frame", snug?(f), f)
s = spans(shot, [model.bounds])
check("zoom alone: centred, from any orbit", framed?(s), s.inspect)

model, = fresh(selection: [leg])
server.send(:snapshot, "zoom" => "selection")
f = fill(model.active_view.rendered_with, [leg.bounds])
check("zoom selection: the selection fills the frame", snug?(f), f)
s = spans(model.active_view.rendered_with, [leg.bounds])
check("zoom selection: centred and filling it", framed?(s), s.inspect)

model, = fresh
server.send(:snapshot, {})
check("no view or zoom: the camera is not touched",
      model.active_view.cameras.empty? && model.active_view.zoomed.empty?)

[[{ "view" => "side" }, /view must be one of/],
 [{ "zoom" => "selection" }, /nothing is selected/],
 [{ "zoom" => [42] }, /#42 not found/],
 [{ "zoom" => "all" }, /zoom must be/],
 [{ "view" => "top", "camera" => {} }, /not both/]].each do |args, pattern|
  model, = fresh
  ok, msg = raises(pattern) { server.send(:snapshot, args) }
  check("refused: #{args.inspect}", ok, msg)
  check("  and the camera was not moved", model.active_view.cameras.empty?,
        model.active_view.cameras.length)
end

class FailingView < FakeView
  def write_image(*); raise "disk full"; end
end
model, user = fresh
model.instance_variable_set(:@active_view, FailingView.new(user))
raises(/disk full/) { server.send(:snapshot, "view" => "left") }
check("a failed render still puts the camera back",
      model.active_view.camera.eye.to_a == user.eye.to_a, model.active_view.camera.eye.to_a.inspect)

# write_image returns false, without raising, into a missing folder, and
# snapshot used to report success anyway.
class FalseView < FakeView
  def write_image(*); false; end
end
class SilentView < FakeView
  def write_image(*); true; end
end
Dir.mktmpdir do |dir|
  model, = fresh
  target = File.join(dir, "docs", "images", "x.png")
  result = server.send(:snapshot, "path" => target)
  check("a missing folder is created and the image written",
        File.file?(target) && result[:result][:path] == File.expand_path(target), result.inspect)

  [[FalseView, "write_image returning false is an error, not success"],
   [SilentView, "no file on disk is an error, even when write_image says true"]].each do |klass, label|
    model, user = fresh
    model.instance_variable_set(:@active_view, klass.new(user))
    ok, msg = raises(/could not write the image/) { server.send(:snapshot, "path" => File.join(dir, "#{klass}.png")) }
    check(label, ok, msg)
  end

  blocker = File.join(dir, "blocker")
  File.write(blocker, "")
  model, = fresh
  ok, msg = raises(/could not create the folder/) { server.send(:snapshot, "view" => "front", "path" => File.join(blocker, "x.png")) }
  check("a folder that cannot be created is refused", ok, msg)
  check("  before the camera moved", model.active_view.cameras.empty?, model.active_view.cameras.length)
end

puts "\narray_copy of a component instance"
class Sketchup::ComponentInstance
  attr_accessor :material, :layer
  attr_reader :definition, :parent, :transformation
  def initialize(definition, parent, transformation)
    @definition, @parent, @transformation = definition, parent, transformation
  end
end

class InstanceParent
  attr_reader :entities
  def initialize; @entities = self; @added = []; end
  def add_instance(definition, transformation)
    Sketchup::ComponentInstance.new(definition, self, transformation)
  end
end

source = Sketchup::ComponentInstance.new(:leg_definition, InstanceParent.new, :placed)
source.material = :oak
source.layer = :legs
copy = server.send(:repeat_instance, source)
check("the copy is an instance of the same definition",
      copy.is_a?(Sketchup::ComponentInstance) && copy.definition == :leg_definition)
check("  with the source's placement, material and layer",
      copy.transformation == :placed && copy.material == :oak && copy.layer == :legs)

puts "\nchamfer and fillet: which edges sweep together"
pt = lambda { |*c| Geom::Point3d.new(*c) }
label = lambda { |p| p.to_a }
# The four top edges of a 10 x 5 board, given in no particular order or direction.
top = [[pt[10, 0, 2], pt[10, 5, 2]], [pt[0, 0, 2], pt[10, 0, 2]],
       [pt[0, 5, 2], pt[0, 0, 2]], [pt[0, 5, 2], pt[10, 5, 2]]]
chains = server.send(:edge_chains, top, label)
loop_ok = chains.length == 1 && chains[0].length == 4 &&
          chains[0].each_cons(2).all? { |(_, b), (c, _)| b.to_a == c.to_a } &&
          chains[0].last[1].to_a == chains[0].first[0].to_a
check("a closed loop of edges is one path, end to end", loop_ok, chains.map { |c| c.map { |s| s.map(&:to_a) } }.inspect)

# Follow Me mitres the start of a loop cleanly only when the closing edge
# points into that corner, so a loop is restarted to close with its first edge.
ring = [pt[0, 0, 2], pt[10, 0, 2], pt[10, 5, 2], pt[0, 5, 2]]
square = (0..3).map { |i| [ring[i], ring[(i + 1) % 4]] }
fake_edge = lambda { |from, to| Struct.new(:start, :end).new(Struct.new(:position).new(from), Struct.new(:position).new(to)) }
[[ring[0], ring[1]], [ring[1], ring[0]]].each do |from, to|
  closed = server.send(:close_with_first, square, fake_edge[from, to])
  joined = closed.each_cons(2).all? { |(_, b), (c, _)| b.to_a == c.to_a } && closed.last[1].to_a == closed.first[0].to_a
  check("a loop whose first edge points #{from.to_a} -> #{to.to_a} closes with it, that way round",
        closed.length == 4 && joined && closed.last.map(&:to_a) == [from.to_a, to.to_a],
        closed.map { |s| s.map(&:to_a) }.inspect)
end

# Two edges meeting at a corner, plus one on its own.
open_run = [[pt[0, 0, 2], pt[10, 0, 2]], [pt[0, 5, 2], pt[0, 0, 2]], [pt[0, 0, 0], pt[10, 0, 0]]]
chains = server.send(:edge_chains, open_run, label)
run = chains.find { |c| c.length == 2 }
check("edges that meet are one path, those that don't are another",
      chains.length == 2 && run && chains.any? { |c| c.length == 1 }, chains.length)
check("  an open path starts at a free end and runs through the corner",
      run && [[0, 5, 2], [10, 0, 2]].include?(run.first[0].to_a) && run.first[1].to_a == [0, 0, 2] &&
      run.last[0].to_a == [0, 0, 2], run && run.map { |s| s.map(&:to_a) }.inspect)

star = [[pt[0, 0, 0], pt[1, 0, 0]], [pt[0, 0, 0], pt[0, 1, 0]], [pt[0, 0, 0], pt[0, 0, 1]]]
ok, msg = raises(/more than two of the edges meet at \[0.0, 0.0, 0.0\]/) { server.send(:edge_chains, star, label) }
check("three edges at one corner are refused", ok, msg)

[[{ "distance" => 0 }, /distance must be greater than 0/],
 [{ "distance" => 1, "radius" => 1 }, /unknown argument/]].each do |args, pattern|
  ok, msg = raises(pattern) { server.send(:chamfer_edges, { "id" => 1, "edges" => [] }.merge(args)) }
  check("chamfer_edges refused: #{args.inspect}", ok, msg)
end
[[{ "radius" => -1 }, /radius must be greater than 0/],
 [{ "radius" => 1, "segments" => 1 }, /segments must be/]].each do |args, pattern|
  ok, msg = raises(pattern) { server.send(:fillet_edges, { "id" => 1, "edges" => [] }.merge(args)) }
  check("fillet_edges refused: #{args.inspect}", ok, msg)
end

puts
if $failures.zero?
  puts "all checks passed"
else
  puts "#{$failures} FAILED"
  exit 1
end
