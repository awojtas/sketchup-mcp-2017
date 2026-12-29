# Checks set_layer_visibility (#150): a layer is shown or hidden by name, or a
# view's reference photos by view, in one undo step that joins a batch.
# Layer0 and the current layer are refused, as SketchUp's Layers dialog
# refuses them, and an unknown name is refused rather than created.
#
# Runs outside SketchUp. A real run on SketchUp Make 2017 is listed in the
# pull request that added the tool.

$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)
require "fake_geometry"

$failures = 0
def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label} -- #{detail}")
  $failures += 1 unless ok
end

class FakeLayer
  attr_reader :name
  attr_writer :visible
  def initialize(name); @name = name; @visible = true; end
  def visible?; @visible; end
end

# Indexed by position or looked up by name, as Sketchup::Layers is.
class FakeLayers
  include Enumerable
  def initialize(names); @all = names.map { |n| FakeLayer.new(n) }; end
  def [](key); key.is_a?(Integer) ? @all[key] : @all.find { |l| l.name == key }; end
  def each(&block); @all.each(&block); end
end

class LayerModel < FakeModel
  attr_reader :layers
  attr_accessor :active_layer
  def initialize(names)
    super()
    @layers = FakeLayers.new(names)
    @active_layer = @layers[0]
  end
end

model = nil
fresh = lambda do
  model = LayerModel.new(["Layer0", "Reference images: front", "Reference images: back", "Dimensions"])
  Sketchup.define_singleton_method(:active_model) { model }
end

server = SU_MCP::Server.new
call = lambda do |args|
  begin
    server.send(:set_layer_visibility, args)[:result]
  rescue StandardError => e
    { error: e.message }
  end
end

puts "hiding and showing"
fresh.call
result = call.call("layer" => "Reference images: front", "visible" => false)
check("hides the named layer", model.layers["Reference images: front"].visible? == false, result.inspect)
check("  and only that one", model.layers.count { |l| !l.visible? } == 1)
check("  in one undo step",
      model.operations == [[:start, "MCP set_layer_visibility"], [:commit]], model.operations.inspect)
check("  reports the layer, its visibility and that it changed",
      result[:layer] == "Reference images: front" && result[:visible] == false && result[:changed] == true,
      result.inspect)
check("  and every layer's name and visibility",
      result[:layers] == [{ name: "Layer0", visible: true }, { name: "Reference images: front", visible: false },
                          { name: "Reference images: back", visible: true }, { name: "Dimensions", visible: true }],
      result[:layers].inspect)

result = call.call("layer" => "Reference images: front", "visible" => true)
check("shows it again", model.layers["Reference images: front"].visible? == true && result[:changed] == true,
      result.inspect)

fresh.call
result = call.call("layer" => "Dimensions", "visible" => true)
check("already as asked: reported unchanged, no empty undo step",
      result[:changed] == false && result[:visible] == true && model.operations.empty?,
      [result, model.operations].inspect)

fresh.call
result = call.call("view" => "BACK", "visible" => false)
check("view names that view's reference-photo layer",
      result[:layer] == "Reference images: back" && model.layers["Reference images: back"].visible? == false,
      result.inspect)

fresh.call
result = call.call("layer" => "Layer0", "visible" => true)
check("showing Layer0 is allowed", result[:visible] == true && result[:error].nil?, result.inspect)

puts "\nrefusals change nothing"
[[{ "layer" => "Reference images: left", "visible" => false },
  /No layer named "Reference images: left".*"Layer0", "Reference images: front", "Reference images: back", "Dimensions"/],
 [{ "view" => "left", "visible" => false }, /No layer named "Reference images: left".*add_reference_image/],
 [{ "layer" => "Layer0", "visible" => false }, /Layer0 is the default layer/],
 [{ "layer" => "Dimensions", "visible" => "false" }, /visible must be true or false, got "false"/],
 [{ "layer" => "Dimensions" }, /visible must be true or false, got nil/],
 [{ "visible" => false }, /Pass layer .* or view .*, not neither/],
 [{ "layer" => "Dimensions", "view" => "front", "visible" => false }, /not both/],
 [{ "layer" => 1, "visible" => false }, /layer must be a layer's name, got 1/],
 [{ "layer" => "", "visible" => false }, /layer must be a layer's name/],
 [{ "view" => "iso", "visible" => false }, /view must be one of front, back, left, right, top, bottom/],
 [{ "layer" => "Dimensions", "visible" => false, "hidden" => true }, /unknown argument\(s\): hidden/]].each do |args, pattern|
  fresh.call
  message = call.call(args)[:error].to_s
  check("refused: #{args.inspect}",
        message =~ pattern && model.layers.all?(&:visible?) && model.operations.empty?, message)
end

fresh.call
model.active_layer = model.layers["Dimensions"]
message = call.call("layer" => "Dimensions", "visible" => false)[:error].to_s
check("the current layer can't be hidden: new geometry would vanish as it was drawn",
      message =~ /Dimensions is the current layer/ && model.layers["Dimensions"].visible?, message)
result = call.call("layer" => "Reference images: front", "visible" => false)
check("  another layer still can", result[:visible] == false, result.inspect)

puts "\ninside a batch"
fresh.call
server.send(:batch, "calls" => [
  { "tool" => "set_layer_visibility", "args" => { "view" => "front", "visible" => false } },
  { "tool" => "set_layer_visibility", "args" => { "layer" => "Dimensions", "visible" => false } }
])
check("joins the batch's operation: one undo step for both",
      model.operations == [[:start, "MCP batch"], [:commit]] &&
        !model.layers["Reference images: front"].visible? && !model.layers["Dimensions"].visible?,
      model.operations.inspect)

if $failures.zero?
  puts "ALL TESTS PASSED"
else
  puts "#{$failures} FAILED"
  exit 1
end
