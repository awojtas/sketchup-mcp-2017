# Checks that exporting a .skp leaves the open model on its own file.
#
# export_scene used Model#save, which is Save As: the open model moved to the
# exported file in the temp folder, and the user's next save went there.
#
# Also that a never-saved model is refused with a way forward: SketchUp 2017's
# save_copy raises "Model must be saved before copying." for it. And that the
# default is a png, which works on any model.
#
# And that obj is refused without calling the exporter unless is_pro? is true:
# on Make 2017 model.export blocks forever for it and wedges the server.
#
# Runs outside SketchUp, against a stand-in model.

require 'tmpdir'
$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)

class FakeView
  attr_reader :options
  attr_accessor :writes
  def initialize; @writes = true; end
  def write_image(options); @options = options; File.write(options[:filename], "png") if @writes; @writes; end
end

class FakeModel
  attr_accessor :path, :copies, :exports
  attr_reader :active_view
  def initialize; @path = "C:/work/table.skp"; @copies = true; @active_view = FakeView.new; @exports = []; end
  def export(path, options); @exports << path; File.write(path, "obj"); true; end
  def save(path); File.write(path, "skp"); @path = path; true; end
  def save_copy(path)
    raise ArgumentError, "Model must be saved before copying." if @path.empty?
    File.write(path, "skp") if @copies
    @copies
  end
end

def error_of
  yield
  nil
rescue StandardError => e
  e.message
end

$failures = 0
def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label} -- #{detail}")
  $failures += 1 unless ok
end

server = SU_MCP::Server.new
model = FakeModel.new
Sketchup.define_singleton_method(:active_model) { model }

Dir.mktmpdir do |dir|
  ENV['TEMP'] = dir

  result = server.send(:export_scene, {})
  check("the default is a png", result[:format] == "png" && result[:path].end_with?(".png"), result.inspect)
  check("the default size is 1920x1080",
        model.active_view.options.values_at(:width, :height) == [1920, 1080], model.active_view.options.inspect)

  server.send(:export_scene, { "format" => "jpg", "width" => 800, "height" => 600 })
  check("width and height are honoured",
        model.active_view.options.values_at(:width, :height) == [800, 600], model.active_view.options.inspect)

  [{ "format" => "skp" }, { "format" => "SKP" }].each do |params|
    result = server.send(:export_scene, params)
    check("#{params}: the file is written", File.exist?(result[:path]), result.inspect)
    check("#{params}: the open model keeps its own file", model.path == "C:/work/table.skp", model.path)
    File.delete(result[:path])
  end

  model.copies = false
  error = error_of { server.send(:export_scene, { "format" => "skp" }) }
  check("a copy SketchUp couldn't write is an error", error.to_s.include?("could not save"), error.inspect)

  model.copies = true
  model.path = ""
  error = error_of { server.send(:export_scene, { "format" => "skp" }) }
  check("an untitled model's skp is refused with a way forward",
        error.to_s.include?("never been saved") && error.to_s.include?("png"), error.inspect)
  check("an untitled model still exports a png", File.exist?(server.send(:export_scene, {})[:path]))

  model.active_view.writes = false
  error = error_of { server.send(:export_scene, {}) }
  check("an image SketchUp couldn't write is an error", error.to_s.include?("could not write"), error.inspect)
  model.active_view.writes = true

  error = error_of { server.send(:export_scene, { "format" => "png", "colour" => "red" }) }
  check("an unknown argument is refused", error.to_s.include?("colour"), error.inspect)

  [false, nil].each do |pro|
    Sketchup.define_singleton_method(:is_pro?) { pro }
    error = error_of { server.send(:export_scene, { "format" => "obj" }) }
    check("is_pro? #{pro.inspect}: obj is refused, pointing to dae",
          error.to_s.include?("Pro") && error.to_s.include?("dae"), error.inspect)
    check("is_pro? #{pro.inspect}: the exporter is never called", model.exports.empty?, model.exports.inspect)
  end

  Sketchup.define_singleton_method(:is_pro?) { raise NoMethodError, "is_pro?" }
  error = error_of { server.send(:export_scene, { "format" => "obj" }) }
  check("is_pro? raising: obj is refused, not crashed", error.to_s.include?("dae"), error.inspect)

  Sketchup.define_singleton_method(:is_pro?) { true }
  result = server.send(:export_scene, { "format" => "obj" })
  check("with Pro, obj is exported", model.exports == [result[:path]] && File.exist?(result[:path]), result.inspect)
  Sketchup.define_singleton_method(:is_pro?) { false }

  [0, -5, "big", 1.5].each do |width|
    error = error_of { server.send(:export_scene, { "format" => "png", "width" => width }) }
    check("width #{width.inspect} is refused", error.to_s.include?("width"), error.inspect)
  end
end

puts "\n#{$failures.zero? ? 'ALL TESTS PASSED' : "#{$failures} FAILURE(S)"}"
exit($failures.zero? ? 0 : 1)
