# Checks that tools join the operation batch or transaction holds open rather
# than starting their own. SketchUp doesn't nest operations: starting one
# commits the open one, so the batch stops being one undo step and the
# caller's abort can no longer take back what came before.
#
# Runs outside SketchUp, against a model that records its operations.

$LOAD_PATH.unshift File.expand_path("support", __dir__)
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)
require "fake_geometry"

$failures = 0
def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label} -- #{detail}")
  $failures += 1 unless ok
end

def fresh_model
  model = FakeModel.new
  Sketchup.define_singleton_method(:active_model) { model }
  model
end

def attempt(server, tool, params)
  server.send(tool, params)
  nil
rescue StandardError => e
  e.message
end

def call(server, tool, args)
  resp = server.send(:handle_tool_call, "params" => { "name" => tool, "arguments" => args }, "id" => 1)
  resp[:error] ? resp[:error][:message] : nil
end

server = SU_MCP::Server.new
ABORTED = SU_MCP::Server::OUTER_ABORTED

# cut_pocket against a stand-in solid: the volume it reports after the cut
# decides whether the cut is accepted.
$target = nil
$after_volume = 900.0
class << server
  def resolve_solid(_model, _id, _role); $target; end
  def world_cm_to_local(_target, p); p; end
  def draw_profile(_entities, _pts); :face; end
  def solid_stats(group)
    volume = group.equal?($target) && $cut_done ? $after_volume : 1000.0
    { manifold: true, volume_cm3: volume, bounds_cm: { min: [0, 0, 0], max: [10, 10, 10] } }
  end
end
server.define_singleton_method(:pushpull_into) { |*| $cut_done = true }
POCKET = { "id" => 1, "points" => [[0, 0, 10], [1, 0, 10], [1, 1, 10]], "depth" => 1 }

def pocket_target(model)
  $cut_done = false
  $target = model.active_entities.add_group
end

# eval_ruby, batch's own documented example, joins the batch.
model = fresh_model
server.send(:batch, "calls" => [{ "tool" => "eval_ruby", "args" => { "code" => "1" } },
                                { "tool" => "eval_ruby", "args" => { "code" => "2" } }])
check("eval_ruby in a batch: only the batch's operation is opened",
      model.operations == [[:start, "MCP batch"], [:commit]], model.operations.inspect)

model = fresh_model
server.send(:eval_ruby, "code" => "1")
check("eval_ruby alone: opens its own",
      model.operations == [[:start, "MCP eval_ruby"], [:commit]], model.operations.inspect)

# A cut inside a transaction joins it.
model = fresh_model
pocket_target(model)
server.send(:transaction, "action" => "start")
server.send(:cut_pocket, POCKET)
server.send(:transaction, "action" => "commit")
check("cut_pocket in a transaction: only the transaction's operation is opened",
      model.operations == [[:start, "MCP transaction"], [:commit]], model.operations.inspect)

# A failed cut can't be rolled back on its own, so the transaction goes, and
# the caller is told rather than committing a half-cut part.
model = fresh_model
pocket_target(model)
$after_volume = 1000.0  # removed nothing: refused after the cut was made
server.send(:transaction, "action" => "start")
err = call(server, "cut_pocket", POCKET)
check("failed cut in a transaction: the transaction is aborted",
      model.operations == [[:start, "MCP transaction"], [:abort]], model.operations.inspect)
check("failed cut in a transaction: the error says so",
      err && err.include?(ABORTED), err.inspect)
err = attempt(server, :transaction, "action" => "commit")
check("failed cut in a transaction: commit refuses rather than reporting success",
      err && err.include?("cut_pocket"), err.inspect)
check("failed cut in a transaction: commit doesn't touch the model",
      model.operations == [[:start, "MCP transaction"], [:abort]], model.operations.inspect)
model = fresh_model
server.send(:create_component, "type" => "cube")
check("after the aborted transaction: tools open their own again",
      model.operations == [[:start, "MCP create_component"], [:commit]], model.operations.inspect)
$after_volume = 900.0

# Refused before it touched anything: the transaction stays open.
model = fresh_model
pocket_target(model)
server.send(:transaction, "action" => "start")
err = attempt(server, :cut_pocket, POCKET.merge("depth" => 0))
check("cut_pocket refused up front: the transaction is left open",
      err && model.operations == [[:start, "MCP transaction"]], model.operations.inspect)
server.send(:transaction, "action" => "abort")

# In a batch that carries on past errors, a call that aborted the batch's
# operation stops it: anything after would land outside it.
model = fresh_model
pocket_target(model)
$after_volume = 1000.0
result = server.send(:batch, "stop_on_error" => false,
                     "calls" => [{ "tool" => "cut_pocket", "args" => POCKET },
                                 { "tool" => "eval_ruby", "args" => { "code" => "1" } }])
check("failed cut in a batch: the batch is aborted once",
      model.operations == [[:start, "MCP batch"], [:abort]], model.operations.inspect)
check("failed cut in a batch: the batch stops and reports failure",
      result[:success] == false && result[:result][:completed] == 1, result.inspect)
$after_volume = 900.0

# eval_ruby can't say what it changed, so its failure aborts the transaction.
model = fresh_model
server.send(:transaction, "action" => "start")
err = call(server, "eval_ruby", "code" => "raise 'boom'")
check("failed eval_ruby in a transaction: the transaction is aborted",
      model.operations == [[:start, "MCP transaction"], [:abort]] && err.include?(ABORTED) &&
        !err.include?("undid everything the script had done"),
      [model.operations, err].inspect)
server.send(:transaction, "action" => "abort")

# Tools that only add parts erase what they made and leave the operation open.
model = fresh_model
server.send(:transaction, "action" => "start")
server.send(:create_component, "type" => "cube")
err = attempt(server, :create_components,
              "items" => [{ "type" => "cube" }, { "type" => "sphere", "dimensions" => [0.00001] * 3 }])
check("failed create_components in a transaction: its parts are erased, the earlier part kept",
      err && model.active_entities.groups.length == 1, model.active_entities.groups.length)
server.send(:create_components, "items" => [{ "type" => "cube" }])
server.send(:transaction, "action" => "commit")
check("create_components in a transaction: only the transaction's operation is opened",
      model.operations == [[:start, "MCP transaction"], [:commit]], model.operations.inspect)

# A transaction can't open inside a batch or another transaction: starting it
# would commit the one already open.
model = fresh_model
server.send(:transaction, "action" => "start")
err = attempt(server, :transaction, "action" => "start")
check("transaction start inside a transaction is refused",
      err && model.operations == [[:start, "MCP transaction"]], [err, model.operations].inspect)
server.send(:transaction, "action" => "abort")

# Nor can one be committed or aborted from inside a batch: that would end the
# batch's operation under it.
model = fresh_model
result = server.send(:batch, "calls" => [{ "tool" => "transaction", "args" => { "action" => "commit" } }])
check("transaction commit inside a batch is refused",
      result[:success] == false && model.operations == [[:start, "MCP batch"], [:abort]],
      [result[:error], model.operations].inspect)

# A transaction a tool aborted, never closed by the caller, doesn't stop a
# later batch that carries on past errors.
model = fresh_model
pocket_target(model)
$after_volume = 1000.0
server.send(:transaction, "action" => "start")
call(server, "cut_pocket", POCKET)
$after_volume = 900.0
result = server.send(:batch, "wrap_undo" => false,
                     "calls" => [{ "tool" => "eval_ruby", "args" => { "code" => "1" } },
                                 { "tool" => "eval_ruby", "args" => { "code" => "2" } }])
check("a stale abort doesn't stop a later batch",
      result[:success] && result[:result][:count] == 2, result.inspect)
err = attempt(server, :transaction, "action" => "commit")
check("a stale abort is still reported to the transaction's commit",
      err && err.include?("cut_pocket"), err.inspect)

# A batch inside a transaction joins it, and a failure in it aborts the
# transaction, which hears about it at commit.
model = fresh_model
pocket_target(model)
$after_volume = 1000.0
server.send(:transaction, "action" => "start")
result = server.send(:batch, "calls" => [{ "tool" => "cut_pocket", "args" => POCKET }])
err = attempt(server, :transaction, "action" => "commit")
check("failed batch in a transaction: aborted once, and commit refuses",
      result[:success] == false && model.operations == [[:start, "MCP transaction"], [:abort]] &&
        err && err.include?("cut_pocket"),
      [result[:error], model.operations, err].inspect)
$after_volume = 900.0

# A batch inside a transaction joins it.
model = fresh_model
server.send(:transaction, "action" => "start")
server.send(:batch, "calls" => [{ "tool" => "eval_ruby", "args" => { "code" => "1" } }])
server.send(:transaction, "action" => "commit")
check("batch in a transaction: only the transaction's operation is opened",
      model.operations == [[:start, "MCP transaction"], [:commit]], model.operations.inspect)

puts
if $failures.zero?
  puts "ALL TESTS PASSED"
else
  puts "#{$failures} FAILED"
  exit 1
end
