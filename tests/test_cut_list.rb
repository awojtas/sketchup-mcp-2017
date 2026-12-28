# Checks cut_list's rows and compare_skp's verdict, and that compare_skp
# leaves nothing of the loaded file behind but takes nothing else with it.
#
# Runs outside SketchUp, against stand-ins for the geometry. A real run on
# SketchUp Make 2017 is listed in the pull request that added these tools.

require "tmpdir"

$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)

module Geom
  class Point3d
    attr_reader :x, :y, :z
    def initialize(x, y, z); @x, @y, @z = x.to_f, y.to_f, z.to_f; end
    def to_a; [x, y, z]; end
    def transform(t); self.class.new(*t.apply(to_a, true)); end
  end

  class Vector3d < Point3d
    def transform(t); self.class.new(*t.apply(to_a, false)); end
    def length; Math.sqrt(x * x + y * y + z * z); end
  end

  # A 3x3 matrix and an offset; enough for rotation about Z and translation.
  class Transformation
    attr_reader :m, :o
    def initialize(m = [[1, 0, 0], [0, 1, 0], [0, 0, 1]], o = [0, 0, 0]); @m, @o = m, o; end

    def self.place(offset, degrees = 0)
      a = degrees * Math::PI / 180
      new([[Math.cos(a), -Math.sin(a), 0], [Math.sin(a), Math.cos(a), 0], [0, 0, 1]], offset)
    end

    def apply(v, translate)
      (0..2).map { |i| (0..2).inject(0.0) { |s, j| s + @m[i][j] * v[j] } + (translate ? @o[i] : 0) }
    end

    def *(other)
      m = (0..2).map { |i| (0..2).map { |j| (0..2).inject(0.0) { |s, k| s + @m[i][k] * other.m[k][j] } } }
      Transformation.new(m, apply(other.o, true))
    end
  end

  class BoundingBox
    def initialize; @lo = nil; @hi = nil; end
    def empty?; @lo.nil?; end
    def add(item)
      if item.is_a?(BoundingBox)
        return self if item.empty?
        add(item.min); add(item.max)
      else
        p = item.to_a
        @lo = @lo ? @lo.zip(p).map { |a, b| [a, b].min } : p
        @hi = @hi ? @hi.zip(p).map { |a, b| [a, b].max } : p
      end
      self
    end
    def min; Point3d.new(*@lo); end
    def max; Point3d.new(*@hi); end
    def width; @hi[0] - @lo[0]; end
    def height; @hi[1] - @lo[1]; end
    def depth; @hi[2] - @lo[2]; end
  end
end

X_AXIS = Geom::Vector3d.new(1, 0, 0)
Y_AXIS = Geom::Vector3d.new(0, 1, 0)
Z_AXIS = Geom::Vector3d.new(0, 0, 1)

$next_id = 100
def next_id; $next_id += 1; end

module Sketchup
  Vertex = Struct.new(:position)

  class Face
    attr_reader :material
    def initialize(points, material = nil); @points = points; @material = material; end
    def vertices; @points.map { |p| Vertex.new(Geom::Point3d.new(*p)) }; end
    def bounds; @points.inject(Geom::BoundingBox.new) { |bb, p| bb.add(Geom::Point3d.new(*p)) }; end
  end

  class Material
    attr_reader :name
    def initialize(name); @name = name; end
    def display_name; @name; end
  end

  class Group
    attr_accessor :name, :material, :transformation, :entities, :entityID
    def initialize(name, entities, transformation, material = nil)
      @name, @entities, @transformation, @material = name, entities, transformation, material
      @entityID = next_id
    end
  end

  class ComponentDefinition
    attr_accessor :name, :entities, :entityID, :uses
    def initialize(name, entities); @name, @entities, @uses = name, entities, 0; @entityID = next_id; @valid = true; end
    def count_instances; @uses; end
    def group?; false; end
    def image?; false; end
    def valid?; @valid; end
    def delete!; @valid = false; end
  end

  class ComponentInstance
    attr_accessor :name, :material, :transformation, :definition, :entityID
    def initialize(definition, transformation)
      @name, @definition, @transformation = "", definition, transformation
      definition.uses += 1
      @entityID = next_id
      @valid = true
    end
    def valid?; @valid; end
    def erase!; @definition.uses -= 1; @valid = false; $model.entities.delete(self); end
  end
end

class FakeEntities < Array
  def add_instance(definition, transformation)
    i = Sketchup::ComponentInstance.new(definition, transformation)
    push(i)
    i
  end
end

class FakeDefinitions < Array
  attr_accessor :file
  def load(_path); file.call; end
  # Like the real one, a single pass: what a removed definition used only
  # becomes unused, and is left for the next pass.
  def purge_unused
    gone = select { |d| d.uses == 0 }
    gone.each do |d|
      d.delete!
      delete(d)
      release = lambda do |entities|
        entities.each do |e|
          e.definition.uses -= 1 if e.is_a?(Sketchup::ComponentInstance)
          release.call(e.entities) if e.is_a?(Sketchup::Group)
        end
      end
      release.call(d.entities)
    end
  end
end

class FakeList < Array
  def remove(item); delete(item); end
end

class FakeModel
  attr_reader :entities, :definitions, :materials, :layers, :operations
  def initialize
    @entities = FakeEntities.new
    @definitions = FakeDefinitions.new
    @materials = FakeList.new
    @layers = FakeList.new([Sketchup::Material.new("Layer0")])
    @operations = []
  end
  def start_operation(*); @operations << :start; end
  def commit_operation; @operations << :commit; end
  def abort_operation; @operations << :abort; end
end

$failures = 0
def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label} -- #{detail}")
  $failures += 1 unless ok
end

# A board's faces, in inches, from a size in mm.
def board(size_mm)
  x, y, z = size_mm.map { |v| v / 25.4 }
  [Sketchup::Face.new([[0, 0, 0], [x, 0, 0], [x, y, 0], [0, y, 0]]),
   Sketchup::Face.new([[0, 0, z], [x, 0, z], [x, y, z], [0, y, z]])]
end

# A bench: 12 slats, one of them turned 30 degrees, and two legs as component
# instances of one definition, one of them turned too.
def bench(model, oak, slat_length: 758, leg_name: "Leg")
  slats = (0...12).map do |i|
    turn = i == 11 ? 30 : 0
    Sketchup::Group.new("Slat", board([slat_length, 90, 20]),
                        Geom::Transformation.place([0, i * 4.0, 18], turn), oak)
  end
  leg = Sketchup::ComponentDefinition.new(leg_name, board([60, 60, 450]))
  model.definitions << leg
  legs = [0, 30].map { |turn| Sketchup::ComponentInstance.new(leg, Geom::Transformation.place([turn, 0, 0], turn)) }
  Sketchup::Group.new("Bench", slats + legs, Geom::Transformation.place([10, 10, 0]))
end

def labels(result)
  result[:result][:rows].map { |r| r[:label] }
end

server = SU_MCP::Server.new
oak = Sketchup::Material.new("Oak")

puts "cut_list"
$model = FakeModel.new
$model.materials << oak
assembly = bench($model, oak)
$model.entities << assembly
$model.entities.concat(board([100, 100, 100]))
Sketchup.define_singleton_method(:active_model) { $model }

result = server.send(:cut_list, {})
check("one row per part size, largest dimension first",
      labels(result) == ["2 × Leg: 450 × 60 × 60 mm", "12 × Slat: 758 × 90 × 20 mm (Oak)"], labels(result).inspect)
check("a turned board keeps its own size", result[:result][:rows][1][:ids].length == 12)
check("loose faces at the top are counted, not listed", result[:result][:loose_faces] == 2, result[:result][:loose_faces])
check("the assembly itself is not a part", result[:result][:part_count] == 14, result[:result][:part_count])

world = server.send(:cut_list, "axes" => "world")
check("world axes measure a turned part as it sits",
      labels(world).any? { |l| l.start_with?("1 × Leg:") } && labels(world).include?("11 × Slat: 758 × 90 × 20 mm (Oak)"),
      labels(world).inspect)

inches = server.send(:cut_list, "container_id" => assembly.entityID, "units" => "in")
check("a container and other units", labels(inches).include?("12 × Slat: 29.843 × 3.543 × 0.787 in (Oak)"), labels(inches).inspect)

single = server.send(:cut_list, "container_id" => assembly.entities.first.entityID)
check("a container that is itself a part lists itself", labels(single) == ["1 × Slat: 758 × 90 × 20 mm (Oak)"], labels(single).inspect)

[[{ "units" => "furlong" }, "units must be"], [{ "axes" => "diagonal" }, "axes must be"],
 [{ "container_id" => 999_999 }, "No group or component"], [{ "unit" => "mm" }, "unknown argument"]].each do |args, message|
  begin
    server.send(:cut_list, args)
    check("refuses #{args.inspect}", false, "it ran")
  rescue RuntimeError => e
    check("refuses #{args.inspect}", e.message.include?(message), e.message)
  end
end

puts "compare_skp"
skp = File.join(Dir.tmpdir, "test_cut_list_bench.skp")
File.write(skp, "")

# A fresh model holding the bench, an unused definition the user keeps, and
# a file whose contents are built on demand, as definitions.load would.
def compare_fixture(oak, file_slat_length)
  $model = FakeModel.new
  $model.materials << oak
  $model.entities << bench($model, oak)
  spare = Sketchup::ComponentDefinition.new("Spare chair", [])
  $model.definitions << spare
  $model.definitions.file = lambda do
    walnut = Sketchup::Material.new("Walnut")
    $model.materials << walnut
    $model.layers << Sketchup::Material.new("Imported")
    top = bench($model, oak, slat_length: file_slat_length, leg_name: "Leg#1")
    loaded = Sketchup::ComponentDefinition.new("test_cut_list_bench", [top])
    $model.definitions << loaded
    loaded
  end
  spare
end

spare = compare_fixture(oak, 758)
same = server.send(:compare_skp, "path" => skp)[:result]
check("a build matches its own saved output", same[:match], same.inspect)
check("a definition renamed on load is compared under its own name", same[:parts][:only_in_file].empty?, same[:parts].inspect)
check("what was loaded is removed, nested definitions included",
      $model.definitions.map(&:name).sort == ["Leg", "Spare chair"], $model.definitions.map(&:name).inspect)
check("an unused definition of the user's survives the purge", spare.valid? && spare.uses == 0, spare.uses)
check("the temporary holder is gone", $model.entities.length == 1, $model.entities.length)
check("loaded materials and layers are removed",
      $model.materials.map(&:name) == ["Oak"] && $model.layers.map(&:name) == ["Layer0"],
      [$model.materials.map(&:name), $model.layers.map(&:name)].inspect)
check("cleanup says so", same[:cleanup][:definitions_removed] == 2 && same[:cleanup][:left_in_model].empty?, same[:cleanup].inspect)
check("one operation, committed", $model.operations == [:start, :commit], $model.operations.inspect)

compare_fixture(oak, 760)
changed = server.send(:compare_skp, "path" => skp)[:result]
check("a changed dimension is not a match", changed[:match] == false)
check("the model's slats are named, with their ids",
      changed[:parts][:only_in_model].map { |r| [r[:label], r[:ids].length] } == [["12 × Slat: 758 × 90 × 20 mm (Oak)", 12]],
      changed[:parts].inspect)
check("and the file's", changed[:parts][:only_in_file].map { |r| r[:label] } == ["12 × Slat: 760 × 90 × 20 mm (Oak)"],
      changed[:parts].inspect)
check("bounds differ too", changed[:bounds_mm][:same] == false)

compare_fixture(oak, 758)
already = $model.definitions.file.call
$model.definitions.file = lambda { already }
begin
  server.send(:compare_skp, "path" => skp)
  check("refuses a file already loaded as a definition", false, "it compared")
rescue RuntimeError => e
  check("refuses a file already loaded as a definition", e.message.include?("already in this model"), e.message)
  check("and leaves that definition alone", already.valid?)
end

[[{ "path" => File.join(Dir.tmpdir, "no_such_bench.skp") }, "no file at"], [{ "path" => __FILE__ }, "not a .skp"],
 [{}, "path is required"]].each do |args, message|
  begin
    server.send(:compare_skp, args)
    check("refuses #{args.inspect}", false, "it ran")
  rescue RuntimeError => e
    check("refuses #{args.inspect}", e.message.include?(message), e.message)
  end
end
File.delete(skp)

puts "\n#{$failures.zero? ? 'ALL TESTS PASSED' : "#{$failures} FAILURE(S)"}"
exit($failures.zero? ? 0 : 1)
