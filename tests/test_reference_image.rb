# Checks add_reference_image: that a photo lands square-on to the view it is
# named for, the right way round, at the size and corner asked, in a locked
# group on its own layer -- and that a refusal leaves nothing behind.
#
# Recreating a piece from photos meant flipping between a render and a photo
# with no way to put the photo in the model to trace over.
#
# Runs outside SketchUp, against axes that really compose.

require "tmpdir"
$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)

module Geom
  class Point3d
    attr_reader :x, :y, :z
    def initialize(x, y, z); @x, @y, @z = x.to_f, y.to_f, z.to_f; end
    def to_a; [x, y, z]; end
  end

  class Vector3d < Point3d
    def cross(o); Vector3d.new(y * o.z - z * o.y, z * o.x - x * o.z, x * o.y - y * o.x); end
  end

  # Columns are the group's axes, so a local point maps as SketchUp maps it.
  class Transformation
    attr_reader :origin, :axes
    def initialize(origin, axes); @origin, @axes = origin, axes; end
    def self.axes(origin, x, y, z); new(origin.to_a, [x.to_a, y.to_a, z.to_a]); end
    def apply(p); (0..2).map { |i| origin[i] + (0..2).inject(0) { |s, k| s + axes[k][i] * p[k] } }; end
  end
end

class FakeImage
  attr_reader :width, :height
  def initialize(width); @width = width; @height = width * 0.75; end
  def entityID; 2; end
  def valid?; true; end
  def pixelwidth; 1600; end
  def pixelheight; 1200; end
end

class FakeGroupEntities
  attr_reader :image
  def initialize(model); @model = model; end
  def add_image(path, point, width)
    @model.loaded << [path, point.to_a, width]
    @image = @model.unreadable ? nil : FakeImage.new(width)
  end
end

class FakeGroup
  attr_reader :entities
  attr_accessor :transformation, :name, :layer, :locked
  def initialize(model); @model = model; @entities = FakeGroupEntities.new(model); end
  def entityID; 1; end
  def valid?; @model.groups.include?(self); end
  def erase!; @model.groups.delete(self); end
  # World position in cm of a point given in the image's own cm.
  def world(local); transformation.apply(local.map { |v| v / 2.54 }).map { |v| (v * 2.54).round(6) }; end
end

class FakeEntities
  def initialize(model); @model = model; end
  def add_group; @model.groups << FakeGroup.new(@model); @model.groups.last; end
end

class FakeLayer
  attr_reader :name
  attr_accessor :visible
  def initialize(name); @name = name; @visible = true; end
  def visible?; @visible; end
end

class FakeLayers
  attr_reader :all
  def initialize; @all = []; end
  def add(name); @all.find { |l| l.name == name } || (@all << FakeLayer.new(name)).last; end
end

class FakeModel
  attr_reader :entities, :operations, :groups, :layers, :loaded
  attr_accessor :unreadable
  def initialize
    @entities = FakeEntities.new(self)
    @operations = []
    @groups = []
    @layers = FakeLayers.new
    @loaded = []
  end
  def start_operation(name, *); @operations << [:start, name]; end
  def commit_operation; @operations << [:commit]; end
  def abort_operation; @operations << [:abort]; end
end

$failures = 0
def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label} -- #{detail}")
  $failures += 1 unless ok
end

def near?(a, b); a.zip(b).all? { |x, y| (x - y).abs < 1e-6 }; end

server = SU_MCP::Server.new
server.define_singleton_method(:measure_data) { |entity| { id: entity.entityID } }

photo = File.join(Dir.mktmpdir, "daybed front.jpg")
File.write(photo, "not really a jpeg; the fake never reads it")

model = nil
fresh = lambda do
  model = FakeModel.new
  Sketchup.define_singleton_method(:active_model) { model }
end

add = lambda do |args|
  fresh.call
  result = server.send(:add_reference_image, { "path" => photo, "width" => 200 }.merge(args))
  [result, model.groups.last]
end

puts "placement"
result, group = add.call("position" => [10, 50, 0])
check("the photo is loaded at its width in inches, at the group's origin",
      model.loaded == [[File.expand_path(photo), [0, 0, 0], 200 / 2.54]], model.loaded.inspect)
check("  front by default: its right edge runs along +X",
      near?(group.world([200, 0, 0]), [210, 50, 0]), group.world([200, 0, 0]).inspect)
check("  and its top along +Z, from the bottom-left corner at position",
      near?(group.world([0, 150, 0]), [10, 50, 150]) && near?(group.world([0, 0, 0]), [10, 50, 0]),
      group.world([0, 150, 0]).inspect)
check("  facing the front camera, along -Y", near?(group.world([0, 0, 1]), [10, 49, 0]), group.world([0, 0, 1]).inspect)
check("  locked, on the reference layer, named for the file",
      group.locked == true && group.layer.name == "Reference images: front" && group.name == "Reference: daybed front.jpg",
      [group.locked, group.layer && group.layer.name, group.name].inspect)
check("  in one undo step", model.operations == [[:start, "MCP add_reference_image"], [:commit]], model.operations.inspect)
r = result[:result]
check("  reports its size in cm and pixels, and the layer",
      result[:success] && result[:id] == 1 && r[:image_id] == 2 && r[:view] == "front" &&
        near?([r[:width_cm], r[:height_cm]], [200, 150]) && r[:pixels] == [1600, 1200] &&
        r[:layer] == "Reference images: front" && r[:layer_visible] == true && r[:path] == File.expand_path(photo),
      result.inspect)

# For each view: where the image's right edge, top edge and face normal point.
{ "front"  => [[1, 0, 0],  [0, 0, 1],  [0, -1, 0]],
  "back"   => [[-1, 0, 0], [0, 0, 1],  [0, 1, 0]],
  "left"   => [[0, -1, 0], [0, 0, 1],  [-1, 0, 0]],
  "right"  => [[0, 1, 0],  [0, 0, 1],  [1, 0, 0]],
  "top"    => [[1, 0, 0],  [0, 1, 0],  [0, 0, 1]],
  "bottom" => [[-1, 0, 0], [0, 1, 0],  [0, 0, -1]] }.each do |view, (right, up, normal)|
  result, group = add.call("view" => view.upcase)
  check("#{view}: on its own view's layer, so hiding one view's photos leaves the rest",
        group.layer.name == "Reference images: #{view}" && result[:result][:layer] == group.layer.name,
        [group.layer && group.layer.name, result[:result][:layer]].inspect)
  got = [group.world([1, 0, 0]), group.world([0, 1, 0]), group.world([0, 0, 1])]
  check("#{view}: right, up and facing as the #{view} snapshot shows them", near?(got.flatten, [right, up, normal].flatten),
        got.inspect)
end
check("no view mirrors the image: right x up is the facing, every time",
      server.class::STANDARD_VIEWS.reject { |k, _| k == "iso" }.all? do |_, (d, u)|
        Geom::Vector3d.new(*u).cross(Geom::Vector3d.new(*d)).cross(Geom::Vector3d.new(*u)).to_a == d.map(&:to_f)
      end)

_, group = add.call("name" => "front elevation")
check("name names the group", group.name == "front elevation", group.name.inspect)

fresh.call
model.layers.add("Reference images: back").visible = false
result = server.send(:add_reference_image, "path" => photo, "width" => 200, "view" => "back")
check("a second photo for a view joins that view's layer, and a hidden one is reported",
      model.layers.all.length == 1 && result[:result][:layer_visible] == false, result.inspect)
result = server.send(:add_reference_image, "path" => photo, "width" => 200, "view" => "front")
check("  a photo for the opposite view goes on its own layer, visible",
      model.layers.all.length == 2 && result[:result][:layer] == "Reference images: front" &&
        result[:result][:layer_visible] == true, result.inspect)

puts "\nrefusals leave nothing behind"
[[{ "path" => File.join(Dir.tmpdir, "no-such-photo.jpg") }, /No image file at/],
 [{ "path" => __FILE__ }, /path must be a \.png, .*image, got test_reference_image\.rb/],
 [{ "path" => "" }, /path must be the image file/],
 [{ "view" => "iso" }, /view must be one of front, back, left, right, top, bottom/],
 [{ "view" => "side" }, /view must be one of/],
 [{ "width" => 0 }, /width must be the image's width in cm, greater than 0/],
 [{ "width" => "200" }, /width must be/],
 [{ "width" => nil }, /width must be/],
 [{ "position" => [1, 2] }, /position must be \[x, y, z\] in cm/],
 [{ "name" => 7 }, /name must be a string/],
 [{ "opacity" => 0.5 }, /unknown argument\(s\): opacity/]].each do |args, pattern|
  message = begin
    add.call(args)
    "did not raise"
  rescue StandardError => e
    e.message
  end
  check("refused: #{args.inspect}", message =~ pattern && model.groups.empty? && model.operations.empty?, message)
end

puts "\nan image SketchUp can't read"
fresh.call
model.unreadable = true
message = begin
  server.send(:add_reference_image, "path" => photo, "width" => 200)
  "did not raise"
rescue StandardError => e
  e.message
end
check("on its own, it is refused and the operation aborted",
      message =~ /could not load .* as an image/ && model.operations.last == [:abort], message)

fresh.call
model.unreadable = true
server.instance_variable_set(:@outer_operation, :batch)
begin
  server.send(:add_reference_image, "path" => photo, "width" => 200)
rescue StandardError
end
server.instance_variable_set(:@outer_operation, nil)
check("inside a batch, the group is erased and the batch left open",
      model.groups.empty? && model.operations.empty? && !server.instance_variable_get(:@outer_aborted),
      model.operations.inspect)

puts
if $failures.zero?
  puts "all checks passed"
else
  puts "#{$failures} FAILED"
  exit 1
end
