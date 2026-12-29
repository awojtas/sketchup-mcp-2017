# Drives the extension's socket loop outside SketchUp.
#
# The bug under test: the loop ran on SketchUp's UI thread and called
# client.gets, which blocks until a newline arrives. The Python client connects
# at startup and stays silent until a tool is invoked, so the UI froze.

$LOAD_PATH.unshift File.expand_path("support", __dir__)
$log_lines = []

# Emulate the parts of SketchUp 2017's Ruby 2.2.4 that modern Ruby has since
# gained. Without this the suite runs on whatever Ruby is installed, happily
# accepts 2.4-only methods, and proves nothing about the target platform --
# Hash#compact on the success-serialisation path broke every tool call on 2017
# while passing locally.
#
# scripts/check_ruby22_compat.py catches these statically; this catches them
# at runtime, on the paths the tests actually drive.
class Hash
  undef_method :compact  if method_defined?(:compact)
  undef_method :compact! if method_defined?(:compact!)
end

require 'socket'
require 'json'
load File.expand_path("../su_mcp/su_mcp/main.rb", __dir__)

PORT = 9876
$failures = 0

def check(label, ok, detail = nil)
  puts(ok ? "  PASS  #{label}" : "  FAIL  #{label}#{detail ? " -- #{detail}" : ''}")
  $failures += 1 unless ok
end


# Poll until a response line shows up. Fixed poll counts race loopback
# delivery: polls take microseconds, so they can all run before the kernel
# has handed the bytes over.
def pump(server, client, timeout = 5)
  deadline = Time.now + timeout
  while Time.now < deadline
    server.send(:tick)
    return client.gets if IO.select([client], nil, nil, 0.02)
  end
  nil
end

server = SU_MCP::Server.new
server.instance_variable_set(:@port, PORT)
$log_lines.clear
server.start
poll = lambda { server.send(:tick) }

# --- Menu feedback ---------------------------------------------------------
# Start Server gives no other visible confirmation, so if lifecycle messages
# don't reach the Ruby Console the menu item looks like it does nothing. The
# imported v2.0.0 logger defaulted the console threshold to WARN, which
# silenced exactly these lines.
puts "\n0. Starting the server reports to the Ruby Console"
check("start wrote to the console", !$log_lines.empty?)
check("console mentions listening/started",
      $log_lines.any? { |l| l =~ /listening|starting/i }, $log_lines.inspect)

# --- The regression itself -------------------------------------------------
# A client that connects and says nothing must not stall the caller. Before the
# fix this blocked forever; the assertion is on elapsed wall-clock time.
puts "\n1. Idle client must not block the UI thread"
client = TCPSocket.new('127.0.0.1', PORT)
t0 = Time.now
30.times { poll.call }
elapsed = Time.now - t0
check("30 polls with a silent connected client returned promptly", elapsed < 0.5,
      format("took %.3fs", elapsed))

# A client attaching is the moment the two halves meet, and the console is the
# only place a user can see it. Logged at DEBUG it never reached them.
check("client connection is reported to the console",
      $log_lines.any? { |l| l =~ /client .*connected/i }, $log_lines.last(3).inspect)

# --- Normal request/response ----------------------------------------------
puts "\n2. Request gets a response"
client.write({ jsonrpc: "2.0", id: 1, method: "prompts/list" }.to_json + "\n")
client.flush
line = pump(server, client)
parsed = line ? JSON.parse(line) : nil
check("response received", !parsed.nil?, line.inspect)
check("id echoed back", parsed && parsed["id"] == 1, parsed.inspect)

# --- Persistence -----------------------------------------------------------
# The Python client reuses one socket across tool calls. Closing after each
# request forced a reconnect every time.
puts "\n3. Same socket serves a second request"
client.write({ jsonrpc: "2.0", id: 2, method: "prompts/list" }.to_json + "\n")
client.flush
line2 = pump(server, client)
parsed2 = line2 ? JSON.parse(line2) : nil
check("second response on the same connection", parsed2 && parsed2["id"] == 2, line2.inspect)

# --- TCP fragmentation -----------------------------------------------------
# A request split across segments must be reassembled across timer ticks, not
# discarded. A fixed per-tick read budget loses these.
puts "\n4. Request split across packets is reassembled"
payload = { jsonrpc: "2.0", id: 3, method: "prompts/list" }.to_json + "\n"
half = payload.length / 2
client.write(payload[0...half]); client.flush
20.times { server.send(:tick); sleep 0.005 }   # first half only; must not be dropped
client.write(payload[half..-1]); client.flush
line3 = pump(server, client)
parsed3 = line3 ? JSON.parse(line3) : nil
check("fragmented request answered", parsed3 && parsed3["id"] == 3, line3.inspect)

# --- Malformed input -------------------------------------------------------
puts "\n5. Malformed JSON yields a parse error, connection survives"
client.write("this is not json\n"); client.flush
line4 = pump(server, client)
parsed4 = line4 ? JSON.parse(line4) : nil
check("parse error returned", parsed4 && parsed4["error"] &&
      parsed4["error"]["code"] == -32700, line4.inspect)

client.write({ jsonrpc: "2.0", id: 5, method: "prompts/list" }.to_json + "\n")
client.flush
line5 = pump(server, client)
check("connection still usable afterwards", line5 && JSON.parse(line5)["id"] == 5, line5.inspect)

# --- Reconnect -------------------------------------------------------------
puts "\n6. Server recovers after the client disconnects"
client.close
20.times { server.send(:tick); sleep 0.005 }
check("client slot released", server.instance_variable_get(:@clients).empty?)

client2 = TCPSocket.new('127.0.0.1', PORT)
20.times { server.send(:tick); sleep 0.005 }
client2.write({ jsonrpc: "2.0", id: 9, method: "prompts/list" }.to_json + "\n")
client2.flush
line6 = pump(server, client2)
check("new client served", line6 && JSON.parse(line6)["id"] == 9, line6.inspect)

client2.close
20.times { server.send(:tick); sleep 0.005 }

# --- Re-entrancy -----------------------------------------------------------
# SketchUp keeps firing UI timers while a previous callback is blocked inside
# a native call, so a slow model.export re-enters tick from underneath itself
# and two frames mutate @clients at once. Observed on Make 2017 during an STL
# export. Simulate by re-entering tick from inside a handler.
puts "\n7b. tick does not re-enter itself"
reentered = false
server.define_singleton_method(:service_clients) do |*args|
  # Stand in for a blocking model.export: the timer fires again mid-call.
  reentered = true if args.empty? && @in_tick == false
  args.empty? ? server.send(:tick) : super(*args)
end
server.send(:tick)
server.singleton_class.send(:remove_method, :service_clients)
check("nested tick did not service the outer frame's clients", !reentered)
check("guard released after the call", server.instance_variable_get(:@in_tick) == false)

# --- A call that never returns ---------------------------------------------
# A native call that never returns (OBJ export on post-trial Make, #124) left
# every later tick returning on @in_tick: nothing accepted, nothing answered,
# and Stop/Start couldn't help as neither reset the guard. Issue #133. The
# client drops its socket after a read timeout and reconnects, so a request
# made on a new connection must be answered, naming the stuck tool, without
# being run. Simulate the stuck call as a handler that keeps running timer
# ticks, as SketchUp does while a blocking native call pumps messages.
def ask_while_stuck(server, id)
  late = TCPSocket.new('127.0.0.1', PORT)
  late.write({ jsonrpc: "2.0", id: id, method: "tools/call",
               params: { name: "ping", arguments: {} } }.to_json + "\n")
  late.flush
  deadline = Time.now + 3
  while Time.now < deadline
    server.send(:tick)
    return [late, late.gets] if IO.select([late], nil, nil, 0.02)
  end
  [late, nil]
end

[[:plain, "while a call is stuck"],
 [:restart, "after Stop/Start while a call is stuck"]].each do |mode, label|
  puts "\n7c. A new client is answered #{label}"
  late = late_reply = nil
  ran_ping = false
  server.define_singleton_method(:units_info) do |_args|
    if mode == :restart
      stop
      start
    end
    late, late_reply = ask_while_stuck(self, 31)
    { success: true }
  end
  server.define_singleton_method(:handle_tool_call) do |req|
    ran_ping = true if req["params"] && req["params"]["name"] == "ping" && @in_tick
    super(req)
  end

  stuck = TCPSocket.new('127.0.0.1', PORT)
  stuck.write({ jsonrpc: "2.0", id: 30, method: "tools/call",
                params: { name: "units_info", arguments: {} } }.to_json + "\n")
  stuck.flush
  # A zero limit, so the stuck call is past it at once.
  limit = server.instance_variable_get(:@request_timeout)
  server.instance_variable_set(:@request_timeout, 0)
  before = $log_lines.length
  outer = pump(server, stuck)
  server.instance_variable_set(:@request_timeout, limit)
  server.singleton_class.send(:remove_method, :units_info)
  server.singleton_class.send(:remove_method, :handle_tool_call)
  check("a call past its limit is logged once, naming it",
        $log_lines[before..-1].grep(/Still inside units_info.*past its/).length == 1,
        $log_lines[before..-1].inspect)

  busy = late_reply ? JSON.parse(late_reply) : nil
  check("got a reply while the call was still running", !busy.nil?)
  check("the reply is a busy error",
        busy && busy["error"] && busy["error"]["code"] == SU_MCP::ERR_BUSY, busy.inspect)
  check("the reply names the stuck tool",
        busy && busy["error"]["message"].include?("units_info"), busy.inspect)
  check("the request was refused, not run", !ran_ping)
  if mode == :plain
    check("the stuck call's own reply still arrives once it returns",
          outer && JSON.parse(outer)["id"] == 30, outer.inspect)
  end
  check("guard released after the call", server.instance_variable_get(:@in_tick) == false)

  # Once the call returns, the client that connected meanwhile is served
  # normally on the same connection.
  late.write({ jsonrpc: "2.0", id: 32, method: "tools/call",
               params: { name: "ping", arguments: {} } }.to_json + "\n")
  late.flush
  after = pump(server, late)
  parsed = after ? JSON.parse(after) : nil
  check("that client is served once the call returns",
        parsed && parsed["id"] == 32 && parsed["result"], after.inspect)
  late.close
  stuck.close
end

# --- The success path must actually serialise --------------------------------
# Every check above drives error paths or metadata calls. Hash#compact (Ruby
# 2.4+) sat on the *success* serialiser, so on SketchUp 2017 every tool call
# that worked died on the way out while failures returned fine. Exercise a
# successful tool call end to end.
puts "\n8. A successful tool call serialises its response"
client4 = TCPSocket.new('127.0.0.1', PORT)
20.times { server.send(:tick); sleep 0.005 }
client4.write({ jsonrpc: "2.0", id: 21, method: "tools/call",
                params: { name: "ping", arguments: {} } }.to_json + "\n")
client4.flush
line8 = pump(server, client4)
parsed8 = line8 ? JSON.parse(line8) : nil
check("successful tool call returned a response", !parsed8.nil?, line8.inspect)
check("response is a result, not an error",
      parsed8 && parsed8["result"] && !parsed8["error"], parsed8.inspect)
check("ping reports the protocol the client checks",
      parsed8 && parsed8["result"]["structured"]["protocol"] == SU_MCP::Server::PROTOCOL,
      parsed8.inspect)
check("no NoMethodError leaked into the response",
      !(line8.to_s =~ /NoMethodError|undefined method/), line8.inspect)

# --- Payloads must survive serialisation -----------------------------------
# Handlers that return their data alongside :success rather than under
# :result -- get_selection is { success: true, entities: [...] } -- used to
# serialise to the bare string "Success", silently discarding everything.
# Upstream issue #15.
puts "\n9. Tool payloads survive serialisation"
def serialised_text(server, tool_name)
  response = server.send(:handle_tool_call,
                         "jsonrpc" => "2.0", "id" => 1,
                         "params" => { "name" => tool_name, "arguments" => {} })
  response[:result] && response[:result][:content] && response[:result][:content][0][:text]
end

# get_selection is the handler upstream issue #15 was filed against.
[
  [{ success: true, entities: [{ id: 1, type: "face" }] }, /entities/, "data beside :success"],
  [{ success: true, result: { count: 7 } },               /count/,    "data under :result"],
  [{ success: true },                                      /^Success$/, "no payload at all"],
].each do |handler_result, expected, label|
  server.define_singleton_method(:get_selection) { handler_result }
  text = serialised_text(server, "get_selection")
  check("#{label} -> payload preserved", !(text.to_s =~ expected).nil?, text.inspect)
end

client4.close

# --- Dead sockets must be dropped, not retried forever ---------------------
# Windows reports several distinct errno values when a connection dies
# (ECONNABORTED, ENOTCONN, ...). An unhandled one used to leave @client set,
# so every tick retried the dead socket and logged the same backtrace --
# thousands of lines in the Ruby Console. Any read error must drop the client.
puts "\n7. A socket raising an unexpected errno is dropped, not retried"
[Errno::ECONNABORTED, Errno::ENOTCONN, IOError].each do |error_class|
  dead = Object.new
  dead.define_singleton_method(:read_nonblock) { |*| raise error_class, "simulated" }
  dead.define_singleton_method(:close) { true }

  server.instance_variable_set(:@clients, [{ id: 99, sock: dead, buffer: "".force_encoding(Encoding::BINARY) }])
  before = $log_lines.length
  3.times { server.send(:tick) }

  dropped = server.instance_variable_get(:@clients).empty?
  check("#{error_class} drops the client", dropped)
  # One report, not one per tick.
  check("#{error_class} logged once, not per tick",
        $log_lines[before..-1].grep(/error|Dropping|disconnected/i).length <= 1,
        $log_lines[before..-1].inspect)
end

# Still able to serve a real client afterwards.
client3 = TCPSocket.new('127.0.0.1', PORT)
20.times { server.send(:tick); sleep 0.005 }
client3.write({ jsonrpc: "2.0", id: 11, method: "prompts/list" }.to_json + "\n")
client3.flush
line7 = pump(server, client3)
check("server still accepts real clients after errors",
      line7 && JSON.parse(line7)["id"] == 11, line7.inspect)
client3.close

server.stop

puts "\n#{$failures.zero? ? 'ALL TESTS PASSED' : "#{$failures} FAILURE(S)"}"
exit($failures.zero? ? 0 : 1)
