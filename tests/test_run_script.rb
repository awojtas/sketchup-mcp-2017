# Checks run_script: a build script runs as one operation, a failure undoes
# it and names the script's own file and line, a run that outlasts its time
# limit is stopped and undone, and every run's record can be fetched by its
# run_id afterwards.
#
# Runs outside SketchUp, against a model that records its operations. A real
# run on SketchUp Make 2017 is listed in the pull request that added the tool.

require "tmpdir"

$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)
require "fake_geometry"

$failures = 0
def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label} -- #{detail}")
  $failures += 1 unless ok
end

module Geom
  # SketchUp's takes no argument for the identity.
  class Transformation
    def initialize(offset = [0.0, 0.0, 0.0]); @offset = offset; end
  end

  class BoundingBox
    def initialize; @lo = nil; end
    def empty?; @lo.nil?; end
  end
end

# The model run_script clears and summarises: its entities are the groups
# scripts make, and its definitions purge what nothing uses.
class FakeModel
  attr_accessor :active_path
  def entities
    e = active_entities
    def e.length; groups.length; end
    def e.clear!; $cleared << groups.length; groups.clear; end
    e
  end

  def definitions
    @definitions ||= Struct.new(:length).new(3).tap do |d|
      def d.purge_unused; $purged += 1; self.length = 1; end
    end
  end
end

def fresh_model
  model = FakeModel.new
  Sketchup.define_singleton_method(:active_model) { model }
  model
end

$dir = Dir.mktmpdir
def script_file(name, code)
  path = File.join($dir, name)
  File.write(path, code)
  path
end

def run(server, params)
  server.send(:run_script, params)[:result]
rescue StandardError => e
  e.message
end

server = SU_MCP::Server.new
class << server
  # The parts and bounds come from cut_list's survey, checked in
  # test_cut_list.rb; here, every group is a part.
  def survey(entities, _transform)
    parts = entities.groups.map { |g| { entity: g } }
    { parts: parts, bounds: Geom::BoundingBox.new }
  end

  # cut_list's own test, checked there.
  def solid_part?(part)
    part[:entity].manifold?
  end
end

# A script that finishes is kept, as one operation named after it.
model = fresh_model
ok = script_file("bench.rb", <<-RUBY)
  b = SU_MCP::Build
  b.part("Top", [0, 0, 40], [60, 30, 2])
  b.part("Leg", [0, 0, 0], [4, 4, 40])
  puts "built"
RUBY
result = run(server, "path" => ok, "run_id" => "r1")
check("success: one operation, committed, named after the script",
      model.operations == [[:start, "Run bench.rb"], [:commit]], model.operations.inspect)
check("success: run_id, status and elapsed time",
      result.is_a?(Hash) && result[:run_id] == "r1" && result[:status] == "succeeded" &&
        result[:elapsed_s].is_a?(Float), result.inspect)
check("success: entities and parts counted, solid or not",
      result.is_a?(Hash) && result[:entities] == 2 && result[:parts] == 2 && result[:non_solid] == 0,
      result.inspect)
check("success: what it printed", result.is_a?(Hash) && result[:stdout] == "built\n", result.inspect)

# A part that isn't solid is named.
model = fresh_model
open_part = script_file("open.rb", 'g = Sketchup.active_model.active_entities.add_group; g.name = "Panel"; g.entities.add_face([0,0,0],[1,0,0],[1,1,0])')
result = run(server, "path" => open_part)
check("non-solid: counted and named",
      result.is_a?(Hash) && result[:non_solid] == 1 && result[:non_solid_parts].first[:name] == "Panel",
      result.inspect)

# A script that raises halfway is undone, and says where, in its own file.
model = fresh_model
broken = script_file("sofa.rb", <<-RUBY)
  SU_MCP::Build.part("Seat", [0, 0, 40], [180, 80, 10])

  def arm(side)
    raise ArgumentError, "no arm on the \#{side}"
  end
  arm(:left)
RUBY
err = run(server, "path" => broken, "run_id" => "r2")
check("failure: the operation is aborted, not committed",
      model.operations == [[:start, "Run sofa.rb"], [:abort]], model.operations.inspect)
check("failure: the class, the message and the script's own file and line",
      err.to_s.start_with?("ArgumentError: no arm on the left at #{broken}:4:"), err.inspect)
check("failure: says nothing was kept, and which run", err.to_s.include?("Nothing the script did was kept.") &&
                                                       err.to_s.include?("Run r2."), err.inspect)
record = run(server, "result_of" => "r2")
check("failure: its record has the error and the frames inside the script",
      record.is_a?(Hash) && record[:status] == "failed" && record[:error][:class] == "ArgumentError" &&
        record[:error][:frames].length == 2 && record[:error][:frames].all? { |f| f.start_with?("#{broken}:") } &&
        record[:error][:rolled_back] == true,
      record.inspect)

# A syntax error isn't a StandardError, and once got no reply at all.
model = fresh_model
typo = script_file("typo.rb", "SU_MCP::Build.part(\"A\", [0, 0, 0], [1, 1, 1])
def arm(side
")
err = run(server, "path" => typo, "run_id" => "r-syntax")
check("syntax error: reported as one, at the script's line, nothing kept",
      err.to_s.start_with?("SyntaxError: #{typo}:2:") && err.to_s.include?("Nothing the script did was kept.") &&
        model.operations == [[:start, "Run typo.rb"], [:abort]],
      [err, model.operations].inspect)
record = run(server, "result_of" => "r-syntax")
check("syntax error: its record has the class and the line",
      record[:error][:class] == "SyntaxError" && record[:error][:frames] == ["#{typo}:2"], record.inspect)

model = fresh_model
deep = script_file("deep.rb", "def down(n); down(n + 1); end
down(0)
")
err = run(server, "path" => deep)
check("runaway recursion: reported, and the operation aborted",
      err.to_s.start_with?("SystemStackError") && model.operations == [[:start, "Run deep.rb"], [:abort]],
      [err[0, 200], model.operations].inspect)

# A failed Build call undoes the script once.
model = fresh_model
bad_part = script_file("bad.rb", 'SU_MCP::Build.part("A", [0, 0, 0], [1, 1, 1]); SU_MCP::Build.part("B", [0, 0, 0], [0.00001] * 3, type: "sphere")')
err = run(server, "path" => bad_part)
check("failed Build call: one operation, aborted once",
      model.operations == [[:start, "Run bad.rb"], [:abort]], model.operations.inspect)
check("failed Build call: points at the script's line", err.to_s.include?("at #{bad_part}:1:"), err.inspect)

# A run that outlasts its time limit is stopped and undone.
model = fresh_model
slow = script_file("slow.rb", "SU_MCP::Build.part(\"A\", [0, 0, 0], [1, 1, 1])\nsleep 5\n")
err = run(server, "path" => slow, "timeout_s" => 0.2, "run_id" => "r3")
check("timeout: stopped, and the operation aborted",
      err.to_s.start_with?("Timed out after 0.2s at #{slow}:2:") &&
        model.operations == [[:start, "Run slow.rb"], [:abort]], [err, model.operations].inspect)
check("timeout: recorded as such", run(server, "result_of" => "r3")[:error][:timed_out] == true)

# clear empties the model inside the same operation, so a failure keeps it.
model = fresh_model
model.active_entities.add_group
$cleared = []
$purged = 0
result = run(server, "path" => ok, "clear" => true)
check("clear: erased first, unused definitions purged until none are left",
      $cleared == [1] && $purged == 2 && result.is_a?(Hash) && result[:entities] == 2 && result[:cleared] == true,
      [$cleared, $purged, result].inspect)
check("clear: within the script's operation",
      model.operations == [[:start, "Run bench.rb"], [:commit]], model.operations.inspect)

model = fresh_model
model.active_path = [:open_group]
err = run(server, "path" => ok, "clear" => true)
check("clear: refused while a group is open for editing",
      err.to_s.include?("open for editing") && model.operations.empty?, [err, model.operations].inspect)

# then runs the checks after a successful build.
model = fresh_model
server.define_singleton_method(:cut_list) { |params| { success: true, result: { rows: [], params: params } } }
server.define_singleton_method(:check_model) { |_params| raise "check failed" }
result = run(server, "path" => ok, "then" => %w[cut_list check_model])
check("then: each check's result, or its error",
      result.is_a?(Hash) && result[:then]["cut_list"] == { rows: [], params: {} } &&
        result[:then]["check_model"] == { error: "check failed" }, result.inspect)
err = run(server, "path" => ok, "then" => %w[export_scene])
check("then: only the checks", err.to_s.include?("then accepts cut_list, check_model"), err.inspect)

# The build is kept once the script finishes, so a summary that fails
# doesn't turn it into a failed run.
model = fresh_model
server.define_singleton_method(:run_summary) { |_m| raise "summary broke" }
result = run(server, "path" => ok, "run_id" => "r-kept")
check("summary failure: still succeeded, committed, with the reason",
      result.is_a?(Hash) && result[:status] == "succeeded" && result[:summary_error] == "summary broke" &&
        model.operations == [[:start, "Run bench.rb"], [:commit]], [result, model.operations].inspect)
server.singleton_class.send(:remove_method, :run_summary)

# Inside a batch, it's refused: a late batch is sent again.
model = fresh_model
%w[true false].each do |wrap|
  model = fresh_model
  out = begin
    server.send(:batch, "calls" => [{ "tool" => "create_component", "args" => {} },
                                    { "tool" => "run_script", "args" => { "path" => ok } }],
                "wrap_undo" => wrap == "true")
  rescue StandardError => e
    e.message
  end
  check("in a batch (wrap_undo #{wrap}): refused before anything runs",
        out.to_s.include?("can't run inside a batch") && model.operations.empty? &&
          model.active_entities.groups.empty?, [out, model.operations].inspect)
end

# Arguments.
check("a missing file is refused", run(server, "path" => File.join($dir, "nope.rb")).to_s.include?("no file at"))
check("an unknown run is refused", run(server, "result_of" => "nope").to_s.include?("no run nope"))
check("an unknown argument is refused", run(server, "path" => ok, "timeout" => 5).to_s.include?("unknown argument"))

# Inside a transaction the script joins it, and a failure aborts it.
model = fresh_model
server.send(:transaction, "action" => "start")
run(server, "path" => broken)
check("in a transaction: joined, and aborted by the failure",
      model.operations == [[:start, "MCP transaction"], [:abort]], model.operations.inspect)
server.send(:transaction, "action" => "abort")

# eval_ruby still behaves as it did.
model = fresh_model
value = server.send(:eval_ruby, "code" => "1 + 1")[:result][:value]
check("eval_ruby: still evaluates", value == 2 && model.operations == [[:start, "MCP eval_ruby"], [:commit]],
      [value, model.operations].inspect)
err = begin
  server.send(:eval_ruby, "code" => "x = 1\nnope")
rescue StandardError => e
  e.message
end
check("eval_ruby: still names its own line", err.to_s.include?("at line 2"), err.inspect)
check("eval_ruby: says its operation was undone", err.to_s.include?("undid everything the script had done"),
      err.inspect)

# A call that opens a modal dialog blocked the server until a person dismissed
# it, and from a timer came back after every dismissal (#140). Refused before
# anything runs.
model = fresh_model
modal = script_file("fresh.rb", "SU_MCP::Build.part(\"A\", [0, 0, 0], [1, 1, 1])\nSketchup.file_new\n")
err = run(server, "path" => modal, "run_id" => "r-modal")
check("modal: run_script refuses, naming the call",
      err.to_s.start_with?("run_script refused: Sketchup.file_new opens a modal dialog"), err.inspect)
check("modal: run_script ran nothing and kept no record",
      model.operations.empty? && run(server, "result_of" => "r-modal").to_s.include?("no run r-modal"),
      [model.operations, run(server, "result_of" => "r-modal")].inspect)

model = fresh_model
latin1 = script_file("café.rb", "# caf\xE9\nUI.messagebox('done')\n".b)
err = run(server, "path" => latin1)
check("modal: found in a script that isn't valid UTF-8",
      err.to_s.start_with?("run_script refused: UI.messagebox") && model.operations.empty?,
      [err, model.operations].inspect)

eval_ruby = lambda do |code|
  begin
    server.send(:eval_ruby, "code" => code)[:result]
  rescue StandardError => e
    e.message
  end
end
[
  ["Sketchup.open_file(path)", "Sketchup.open_file"],
  ["UI.start_timer(0.1, false) { Sketchup . file_new }", "Sketchup.file_new"],
  ["::UI.messagebox('done')", "UI.messagebox"],
  ["UI.inputbox(['Width'])", "UI.inputbox"],
  ["UI.savepanel('Save')", "UI.savepanel"],
  ["UI.openpanel('Open')", "UI.openpanel"],
  ["UI.select_directory", "UI.select_directory"],
].each do |code, call|
  model = fresh_model
  err = eval_ruby.call(code)
  check("modal: eval_ruby refuses #{call}, running nothing",
        err.to_s.start_with?("eval_ruby refused: #{call} opens a modal dialog") && model.operations.empty?,
        [err, model.operations].inspect)
end
model = fresh_model
result = eval_ruby.call("file_newer = 1; my_UI = 2; file_newer + my_UI")
check("modal: names that merely contain one still run",
      result.is_a?(Hash) && result[:value] == 3, result.inspect)

# The time limit of the request is the tool's own when that is longer.
limit = lambda { |name, args| server.send(:time_limit, "method" => "tools/call", "params" => { "name" => name, "arguments" => args }) }
check("time limit: run_script's, and time for the summary", limit.call("run_script", "timeout_s" => 300) == 330)
check("time limit: run_script's default", limit.call("run_script", {}) == 150)
check("time limit: and for the checks", limit.call("run_script", "timeout_s" => 10, "then" => ["check_model"]) == 310)
check("time limit: a malformed one is the request's", limit.call("eval_ruby", "timeout" => true) == 60 &&
                                                      limit.call("run_script", "timeout_s" => [1]) == 60)
check("time limit: eval_ruby's, when longer", limit.call("eval_ruby", "timeout" => 90) == 95.0)
check("time limit: never shorter than the request's", limit.call("run_script", "timeout_s" => 1) == 60)
check("time limit: other tools, the request's", limit.call("measure", "id" => 1) == 60)
check("time limit: the legacy command format too",
      server.send(:time_limit, "command" => "run_script", "parameters" => { "timeout_s" => 200 }) == 230)

puts
if $failures.zero?
  puts "ALL TESTS PASSED"
else
  puts "#{$failures} FAILED"
  exit 1
end
