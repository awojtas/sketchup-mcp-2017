# Checks new_model and stop_timers (#141). new_model replaces the model
# without ever prompting: it closes with ignore_changes, after saving or
# discarding as asked, and refuses a modified model when not told which.
# Timers that eval_ruby code starts are tracked: a one-shot one stops itself
# as it fires, and stop_timers stops those still running and nobody else's.
#
# Runs outside SketchUp. A real run on SketchUp Make 2017 is listed in the
# pull request that added the tools.

$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)
require "fake_geometry"

$failures = 0
def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label} -- #{detail}")
  $failures += 1 unless ok
end

# A scheduler that fires on demand. SketchUp fires a one-shot timer again
# while its block is still running under a modal dialog; fire, called from
# inside a block, does the same.
module UI
  @timers = {}
  @next_id = 100
  class << self
    attr_reader :timers
    def start_timer(_interval, repeat = false, &block)
      id = (@next_id += 1)
      @timers[id] = [repeat, block]
      id
    end

    def stop_timer(id)
      @timers.delete(id)
      true
    end
  end
end

def fire(id)
  timer = UI.timers[id]
  timer[1].call if timer
end

module Sketchup
  def self.file_new; raise "file_new was called"; end
  def self.platform; $platform; end
  def self.template; "Temp02d - Arch.skp"; end
end

class DocModel < FakeModel
  attr_accessor :path, :save_ok
  attr_reader :saves, :closes
  def initialize(path, modified)
    super()
    @path, @modified, @save_ok, @saves, @closes = path, modified, true, 0, []
  end
  def modified?; @modified; end
  def save; @saves += 1; @modified = false if @save_ok; @save_ok; end
  def close(ignore_changes); @closes << ignore_changes; @path = ""; @modified = false; end
  def entities; [:person]; end
end

def doc(path, modified)
  model = DocModel.new(path, modified)
  Sketchup.define_singleton_method(:active_model) { model }
  model
end

server = SU_MCP::Server.new
call = lambda do |tool, args|
  begin
    server.send(tool, args)[:result]
  rescue StandardError => e
    { error: e.message }
  end
end
$platform = :platform_win

# new_model ---------------------------------------------------------------

model = doc("C:/m/bench.skp", false)
result = call.call(:new_model, {})
check("clean model: closed without asking, nothing saved",
      model.closes == [true] && model.saves == 0 && result[:saved] == false &&
        result[:discarded] == false && result[:previous_path] == "C:/m/bench.skp",
      [model.closes, model.saves, result].inspect)
check("clean model: reports the template and the new model",
      result[:template] == "Temp02d - Arch.skp" && result[:entities] == 1, result.inspect)

model = doc("C:/m/bench.skp", true)
result = call.call(:new_model, {})
check("modified, not told: refused, nothing done",
      result.to_s.include?("unsaved changes") && result.to_s.include?("Nothing was done") &&
        model.closes.empty? && model.saves == 0, [result, model.closes, model.saves].inspect)

model = doc("C:/m/bench.skp", true)
result = call.call(:new_model, "unsaved" => "save")
check("modified, save: saved to its own file, then closed",
      model.saves == 1 && model.closes == [true] && result[:saved] == true && result[:discarded] == false,
      [model.saves, model.closes, result].inspect)

model = doc("C:/m/bench.skp", true)
model.save_ok = false
result = call.call(:new_model, "unsaved" => "save")
check("modified, save fails: refused, not closed",
      result.to_s.include?("saving C:/m/bench.skp failed") && model.closes.empty?,
      [result, model.closes].inspect)

model = doc("", true)
result = call.call(:new_model, "unsaved" => "save")
check("never saved, save: refused, nothing done",
      result.to_s.include?("never been saved") && model.closes.empty? && model.saves == 0,
      [result, model.closes].inspect)

model = doc("", true)
result = call.call(:new_model, "unsaved" => "discard")
check("modified, discard: closed without saving",
      model.closes == [true] && model.saves == 0 && result[:discarded] == true && result[:previous_path].nil?,
      [model.closes, result].inspect)

model = doc("", false)
check("a bad unsaved value is refused",
      call.call(:new_model, "unsaved" => "yes")[:error].to_s.include?('must be "save" or "discard"') && model.closes.empty?)
check("an unknown argument is refused",
      call.call(:new_model, "path" => "x.skp").to_s.include?("unknown argument") && model.closes.empty?)

$platform = :platform_osx
model = doc("", false)
check("macOS: refused, untried there",
      call.call(:new_model, {}).to_s.include?("only verified on Windows") && model.closes.empty?)
$platform = :platform_win

model = doc("", false)
server.send(:transaction, "action" => "start")
check("inside a transaction: refused",
      call.call(:new_model, {}).to_s.include?("can't run inside") && model.closes.empty?)
server.send(:transaction, "action" => "abort")

model = doc("", false)
result = call.call(:eval_ruby, "code" => "Sketchup.file_new")
check("eval_ruby's refusal points to new_model",
      result.to_s.include?("use the new_model tool"), result.inspect)

# Timers ------------------------------------------------------------------

doc("", false)
timers = SU_MCP::Server::CodeTimers
other = UI.start_timer(0.1, true) { }
check("a timer started outside eval_ruby isn't tracked", !timers.ids.key?(other), timers.ids.inspect)

$fired = 0
result = call.call(:eval_ruby, "code" => "$once = UI.start_timer(0.1, false) { $fired += 1; fire($once) }")
check("one-shot from eval_ruby: tracked until it fires", timers.ids[$once] == false, timers.ids.inspect)
fire($once)
check("one-shot: fired again from its own block, it runs once",
      $fired == 1 && !UI.timers.key?($once) && !timers.ids.key?($once), [$fired, timers.ids].inspect)

$ticks = 0
call.call(:eval_ruby, "code" => "$rep = UI.start_timer(0.1, true) { $ticks += 1 }\n" \
                                 "$parent = UI.start_timer(0.1, false) { $nested = UI.start_timer(0.1, true) { } }\n" \
                                 "$pending = UI.start_timer(60, false) { }")
fire($rep)
fire($rep)
fire($parent)
check("repeating: tracked, and keeps firing", $ticks == 2 && timers.ids[$rep] == true, [$ticks, timers.ids].inspect)
check("a timer started from a tracked timer's block is tracked", timers.ids[$nested] == true, timers.ids.inspect)

call.call(:eval_ruby, "code" => "$own = UI.start_timer(0.1, true) { }; UI.stop_timer($own)")
check("one the code stops itself is forgotten", !timers.ids.key?($own), timers.ids.inspect)

result = call.call(:stop_timers, {})
check("stop_timers: stops each tracked timer and names it",
      Array(result[:stopped]).sort == [$rep, $nested, $pending].sort &&
        ([$rep, $nested, $pending] & UI.timers.keys).empty? && timers.ids.empty?,
      [result, UI.timers.keys].inspect)
check("stop_timers: leaves everyone else's", UI.timers.key?(other), UI.timers.keys.inspect)
check("stop_timers: with none left, stops nothing", call.call(:stop_timers, {})[:stopped] == [])
check("stop_timers: an unknown argument is refused",
      call.call(:stop_timers, "all" => true).to_s.include?("unknown argument"))

call.call(:eval_ruby, "code" => "raise 'boom'")
after_error = UI.start_timer(0.1, true) { }
check("tracking ends with the code, even when it raises", !timers.ids.key?(after_error), timers.ids.inspect)

puts
if $failures.zero?
  puts "ALL TESTS PASSED"
else
  puts "#{$failures} FAILED"
  exit 1
end
