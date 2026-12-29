# Checks that a tool call is refused when another model is active than the
# one the caller expects (#147). On Windows the active model follows whichever
# window has focus, so without this a call meant for one model edits another.
#
# Runs outside SketchUp. A real run on SketchUp Make 2017 is listed in the
# pull request that added the check.

$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)
require "fake_geometry"

$failures = 0
def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label} -- #{detail}")
  $failures += 1 unless ok
end

class DocModel < FakeModel
  attr_accessor :title, :path
  def initialize(title, path)
    super()
    @title, @path = title, path
  end
  def guid; "guid-#{@title}"; end
end

def activate(model)
  Sketchup.define_singleton_method(:active_model) { model }
end

server = SU_MCP::Server.new
$ran = []
server.define_singleton_method(:units_info) do |params|
  reject_unknown_params!(params || {}, [], "units_info")
  $ran << params
  { success: true, result: { ok: true } }
end

def call(server, tool, args)
  server.send(:handle_tool_call, "params" => { "name" => tool, "arguments" => args }, "id" => 1)
end

work = DocModel.new("bench", "C:/m/bench.skp")
other = DocModel.new("teak-sofa", "C:/m/teak-sofa.skp")
activate(work)

puts "ping and every result name the active model"
pinged = call(server, "ping", {})[:result][:structured][:model]
check("ping reports key, guid, title and path",
      pinged[:key].is_a?(String) && pinged[:guid] == "guid-bench" && pinged[:title] == "bench" &&
        pinged[:path] == "C:/m/bench.skp", pinged.inspect)
key = pinged[:key]
result = call(server, "units_info", {})[:result]
check("a tool's result carries it", result[:model] == pinged, result.inspect)
check("the key is the same on every call", call(server, "ping", {})[:result][:model][:key] == key)

puts "\nthe expected model runs"
$ran.clear
response = call(server, "units_info", "expect_model" => key)
check("runs", response[:result] && $ran.length == 1, response.inspect)
check("the tool never sees expect_model", $ran == [{}], $ran.inspect)

puts "\nanother model's window has focus"
$ran.clear
activate(other)
response = call(server, "units_info", "expect_model" => key)
error = response[:error] || {}
check("refused with its own code", error[:code] == SU_MCP::ERR_MODEL_CHANGED, response.inspect)
check("nothing ran", $ran.empty?, $ran.inspect)
check("names both models",
      error[:message].to_s.include?('"teak-sofa" (C:/m/teak-sofa.skp)') &&
        error[:message].to_s.include?('"bench" (C:/m/bench.skp)'), error[:message])
check("says nothing changed and how to re-pin",
      error[:message].to_s.include?("nothing was run or changed") &&
        error[:message].to_s.include?("use_active_model"), error[:message])
check("reports the model now active", error[:data][:model][:title] == "teak-sofa", error.inspect)
check("the other model has its own key", call(server, "ping", {})[:result][:model][:key] != key)

puts "\nthe same model, edited and saved under another name"
activate(work)
work.title, work.path = "bench-v2", "C:/m/bench-v2.skp"
check("still runs", call(server, "units_info", "expect_model" => key)[:result])

puts "\nno model open"
activate(nil)
response = call(server, "units_info", "expect_model" => key)
check("refused", response[:error] && response[:error][:message].to_s.include?("now no model"), response.inspect)

puts "\na key from before SketchUp restarted"
activate(work)
stale = "1.2-#{work.object_id}"
response = call(server, "units_info", "expect_model" => stale)
check("refused, even with the same object id",
      response[:error] && response[:error][:message].to_s.include?("the model this session was working on"),
      response.inspect)

puts "\nan untitled model"
untitled = DocModel.new("", "")
activate(untitled)
model = call(server, "ping", {})[:result][:model]
check("reported without a path", model[:path].nil? && model[:title] == "", model.inspect)
response = call(server, "units_info", "expect_model" => key)
check("named as untitled", response[:error][:message].to_s.include?("now an untitled model"), response.inspect)

puts "\nwithout expect_model, as before"
check("runs", call(server, "units_info", {})[:result])

puts
if $failures.zero?
  puts "ALL TESTS PASSED"
else
  puts "#{$failures} FAILED"
  exit 1
end
