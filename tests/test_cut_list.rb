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

  class Edge
    attr_reader :faces
    def initialize; @faces = []; end
  end

  class Face
    attr_reader :material, :edges
    def initialize(points, material = nil, edges = nil)
      @points, @material = points, material
      @edges = edges || points.map { Edge.new }
      @edges.each { |e| e.faces << self }
    end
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
  attr_accessor :file, :loaded_from, :loaded_bytes
  # Like SketchUp, refuses a file carrying the open model's GUID, whatever
  # its path: a byte copy of the model's own file is refused too.
  def load(path)
    if !$model.path.empty? && skp_guid(path) == skp_guid($model.path)
      raise ArgumentError, "You cannot insert a component or model into itself."
    end
    @loaded_from = path
    raise "the copy is gone already" unless File.file?(path)
    @loaded_bytes = File.binread(path)
    file.call
  end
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

# The 16 bytes after the version string, as in a file SketchUp 2017 saved.
def skp_guid(path)
  File.binread(path, 16, SKP_HEADER.bytesize)
end

SKP_HEADER = ("\xFF\xFE\xFF\x0E".b + "SketchUp Model".encode("UTF-16LE").b +
              "\xFF\xFE\xFF\x0B".b + "{17.2.2555}".encode("UTF-16LE").b).freeze

class FakeList < Array
  def remove(item); delete(item); end
end

class FakeModel
  attr_reader :entities, :definitions, :materials, :layers, :operations
  attr_accessor :path
  def initialize
    @path = ""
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

# A board's six faces, in inches, from a size in mm, sharing their edges as
# a closed solid's do.
def board(size_mm)
  x, y, z = size_mm.map { |v| v / 25.4 }
  corners = [[0, 0, 0], [x, 0, 0], [x, y, 0], [0, y, 0], [0, 0, z], [x, 0, z], [x, y, z], [0, y, z]]
  edges = {}
  [[0, 1, 2, 3], [4, 5, 6, 7], [0, 1, 5, 4], [1, 2, 6, 5], [2, 3, 7, 6], [3, 0, 4, 7]].map do |q|
    shared = (0...4).map { |i| edges[[q[i], q[(i + 1) % 4]].sort] ||= Sketchup::Edge.new }
    Sketchup::Face.new(q.map { |i| corners[i] }, nil, shared)
  end
end

# One upright face, like the default template's scale figure.
def figure(width_mm, height_mm)
  x, z = width_mm / 25.4, height_mm / 25.4
  [Sketchup::Face.new([[0, 0, 0], [x, 0, 0], [x, 0, z], [0, 0, z]], Sketchup::Material.new("Skin"))]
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
check("loose faces at the top are counted, not listed", result[:result][:loose_faces] == 6, result[:result][:loose_faces])
check("the assembly itself is not a part", result[:result][:part_count] == 14, result[:result][:part_count])

world = server.send(:cut_list, "axes" => "world")
check("world axes measure a turned part as it sits",
      labels(world).any? { |l| l.start_with?("1 × Leg:") } && labels(world).include?("11 × Slat: 758 × 90 × 20 mm (Oak)"),
      labels(world).inspect)

inches = server.send(:cut_list, "container_id" => assembly.entityID, "units" => "in")
check("a container and other units", labels(inches).include?("12 × Slat: 29.843 × 3.543 × 0.787 in (Oak)"), labels(inches).inspect)

single = server.send(:cut_list, "container_id" => assembly.entities.first.entityID)
check("a container that is itself a part lists itself", labels(single) == ["1 × Slat: 758 × 90 × 20 mm (Oak)"], labels(single).inspect)

check("no stock plan unless stock lengths are given",
      result[:result][:stock].none? { |s| s.key?(:boards) } && !result[:result].key?(:kerf), result[:result][:stock].inspect)
stock = result[:result][:stock].map { |s| [s[:section], s[:material], s[:pieces], s[:total_length], s[:linear_m]] }
check("stock groups rows by section and material, thickest first",
      stock == [["60 × 60", nil, 2, 900, 0.9], ["90 × 20", "Oak", 12, 9096, 9.096]], stock.inspect)

chris = Sketchup::ComponentDefinition.new("Chris", figure(579.2, 1765.2))
$model.definitions << chris
person = $model.entities.add_instance(chris, Geom::Transformation.new)
with_figure = server.send(:cut_list, {})[:result]
check("a flat figure is not a part", labels(:result => with_figure) == labels(result), labels(:result => with_figure).inspect)
check("it is listed under not_solid instead",
      with_figure[:not_solid].map { |r| [r[:label], r[:ids]] } == [["1 × Chris: 1765.2 × 579.2 × 0 mm (Skin)", [person.entityID]]],
      with_figure[:not_solid].inspect)
check("and left out of part_count and the stock",
      with_figure[:part_count] == 14 && with_figure[:stock] == result[:result][:stock], with_figure[:part_count])
shell = board([300, 200, 50])
lid = shell.pop
lid.edges.each { |e| e.faces.delete(lid) }
tray = Sketchup::Group.new("Tray", shell, Geom::Transformation.new)
$model.entities << tray
check("an open shell is not solid either",
      server.send(:cut_list, {})[:result][:not_solid].map { |r| r[:name] } == ["Chris", "Tray"])
$model.entities.delete(tray)

planned = server.send(:cut_list, "stock_lengths" => [3600, 2400, 3000], "kerf" => 3)[:result]
slats = planned[:stock].find { |s| s[:material] == "Oak" }
check("the plan buys the least length over the stock lengths",
      slats[:buy] == [{ :length => 2400.0, :count => 4 }], slats[:buy].inspect)
check("each board lists its cuts and offcut, kerf between pieces",
      slats[:boards] == [{ :length => 2400.0, :count => 4, :cuts => [758, 758, 758], :offcut => 120.0 }], slats[:boards].inspect)
check("waste is kerf and offcuts against what is bought",
      slats[:bought_length] == 9600 && slats[:waste] == 504 && slats[:waste_percent] == 5.3, slats.inspect)
check("stock lengths and kerf are echoed", planned[:stock_lengths] == [2400.0, 3000.0, 3600.0] && planned[:kerf] == 3.0)

short = server.send(:cut_list, "stock_lengths" => [600, 700])[:result]
slats = short[:stock].find { |s| s[:material] == "Oak" }
legs = short[:stock].find { |s| s[:material].nil? }
check("a piece longer than any stock length is reported, not planned",
      slats[:too_long].map { |t| [t[:length], t[:ids].sort] } == [[758, result[:result][:rows][1][:ids].sort]],
      slats[:too_long].inspect)
check("and nothing is bought for it", slats[:buy].empty? && slats[:waste] == 0, slats.inspect)
check("the rest of the model is still planned", legs[:buy] == [{ :length => 600.0, :count => 2 }], legs.inspect)
exact = server.send(:cut_list, "stock_lengths" => [900])[:result][:stock].find { |s| s[:material].nil? }
check("kerf defaults to 0", exact[:boards] == [{ :length => 900.0, :count => 1, :cuts => [450, 450], :offcut => 0.0 }], exact[:boards].inspect)

md = server.send(:cut_list, "format" => "markdown", "stock_lengths" => [2400, 3000, 3600], "kerf" => 3)[:result]
check("markdown comes back as text alone", md.keys.sort == [:axes, :format, :part_count, :text, :units], md.keys.inspect)
text = md[:text]
check("markdown has the parts table", text.include?("| 12 | Slat | 758 | 90 | 20 | Oak |"), text)
check("markdown lists the figure apart", text.include?("## Not solid") && text.include?("| 1 | Chris | 1765.2 | 579.2 | 0 | Skin |"), text)
check("markdown has the stock summary", text.include?("| 90 × 20 | Oak | 12 | 9096 | 9.096 | 4 × 2400 | 504 | 5.3 |"), text)
check("markdown has the cutting plan", text.include?("- 90 × 20 Oak: 4 × 2400: 758, 758, 758 (offcut 120)"), text)

person.name = '=HYPERLINK("x")'
csv = server.send(:cut_list, "format" => "csv")[:result][:text]
check("csv has a parts block and a stock block", csv.split("\n\n").length == 2, csv)
check("csv rows", csv.include?(%q{12,"Slat",758,90,20,"Oak","yes"}) && csv.include?(%q{"90 × 20","Oak",12,9096,9.096}), csv)
check("csv quotes and defuses a formula-like name", csv.include?(%q{1,"'=HYPERLINK(""x"")",1765.2,579.2,0,"Skin","no"}), csv)
person.name = " \t=1+1;\r\n=2"
csv = server.send(:cut_list, "format" => "csv")[:result][:text]
check("csv flattens control characters and defuses a formula after spaces", csv.include?(%q{1,"'  =1+1; =2",}), csv)
person.name = 'a\|<img src=x>`[x](y)' + "\n#"
text = server.send(:cut_list, "format" => "markdown")[:result][:text]
check("markdown escapes what would break the table or carry markup",
      text.include?('| 1 | a\\\\\|\<img src=x\>\`\[x\](y) # |'), text)
person.erase!
$model.definitions.delete(chris)

[[{ "units" => "furlong" }, "units must be"], [{ "axes" => "diagonal" }, "axes must be"],
 [{ "container_id" => 999_999 }, "No group or component"], [{ "unit" => "mm" }, "unknown argument"],
 [{ "format" => "xlsx" }, "format must be"], [{ "kerf" => 3 }, "kerf needs stock_lengths"],
 [{ "stock_lengths" => [] }, "stock_lengths must be"], [{ "stock_lengths" => [2400, "3000"] }, "stock_lengths must be"],
 [{ "stock_lengths" => [2400, 0] }, "stock_lengths must be"], [{ "stock_lengths" => 2400 }, "stock_lengths must be"],
 [{ "stock_lengths" => (1..21).map { |i| i * 100 } }, "stock_lengths must be"],
 [{ "stock_lengths" => [2400], "kerf" => -1 }, "kerf must be"]].each do |args, message|
  begin
    server.send(:cut_list, args)
    check("refuses #{args.inspect}", false, "it ran")
  rescue RuntimeError => e
    check("refuses #{args.inspect}", e.message.include?(message), e.message)
  end
end

puts "compare_skp"
skp = File.join(Dir.tmpdir, "test_cut_list_bench.skp")
file_guid = "\xDD\xC2\xDF\x48\x24\x02\x3B\x4E\x87\x1A\xD0\x31\x8D\x98\xBC\x10".b
File.binwrite(skp, SKP_HEADER + file_guid + "\xFF\xFE\xFF\x00rest of the model".b)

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

# Straight after model.save, the path is the open model's own file.
compare_fixture(oak, 758)
$model.path = File.join(File.dirname(skp), ".", File.basename(skp))
own = server.send(:compare_skp, "path" => skp)[:result]
copy = $model.definitions.loaded_from
check("the open model's own file is compared, from a copy", own[:match] && copy != skp, [copy, own].inspect)
check("the copy keeps the file's name", File.basename(copy) == File.basename(skp), copy)
check("the file itself keeps its GUID", skp_guid(skp) == file_guid, skp_guid(skp).unpack("H*"))
bytes = File.binread(skp)
at = SKP_HEADER.bytesize
loaded = $model.definitions.loaded_bytes
check("the copy differs from the file in its GUID alone",
      loaded.bytesize == bytes.bytesize && loaded.byteslice(at, 16) != file_guid &&
      loaded.byteslice(0, at) == bytes.byteslice(0, at) && loaded.byteslice(at + 16..-1) == bytes.byteslice(at + 16..-1),
      loaded.unpack("H*"))
check("a version 4 GUID", loaded.getbyte(at + 7) >> 4 == 4 && loaded.getbyte(at + 8) >> 6 == 2, loaded.byteslice(at, 16).unpack("H*"))
check("and is deleted afterwards", !File.exist?(copy) && !File.exist?(File.dirname(copy)), copy)
check("the file itself is untouched", File.file?(skp))

not_skp = File.join(Dir.tmpdir, "test_cut_list_not_a_model.skp")
File.binwrite(not_skp, "PK\x03\x04 not a SketchUp file".b)
compare_fixture(oak, 758)
$model.path = not_skp
$model.definitions.loaded_from = nil
copies = Dir.glob(File.join(Dir.tmpdir, "sketchup_mcp_compare*"))
begin
  server.send(:compare_skp, "path" => not_skp)
  check("a file with no SketchUp header is refused", false, "it compared")
rescue RuntimeError => e
  check("a file with no SketchUp header is refused", e.message.include?("doesn't start like a SketchUp file"), e.message)
  check("before anything is loaded", $model.definitions.loaded_from.nil?, $model.definitions.loaded_from)
  check("and its copy is deleted", Dir.glob(File.join(Dir.tmpdir, "sketchup_mcp_compare*")) == copies)
end
File.delete(not_skp)

compare_fixture(oak, 758)
$model.path = skp
$model.definitions.file = lambda { raise "unreadable" }
begin
  server.send(:compare_skp, "path" => skp)
  check("a failed load of the copy raises", false, "it compared")
rescue RuntimeError
  copy = $model.definitions.loaded_from
  check("and still deletes the copy", !File.exist?(File.dirname(copy)), copy)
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
