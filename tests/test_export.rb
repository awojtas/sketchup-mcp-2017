# Checks that exporting a .skp leaves the open model on its own file.
#
# export_scene used Model#save, which is Save As: the open model moved to the
# exported file in the temp folder, and the user's next save went there.
#
# Runs outside SketchUp, against a stand-in model.

require 'tmpdir'
$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)

class FakeModel
  attr_reader :path
  attr_accessor :copies
  def initialize; @path = "C:/work/table.skp"; @copies = true; end
  def save(path); File.write(path, "skp"); @path = path; true; end
  def save_copy(path); File.write(path, "skp") if @copies; @copies; end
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

  [{}, { "format" => "skp" }].each do |params|
    result = server.send(:export_scene, params)
    check("#{params}: the file is written", File.exist?(result[:path]), result.inspect)
    check("#{params}: the open model keeps its own file", model.path == "C:/work/table.skp", model.path)
    File.delete(result[:path])
  end

  model.copies = false
  error = begin
    server.send(:export_scene, {})
    nil
  rescue StandardError => e
    e.message
  end
  check("a copy SketchUp couldn't write is an error", error.to_s.include?("could not save"), error.inspect)
end

puts "\n#{$failures.zero? ? 'ALL TESTS PASSED' : "#{$failures} FAILURE(S)"}"
exit($failures.zero? ? 0 : 1)
