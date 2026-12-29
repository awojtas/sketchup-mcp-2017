require 'sketchup'
require 'json'
require 'socket'
require 'fileutils'
require 'timeout'
require 'logger'
require 'tmpdir'
require 'stringio'

puts "MCP Extension loading..."

module SU_MCP
  # JSON-RPC 2.0 error codes (canonical + custom -320xx range)
  ERR_PARSE         = -32700
  ERR_INVALID_REQ   = -32600
  ERR_METHOD        = -32601
  ERR_INVALID_PARAM = -32602
  ERR_INTERNAL      = -32603
  ERR_TRANSPORT     = -32000
  ERR_TIMEOUT       = -32001
  ERR_RUBY_EXC      = -32002
  ERR_BUSY          = -32003  # refused, not run: an earlier call is still running
  ERR_MODEL_CHANGED = -32004  # refused, not run: another model is active than the caller expects

  # Names each open model for the life of this SketchUp process, so a call
  # can be refused when focus has moved to another model's window (#147).
  #
  # Model#guid would survive a restart, but it isn't confirmed to hold through
  # edits on 2017, and a pin that broke on every edit would refuse everything.
  # The Model object is the same across calls, edits and Save As, and
  # new_model keeps it too; each window has its own. Holding each model keeps
  # its object_id from being reused, and the process nonce stops a restarted
  # SketchUp's keys matching an old pin.
  module ModelKeys
    NONCE = "#{Process.pid}.#{Time.now.to_i}" unless defined?(NONCE)
    @models ||= {}

    def self.key_for(model)
      @models[model.object_id] ||= model
      "#{NONCE}-#{model.object_id}"
    end

    def self.find(key)
      nonce, _sep, id = key.to_s.rpartition("-")
      nonce == NONCE ? @models[id.to_i] : nil
    end
  end

  # Log levels
  LOG_DEBUG = 0
  LOG_INFO  = 1
  LOG_WARN  = 2
  LOG_ERROR = 3
  LOG_NAMES = { LOG_DEBUG => "DEBUG", LOG_INFO => "INFO", LOG_WARN => "WARN", LOG_ERROR => "ERROR" }

  class Server
    DEFAULT_PORT          = 9876
    DEFAULT_TIMEOUT       = 60      # seconds, per request
    DEFAULT_EVAL_TIMEOUT  = 30      # seconds, per eval_ruby call
    POLL_INTERVAL         = 0.05    # seconds between select() polls
    READ_CHUNK            = 16384   # bytes per non-blocking read
    MAX_REQUEST_BYTES     = 8 * 1024 * 1024  # 8 MB hard cap

    VERSION = "2.0.0"

    # Must equal PROTOCOL in src/sketchup_mcp/server.py, which refuses to run
    # tools against an extension reporting another. Raise both whenever a
    # tool's name, arguments, units or result change.
    PROTOCOL = 23

    # Stated once and referenced from tool descriptions. Lengths crossing the
    # tool boundary are centimetres; SketchUp's own internal unit is inches,
    # which is what raw Ruby in eval_ruby returns.
    UNITS_NOTE = "Lengths at the tool boundary are centimetres unless a tool " \
                 "says otherwise. SketchUp internally uses inches, so raw Ruby " \
                 "in eval_ruby returns inches."

    def initialize(port: nil)
      @port        = (port || ENV['SKETCHUP_MCP_PORT'] || DEFAULT_PORT).to_i
      @server      = nil
      @running     = false
      @timer_id    = nil
      @clients     = []   # array of {sock:, buffer:, id: }
      @waiting     = []   # clients accepted while a call is running; see answer_busy
      @next_cid    = 1
      @in_tick     = false
      @busy        = nil  # {tool:, started:, limit:} of the request being handled
      @log_level   = parse_log_level(ENV['SKETCHUP_MCP_LOG_LEVEL'] || 'INFO')
      # SketchUp's Ruby Console exposes no read API -- Sketchup::Console has no
      # :text, :history or :to_a -- so console output cannot be retrieved
      # programmatically, only copied out of the window by hand. Mirroring to a
      # file by default makes the log available to whoever is debugging.
      # Set SKETCHUP_MCP_LOG_FILE=none to disable.
      @log_to_file = ENV['SKETCHUP_MCP_LOG_FILE'] || File.join(Dir.tmpdir, 'sketchup_mcp.log')
      @log_to_file = nil if @log_to_file.to_s.downcase == 'none'
      @verbose_console = ENV['SKETCHUP_MCP_VERBOSE_CONSOLE'] == '1'
      @request_timeout  = (ENV['SKETCHUP_MCP_TIMEOUT']      || DEFAULT_TIMEOUT).to_i
      @eval_timeout     = (ENV['SKETCHUP_MCP_EVAL_TIMEOUT'] || DEFAULT_EVAL_TIMEOUT).to_i
    end

    # Bring up the Ruby Console. Called from start, not from the constructor:
    # the extension is constructed when SketchUp loads it at launch, so showing
    # the console here popped an empty window on every startup.
    def show_console
      begin
        SKETCHUP_CONSOLE.show
      rescue StandardError
        begin
          Sketchup.send_action("showRubyPanel:")
        rescue StandardError
          UI.start_timer(0) { SKETCHUP_CONSOLE.show rescue nil }
        end
      end
    end

    def parse_log_level(str)
      case str.to_s.upcase
      when 'DEBUG' then LOG_DEBUG
      when 'INFO'  then LOG_INFO
      when 'WARN'  then LOG_WARN
      when 'ERROR' then LOG_ERROR
      else LOG_INFO
      end
    end

    # Leveled logger. INFO and above go to the Ruby Console; DEBUG needs
    # @verbose_console. Lifecycle messages (server starting, listening,
    # stopping) are INFO, and the console line is the only feedback the menu
    # items give -- with the threshold at WARN, Start Server appeared to do
    # nothing at all. Per-request chatter is DEBUG, so this stays quiet in
    # normal use. Always appends to file if @log_to_file set.
    # Dual signature:
    #   log(level_int, msg_string)  — preferred
    #   log(msg_string)             — legacy, treated as DEBUG
    def log(level_or_msg, msg = nil)
      if msg.nil?
        level = LOG_DEBUG
        text = level_or_msg.to_s
      else
        level = level_or_msg
        text = msg.to_s
      end
      return if level < @log_level
      line = "[#{Time.now.strftime('%H:%M:%S')}] MCP #{LOG_NAMES[level]}: #{text}"
      if @verbose_console || level >= LOG_INFO
        begin
          SKETCHUP_CONSOLE.write(line + "\n")
        rescue
          puts line
        end
      end
      if @log_to_file
        begin
          File.open(@log_to_file, 'a') { |f| f.puts line }
        rescue
          # best effort
        end
      end
    end

    def debug(m); log(LOG_DEBUG, m); end
    def info(m);  log(LOG_INFO, m);  end
    def warn(m);  log(LOG_WARN, m);  end
    def error(m); log(LOG_ERROR, m); end

    def start
      return if @running

      # Starting the server is a deliberate action, so surfacing the console
      # here is helpful rather than intrusive -- it is where the logging goes.
      show_console

      begin
        info "Starting server v#{VERSION} on localhost:#{@port}"
        @server = TCPServer.new('127.0.0.1', @port)
        @running = true

        @timer_id = UI.start_timer(POLL_INTERVAL, true) { tick }
        info "Server listening on port #{@port} (timeout=#{@request_timeout}s, eval_timeout=#{@eval_timeout}s, log_level=#{LOG_NAMES[@log_level]})"
        if @in_tick
          warn "Still inside #{busy_description}: requests are answered as busy " \
               "until it returns. If it never does, quit SketchUp to recover."
        end
      rescue StandardError => e
        error "Startup failed: #{e.message}"
        error e.backtrace.first(5).join("\n")
        stop
      end
    end

    def stop
      info "Stopping server"
      @running = false

      UI.stop_timer(@timer_id) if @timer_id
      @timer_id = nil

      (@clients + @waiting).each do |c|
        begin c[:sock].close rescue nil end
      end
      # Replaced, not cleared: a call stuck in native code may still be
      # iterating the old list in an outer tick.
      @clients = []
      @waiting = []

      @server.close rescue nil
      @server = nil
      info "Server stopped"
    end

    # Single tick of the UI timer: accept new connections, drain existing ones.
    #
    # Guarded against re-entry. SketchUp keeps firing UI timers while a previous
    # callback is still inside a blocking native call, so a long-running
    # model.export re-enters tick from underneath itself. Observed on Make 2017
    # during an STL export, which blocks for minutes:
    #
    #   main.rb:in `tick'          <- fired again
    #   main.rb:in `block in start'
    #   main.rb:in `export'
    #   main.rb:in `perform_export' <- still blocked in the first call
    #
    # Running it again would mutate @clients from two stack frames at once, and
    # a client could be serviced or dropped while an outer frame still holds
    # it. So a nested tick only answers clients that connected since; see
    # answer_busy.
    def tick
      return unless @running
      return answer_busy if @in_tick

      @in_tick = true
      begin
        accept_new_connections
        service_clients
      ensure
        @in_tick = false
        # Clients that connected while the call ran join the normal loop.
        @clients.concat(@waiting)
        @waiting = []
      end
    rescue StandardError => e
      error "tick error: #{e.message}"
      error e.backtrace.first(5).join("\n")
    end

    # A nested tick: the outer one is still inside a call. A native call that
    # never returns (OBJ export on Make, a modal dialog from eval_ruby) can't be
    # interrupted by Timeout or unwound by Stop/Start, and used to leave every
    # client unanswered until SketchUp was quit. The client reconnects after a
    # read timeout, so answer connections made since, from their own list,
    # with an error naming the call -- without dispatching anything.
    def answer_busy
      report_stuck
      accept_new_connections(@waiting)
      service_clients(@waiting, true)
    end

    def busy_description
      return "an earlier request" unless @busy
      "#{@busy[:tool] || 'a request'}, started #{(Time.now - @busy[:started]).round} s ago"
    end

    # Once per call, so the log shows a call stuck past its limit, and that
    # timer ticks still fire while it is.
    def report_stuck
      return unless @busy && !@busy[:reported]
      return if Time.now - @busy[:started] < @busy[:limit]
      @busy[:reported] = true
      warn "Still inside #{busy_description}, past its #{@busy[:limit]} s limit. " \
           "A native SketchUp call can't be interrupted; new requests are " \
           "refused until it returns. If it never does, quit SketchUp."
    end

    def refuse_busy(sock, request)
      req_id = request.is_a?(Hash) ? request["id"] : nil
      warn "Refused #{tool_call(request)[0] || 'request'}: still inside #{busy_description}"
      send_error(sock, req_id, ERR_BUSY,
                 "SketchUp is still busy with #{busy_description}, so this " \
                 "request was not run. A call stuck in SketchUp's native code " \
                 "can't be interrupted: if it never finishes, quit SketchUp to recover.",
                 data: { busy_tool: @busy && @busy[:tool] })
    end

    def accept_new_connections(into = @clients)
      loop do
        ready = IO.select([@server], nil, nil, 0)
        break unless ready
        begin
          sock = @server.accept_nonblock
          cid = @next_cid
          @next_cid += 1
          into << { sock: sock, buffer: "".force_encoding(Encoding::BINARY), id: cid }
          # Lifecycle, not per-request chatter: this is how a user confirms the
          # two halves have actually found each other.
          info "Client ##{cid} connected"
        rescue IO::WaitReadable, Errno::EAGAIN
          break
        end
      end
    end

    def service_clients(clients = @clients, busy = false)
      clients.reject! do |c|
        begin
          drain_client(c, busy)
          false  # keep
        rescue EOFError, Errno::ECONNRESET, Errno::EPIPE
          info "Client ##{c[:id]} disconnected"
          begin c[:sock].close rescue nil end
          true   # drop
        rescue StandardError => e
          # The stuck call's own time limit firing in a nested tick is not
          # this client's fault; let tick report it.
          raise if busy && e.is_a?(Timeout::Error)
          error "Client ##{c[:id]} error: #{e.message}"
          begin c[:sock].close rescue nil end
          true
        end
      end
    end

    # Read any pending bytes on the client socket, try to parse as many
    # JSON messages as possible, dispatch each one, and write responses.
    # Supports two framing modes:
    #   1. Concatenated JSON (accumulate buffer, try parse, on success consume prefix)
    #   2. Newline-delimited JSON (back-compat with v0.1.x clients)
    def drain_client(client, busy = false)
      sock = client[:sock]

      loop do
        begin
          chunk = sock.read_nonblock(READ_CHUNK)
          if chunk.nil? || chunk.empty?
            raise EOFError
          end
          client[:buffer] << chunk
        rescue IO::WaitReadable, Errno::EAGAIN
          break  # no more data for now
        end

        if client[:buffer].bytesize > MAX_REQUEST_BYTES
          send_error(sock, nil, ERR_INVALID_REQ, "Request exceeds #{MAX_REQUEST_BYTES} bytes")
          client[:buffer].clear
          raise EOFError
        end
      end

      # Extract and dispatch all complete messages in buffer
      loop do
        break if client[:buffer].empty?
        request, consumed = try_parse_json_prefix(client[:buffer])

        unless request
          # try_parse_json_prefix reports "invalid" and "incomplete" the same
          # way, so garbage at the head of the buffer would otherwise sit there
          # forever: every later request is appended behind it and nothing
          # parses again until the size cap trips and the client is dropped.
          # If the buffer cannot possibly become valid JSON, say so and reset.
          if unparseable_prefix?(client[:buffer])
            warn "Discarding unparseable input from client ##{client[:id]}"
            send_error(sock, nil, ERR_PARSE, "Parse error")
            client[:buffer] = "".force_encoding(Encoding::BINARY)
            next
          end
          break  # genuinely incomplete -- wait for more bytes
        end

        client[:buffer] = client[:buffer].byteslice(consumed, client[:buffer].bytesize - consumed) || "".force_encoding(Encoding::BINARY)
        busy ? refuse_busy(sock, request) : handle_and_respond(sock, request)
      end
    end

    # A JSON-RPC message must begin with { or [. Anything else at the head of
    # the buffer can never become valid, however many more bytes arrive.
    def unparseable_prefix?(buffer)
      text = buffer.dup.force_encoding('UTF-8')
      text.lstrip!
      return false if text.nil? || text.empty?

      first = text[0]
      first != '{' && first != '['
    end

    # Try to parse a JSON object from the start of +buffer+.
    # Returns [parsed_hash, bytes_consumed] or [nil, 0] if incomplete/invalid.
    # Tolerates trailing whitespace/newlines between messages.
    def try_parse_json_prefix(buffer)
      text = buffer.dup.force_encoding('UTF-8')
      text.lstrip!
      return [nil, 0] if text.empty?

      # Fast path: newline-delimited
      if idx = text.index("\n")
        line = text[0..idx].strip
        if !line.empty?
          begin
            parsed = JSON.parse(line)
            consumed = buffer.bytesize - (text.bytesize - (idx + 1))
            return [parsed, consumed]
          rescue JSON::ParserError
            # fall through to incremental parse
          end
        end
      end

      # Slow path: incremental object parse
      depth = 0
      in_string = false
      escape = false
      text.each_char.with_index do |ch, i|
        if in_string
          if escape
            escape = false
          elsif ch == '\\'
            escape = true
          elsif ch == '"'
            in_string = false
          end
          next
        end
        case ch
        when '"' then in_string = true
        when '{' then depth += 1
        when '}' then
          depth -= 1
          if depth == 0
            candidate = text[0..i]
            begin
              parsed = JSON.parse(candidate)
              consumed = buffer.bytesize - (text.bytesize - (i + 1))
              return [parsed, consumed]
            rescue JSON::ParserError
              return [nil, 0]  # malformed — wait for more or treat as framing error
            end
          end
        end
      end
      [nil, 0]
    end

    def handle_and_respond(sock, request)
      req_id = request.is_a?(Hash) ? request["id"] : nil
      limit = @request_timeout
      begin
        limit = time_limit(request)
        @busy = { tool: tool_call(request)[0], started: Time.now, limit: limit }
        response = Timeout::timeout(limit) { handle_jsonrpc_request(request) }
        send_response(sock, response)
      rescue Timeout::Error
        warn "Request timeout (>#{limit}s)"
        send_error(sock, req_id, ERR_TIMEOUT, "Request timed out after #{limit}s")
      rescue StandardError => e
        error "Handler error: #{e.class}: #{e.message}"
        error e.backtrace.first(5).join("\n")
        send_error(sock, req_id, ERR_INTERNAL, e.message, backtrace: e.backtrace.first(5))
      ensure
        @busy = nil
      end
    end

    # [tool name, arguments] of a request in either format.
    def tool_call(request)
      return [nil, {}] unless request.is_a?(Hash)

      if request["command"]
        name, args = request["command"], request["parameters"]
      elsif request["params"].is_a?(Hash)
        name, args = request["params"]["name"], request["params"]["arguments"]
      end
      [name, args.is_a?(Hash) ? args : {}]
    end

    # eval_ruby and run_script take a time limit of their own, and the
    # request's would otherwise cut a longer one short at 60 s.
    def time_limit(request)
      name, args = tool_call(request)
      own = case name
            when "eval_ruby"
              t = args["timeout"] || @eval_timeout
              t + 5 if t.is_a?(Numeric)
            when "run_script" then run_time_limit(args)
            end
      own.is_a?(Numeric) && own > @request_timeout ? own : @request_timeout
    end

    def send_response(sock, response)
      body = response.to_json + "\n"
      sock.write(body)
      sock.flush
      debug "Sent #{body.bytesize} byte response"
    end

    def send_error(sock, id, code, message, data: nil, backtrace: nil)
      payload = {
        jsonrpc: "2.0",
        error: { code: code, message: message }.tap { |h|
          extra = {}
          extra[:backtrace] = backtrace if backtrace
          extra.merge!(data) if data.is_a?(Hash)
          h[:data] = extra unless extra.empty?
        },
        id: id
      }
      begin
        sock.write(payload.to_json + "\n")
        sock.flush
      rescue StandardError => e
        error "Failed to send error response: #{e.message}"
      end
    end

    private

    def handle_jsonrpc_request(request)
      log "Handling JSONRPC request: #{request.inspect}"
      
      # Handle direct command format (for backward compatibility)
      if request["command"]
        tool_request = {
          "method" => "tools/call",
          "params" => {
            "name" => request["command"],
            "arguments" => request["parameters"]
          },
          "jsonrpc" => request["jsonrpc"] || "2.0",
          "id" => request["id"]
        }
        log "Converting to tool request: #{tool_request.inspect}"
        return handle_tool_call(tool_request)
      end

      # Handle jsonrpc format
      case request["method"]
      when "tools/call"
        handle_tool_call(request)
      when "resources/list"
        {
          jsonrpc: request["jsonrpc"] || "2.0",
          result: { 
            resources: list_resources,
            success: true
          },
          id: request["id"]
        }
      when "prompts/list"
        {
          jsonrpc: request["jsonrpc"] || "2.0",
          result: { 
            prompts: [],
            success: true
          },
          id: request["id"]
        }
      else
        {
          jsonrpc: request["jsonrpc"] || "2.0",
          error: { 
            code: -32601, 
            message: "Method not found",
            data: { success: false }
          },
          id: request["id"]
        }
      end
    end

    def list_resources
      model = Sketchup.active_model
      return [] unless model
      
      model.entities.map do |entity|
        {
          id: entity.entityID,
          type: entity.typename.downcase
        }
      end
    end

    # Compact, bounded argument preview for the one-line call log. eval_ruby
    # payloads and geometry arrays get large, so this is a preview and not a
    # record -- the full request is still logged at DEBUG.
    def summarise_args(args)
      return "" unless args.is_a?(Hash) && !args.empty?

      text = args.map { |k, v| "#{k}=#{v.inspect}" }.join(" ")
      text = text[0, 100] + "..." if text.length > 100
      " (#{text})"
    end

    # The client pins key; guid, title and path are for people to read.
    def model_identity(model)
      return nil unless model
      path = (model.path.to_s rescue "")
      {
        key: ModelKeys.key_for(model),
        guid: (model.guid rescue nil),
        title: (model.title rescue nil),
        path: path.empty? ? nil : path
      }
    end

    def describe_model(model)
      title = (model.title.to_s rescue "")
      path = (model.path.to_s rescue "")
      name = title.empty? ? "an untitled model" : "\"#{title}\""
      path.empty? ? name : "#{name} (#{path})"
    end

    # nil when the active model is the one expected, else why the call is
    # refused. On Windows the active model follows whichever window has focus.
    def model_mismatch(expected)
      active = Sketchup.active_model
      return nil if active && ModelKeys.key_for(active) == expected

      pinned = ModelKeys.find(expected)
      was = pinned ? describe_model(pinned) : "the model this session was working on"
      now = active ? describe_model(active) : "no model"
      "The active model is now #{now}, not #{was}, so nothing was run or changed. " \
        "SketchUp acts on whichever model's window has focus. Ask the user to bring " \
        "#{was} back to the front, or, only once they say they want to work on " \
        "#{now} instead, call use_active_model."
    end

    def handle_tool_call(request)
      log "Handling tool call: #{request.inspect}"
      tool_name = request["params"]["name"]
      args = request["params"]["arguments"]
      # Checked before anything runs. Taken out of args so neither the log
      # line nor the tools' own unknown-parameter checks see it.
      expected = args.is_a?(Hash) ? args.delete("expect_model") : nil

      # One line per tool call at INFO, so the console shows what the agent is
      # doing without turning on DEBUG. Logged on entry rather than completion
      # on purpose: when a call hangs -- SketchUp's own STL exporter blocks the
      # UI thread indefinitely -- the last line in the console names the call
      # that did it.
      # Log the name the caller used. boolean_operation is exposed as solid_op,
      # so logging the internal name made the log ungreppable by tool name.
      public_name = (tool_name == "boolean_operation") ? "solid_op" : tool_name
      info "tool: #{public_name}#{summarise_args(args)}"
      aborted_before = @outer_aborted

      if expected
        refusal = model_mismatch(expected)
        if refusal
          warn "Refused #{public_name}: #{refusal}"
          return {
            jsonrpc: request["jsonrpc"] || "2.0",
            error: {
              code: ERR_MODEL_CHANGED,
              message: refusal,
              data: { success: false, model: model_identity(Sketchup.active_model) }
            },
            id: request["id"]
          }
        end
      end

      begin
        result = case tool_name
        when "create_component"
          create_component(args)
        when "delete_component"
          delete_component(args)
        when "transform_component"
          transform_component(args)
        when "get_selection"
          get_selection
        when "export", "export_scene"
          export_scene(args)
        when "set_material"
          set_material(args)
        when "boolean_operation"
          boolean_operation(args)
        when "cut_pocket"
          cut_pocket(args)
        when "cut_groove"
          cut_groove(args)
        when "cut_rebate"
          cut_rebate(args)
        when "cut_hole"
          cut_hole(args)
        when "chamfer_edges"
          chamfer_edges(args)
        when "fillet_edges"
          fillet_edges(args)
        when "create_mortise_tenon"
          create_mortise_tenon(args)
        when "create_dovetail"
          create_dovetail(args)
        when "create_finger_joint"
          create_finger_joint(args)
        when "create_dowel_joint"
          create_dowel_joint(args)
        when "create_text"
          create_text(args)
        when "create_components"
          create_components(args)
        when "array_copy"
          array_copy(args)
        when "place_instance"
          place_instance(args)
        when "add_reference_image"
          add_reference_image(args)
        when "set_layer_visibility"
          set_layer_visibility(args)
        when "check_model"
          check_model(args)
        when "eval_ruby"
          eval_ruby(args)
        when "run_script"
          run_script(args)
        when "batch"
          batch(args)
        when "undo_last"
          undo_last(args)
        when "measure"
          measure(args)
        when "snapshot"
          snapshot(args)
        when "list_definitions"
          list_definitions(args)
        when "list_instances"
          list_instances(args)
        when "cut_list"
          cut_list(args)
        when "compare_skp"
          compare_skp(args)
        when "new_model"
          new_model(args)
        when "stop_timers"
          stop_timers(args)
        when "select"
          select_entities(args)
        when "units_info"
          units_info(args)
        when "transaction"
          transaction(args)
        when "ping"
          {
            success: true,
            result: {
              pong: true,
              version: VERSION,
              protocol: PROTOCOL,
              time: Time.now.to_f,
              sketchup: {
                version:        (Sketchup.version rescue nil),
                version_number: (Sketchup.version_number rescue nil),
                # is_pro? reports current entitlement, not edition: a fresh Make
                # install runs a 30-day Pro trial and reports true. Treat it as
                # "are Pro features available right now", nothing more.
                is_pro:         (Sketchup.is_pro? rescue nil),
                locale:         (Sketchup.get_locale rescue nil)
              },
              # Version-gated APIs, reported up front so callers can check
              # rather than discovering absence via NoMethodError mid-operation.
              capabilities: {
                solid_tools:         solid_tools_available?,
                active_section_plane: (Sketchup::Model.instance_methods.include?(:active_section_plane) rescue false),
                section_planes:       (Sketchup::Entities.instance_methods.include?(:add_section_plane) rescue false)
              },
              units: UNITS_NOTE,
              model: model_identity(Sketchup.active_model)
            }
          }
        else
          raise "Unknown tool: #{tool_name}"
        end

        debug "Tool call result: #{result.inspect[0, 500]}"
        if result[:success]
          # Serialize payload appropriately:
          # - Hash payloads (e.g. new eval_ruby) → JSON text
          # - Scalars → to_s
          # Newer handlers put their payload under :result. The original ones
          # return it as extra keys alongside :success -- get_selection gives
          # { success: true, entities: [...] }, for instance. Reading only
          # :result turned those into the bare string "Success" and threw the
          # data away, which is upstream issue #15: "get_selection is only
          # returning a generic Success message without any selection data".
          payload = result[:result]
          if payload.nil?
            extras = result.reject { |k, _v| k == :success }
            payload = extras.empty? ? nil : extras
          end

          payload_text = case payload
                        when nil  then "Success"
                        when Hash, Array then payload.to_json
                        else payload.to_s
                        end
          response = {
            jsonrpc: request["jsonrpc"] || "2.0",
            result: {
              content: [{ type: "text", text: payload_text }],
              isError: false,
              success: true,
              resourceId: result[:id],
              structured: payload.is_a?(Hash) ? payload : nil,
              model: model_identity(Sketchup.active_model)
              # Hash#compact is Ruby 2.4+; SketchUp 2017 has 2.2.4. reject is
              # equivalent and works everywhere. This line ran on every
              # successful tool call, so getting it wrong broke all of them.
            }.reject { |_k, v| v.nil? },
            id: request["id"]
          }
          debug "Sending success response (#{payload_text.bytesize} bytes)"
          response
        else
          response = {
            jsonrpc: request["jsonrpc"] || "2.0",
            error: {
              code: ERR_INTERNAL,
              message: result[:error] || "Operation failed",
              data: { success: false }
            },
            id: request["id"]
          }
          debug "Sending error response (operation-failed)"
          response
        end
      rescue StandardError => e
        error "Tool call error: #{e.class}: #{e.message}"
        message = e.message
        if @outer_aborted && !aborted_before && !message.include?(OUTER_ABORTED)
          message = "#{message} That #{OUTER_ABORTED}, so everything since it started was undone."
        end
        response = {
          jsonrpc: request["jsonrpc"] || "2.0",
          error: {
            code: ERR_RUBY_EXC,
            message: message,
            data: { success: false, backtrace: e.backtrace.first(5) }
          },
          id: request["id"]
        }
        log "Sending error response: #{response.inspect}"
        response
      end
    end

    # ──────────────────────────────────────────────────────────────────
    # Model checks
    # ──────────────────────────────────────────────────────────────────
    #
    # Coplanar overlapping faces are the one worth having a tool for. Two
    # faces on the same plane covering the same area give the depth buffer a
    # tie to break, so which one draws changes as the camera moves: the
    # surface flickers between its own colour and whatever is behind it.
    #
    # SketchUp merges coplanar faces automatically WITHIN one context, which
    # is why this almost always happens ACROSS a container boundary -- a wall
    # panel inside a group, and a rectangle drawn later as loose geometry on
    # top of it. Nothing in the UI flags it, and the model measures perfectly
    # well, so it is only visible as a rendering artifact.
    #
    # The overlap test samples points rather than intersecting polygons
    # exactly: points are taken across the region where the two faces' bounds
    # meet, and a point lying inside BOTH faces proves the same area is
    # covered twice. That can miss a very thin sliver of overlap, so a clean
    # result is good evidence rather than a proof.

    # World-space plane, canonicalised so a plane and its flip share a key.
    def canonical_plane(normal, point)
      n = [normal.x, normal.y, normal.z]
      # Fix the sign from the first component that is clearly non-zero, so an
      # inward- and outward-facing pair of the same plane compare equal.
      lead = n.index { |v| v.abs > 1e-9 }
      return nil unless lead
      n = n.map { |v| -v } if n[lead] < 0
      d = -(n[0] * point.x + n[1] * point.y + n[2] * point.z)
      [n, d]
    end

    # Two axes spanning the plane, for laying out sample points on it.
    def plane_basis(normal)
      helper = if normal.z.abs <= normal.x.abs && normal.z.abs <= normal.y.abs
                 Geom::Vector3d.new(0, 0, 1)
               else
                 Geom::Vector3d.new(1, 0, 0)
               end
      u = normal.cross(helper)
      u.normalize!
      v = normal.cross(u)
      v.normalize!
      [u, v]
    end

    # Is this container a glue-to component?
    #
    # Glue-to components are MEANT to lie exactly on the face they are stuck
    # to -- that is the entire mechanism, and a cutting one also punches the
    # opening through it. SketchUp enforces it: move one off its plane and the
    # next validity check snaps it back, reporting "Glued CGroup not on or
    # parallel to glue plane". So a glue-to component flush against its host
    # is correct modelling, and reporting it as a coplanar fault is wrong --
    # worse, acting on that report breaks a working window or door.
    def glue_to_container?(entity)
      definition = (entity.definition rescue nil)
      return false unless definition
      behavior = (definition.behavior rescue nil)
      return false unless behavior
      (behavior.is2d? rescue false) ? true : false
    end

    # A glue-to component is constrained to the plane of the face it is stuck
    # to, and its own local Z is that plane's normal -- verified against two
    # glued windows and a door, whose local Z matched their host wall normal
    # exactly. Move one off that plane and SketchUp's validity check reports
    # "Glued CGroup not on or parallel to glue plane" and snaps it back. The
    # move applies, measures as applied, and then quietly disappears at the
    # next check: the worst failure shape this project has.
    #
    # So verify after the fact and roll back, rather than let a caller believe
    # a move landed. Refused rather than forbidden -- pass unglue to do it
    # anyway. Note that permission does not make it stick; SketchUp still
    # enforces the constraint. Only clearing the component's glue behaviour
    # does, which affects every instance sharing the definition.
    GLUE_PLANE_TOLERANCE = 1e-6   # inches

    # How far `after` has left the glue plane that `before` sat on, and whether
    # it has been tilted out of parallel with it. Either breaks the glue.
    def glue_plane_violation(before, after)
      normal = before.zaxis
      return nil if normal.length == 0
      normal.normalize!

      shifted = (after.origin - before.origin) % normal
      now = after.zaxis
      tilted = if now.length == 0
                 false
               else
                 now.normalize!
                 (1.0 - (now % normal).abs) > 1e-9
               end

      return nil if shifted.abs <= GLUE_PLANE_TOLERANCE && !tilted
      { :shifted_cm => (shifted * 2.54), :tilted => tilted }
    end

    def glue_refusal_message(entity, violation, what)
      detail = if violation[:tilted]
                 "tilts it out of parallel with that plane"
               else
                 "moves it #{violation[:shifted_cm].abs.round(4)} cm off that plane"
               end
      "Entity #{entity.entityID} is a glue-to component, stuck to the face it " \
      "sits on, and #{what} #{detail}. SketchUp's validity check will report " \
      "\"not on or parallel to glue plane\" and snap it back, so this would " \
      "look like it worked and then vanish on the next check. Move it within " \
      "the plane instead, or pass unglue true to do it anyway."
    end

    # Every face in the model with its world transform and container path.
    # `glued` marks faces sitting anywhere inside a glue-to component.
    # `solid` marks faces whose own container is a closed solid.
    def each_world_face(model)
      found = []
      walk = lambda do |entities, transform, path, glued, solid|
        entities.each do |e|
          if e.is_a?(Sketchup::Face)
            found << { :face => e, :transform => transform, :path => path,
                       :glued => glued, :solid => solid }
          elsif e.is_a?(Sketchup::Group)
            label = e.name.to_s.empty? ? "Group##{e.entityID}" : "#{e.name}##{e.entityID}"
            walk.call(e.entities, transform * e.transformation, path + [label],
                      glued || glue_to_container?(e), solid_container?(e))
          elsif e.is_a?(Sketchup::ComponentInstance)
            label = e.definition.name.to_s.empty? ? "Instance##{e.entityID}" : "#{e.definition.name}##{e.entityID}"
            walk.call(e.definition.entities, transform * e.transformation, path + [label],
                      glued || glue_to_container?(e), solid_container?(e))
          end
        end
      end
      walk.call(model.entities, Geom::Transformation.new, [], false, false)
      found
    end

    # Two parts that touch -- stacked posts, the mating faces of a finger
    # joint, a rail on a ledger -- put two faces on the same plane, back to
    # back. When both belong to closed solids, each face is buried against the
    # other solid, so neither can be seen and nothing flickers: that is
    # contact, not a fault. Facing the SAME way, the two solids lie on the same
    # side of the plane and share volume there, which is still reported. A
    # loose face is not enclosed and can still flicker either way.
    def solid_contact?(a, b)
      a[:solid] && b[:solid] && (a[:normal] % b[:normal]) < 0
    end

    # Do these two faces cover any of the same area? Sampled across the region
    # where their bounds meet, which is the only place an overlap can be.
    def faces_share_area?(a, b, normal, steps = 6)
      lo = (0..2).map { |i| [a[:box].min.to_a[i], b[:box].min.to_a[i]].max }
      hi = (0..2).map { |i| [a[:box].max.to_a[i], b[:box].max.to_a[i]].min }
      return false if (0..2).any? { |i| hi[i] - lo[i] < -1e-6 }

      u, v = plane_basis(normal)
      corners = []
      [lo[0], hi[0]].each { |x| [lo[1], hi[1]].each { |y| [lo[2], hi[2]].each { |z|
        corners << Geom::Point3d.new(x, y, z) } } }
      us = corners.map { |p| p.x * u.x + p.y * u.y + p.z * u.z }
      vs = corners.map { |p| p.x * v.x + p.y * v.y + p.z * v.z }

      # Anchor the sample grid on a point known to be on the plane.
      anchor = a[:point]
      au = anchor.x * u.x + anchor.y * u.y + anchor.z * u.z
      av = anchor.x * v.x + anchor.y * v.y + anchor.z * v.z

      inv_a = a[:transform].inverse
      inv_b = b[:transform].inverse
      inside = Sketchup::Face::PointInside

      (0..steps).each do |i|
        du = us.min + (us.max - us.min) * i / steps.to_f
        (0..steps).each do |j|
          dv = vs.min + (vs.max - vs.min) * j / steps.to_f
          p = anchor.offset(u, du - au).offset(v, dv - av)
          next unless a[:face].classify_point(p.transform(inv_a)) == inside
          return true if b[:face].classify_point(p.transform(inv_b)) == inside
        end
      end
      false
    end

    # Two solids can share volume with no coplanar face pair at all -- a tenon
    # 2 mm too long running into the far rail, two parts placed through each
    # other. It measures, renders and exports as if it were right.
    #
    # A pair shares volume when a stretch of one's edges lies strictly inside
    # the other, which catches an overrun however thin, or when a sample point
    # lies strictly inside both, which catches a part duplicated in place.
    # Contact is neither: a point on a surface is not inside, so an edge lying
    # along the other part's face, or parts meeting face to face, never count.
    SOLID_TOLERANCE = 1e-3            # inches, SketchUp's own
    SOLID_SAMPLES   = 4               # per axis, across the shared bounds
    SOLID_BUDGET    = 2_000_000       # edge-face and point-face tests
    # Skewed so a ray rarely runs along an edge; a ray that grazes one is
    # retried in the next direction.
    RAY_DIRECTIONS  = [[0.5773, 0.4143, 0.7035], [-0.3251, 0.8432, 0.4281],
                       [0.7071, -0.6124, 0.3536]]

    # Every closed group and component, however deep in assemblies, with its
    # world transform and bounds and the ids of the containers holding it.
    def solid_parts(model)
      parts = []
      walk = lambda do |entities, transform, ancestors|
        entities.each do |e|
          next unless e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)
          next if glue_to_container?(e)
          world = transform * e.transformation
          ents = container_entities(e)
          if solid_container?(e)
            faces = ents.grep(Sketchup::Face).map do |f|
              ring = f.outer_loop.vertices.map { |v| v.position.transform(world).to_a }
              rim = f.edges.map do |ed|
                [ed.start.position.transform(world).to_a, ed.end.position.transform(world).to_a]
              end
              n = newell_normal(ring)
              { face: f, normal: f.normal, origin: f.vertices[0].position,
                world_normal: n, world_d: vdot(n, ring[0]), world_edges: rim,
                min: (0..2).map { |k| rim.flatten(1).map { |c| c[k] }.min },
                max: (0..2).map { |k| rim.flatten(1).map { |c| c[k] }.max } }
            end
            edges = ents.grep(Sketchup::Edge).map { |ed| [ed.start.position, ed.end.position] }
            corners = edges.flatten.map { |pt| pt.transform(world).to_a }
            name = part_name(e)
            unless corners.empty?
              parts << { entity: e, label: (name.empty? ? "##{e.entityID}" : "#{name}##{e.entityID}"),
                         transform: world, inverse: world.inverse, ancestors: ancestors,
                         min: (0..2).map { |k| corners.map { |c| c[k] }.min },
                         max: (0..2).map { |k| corners.map { |c| c[k] }.max },
                         faces: faces, edges: edges }
            end
          end
          walk.call(ents, world, ancestors + [e.entityID])
        end
      end
      walk.call(model.entities, Geom::Transformation.new, [])
      parts
    end

    def vdot(a, b); a[0] * b[0] + a[1] * b[1] + a[2] * b[2]; end

    def vcross(a, b)
      [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]]
    end

    # From the world-space loop, so a scaled or mirrored part still gets the
    # true plane, as transforming the local normal would not.
    def newell_normal(ring)
      n = [0.0, 0.0, 0.0]
      ring.each_with_index do |p, i|
        q = ring[(i + 1) % ring.length]
        n[0] += (p[1] - q[1]) * (p[2] + q[2])
        n[1] += (p[2] - q[2]) * (p[0] + q[0])
        n[2] += (p[0] - q[0]) * (p[1] + q[1])
      end
      len = Math.sqrt(vdot(n, n))
      len > 0 ? n.map { |v| v / len } : n
    end

    # Where the line base + t * dir meets segment s..e, as values of t: none,
    # one, or both ends of a segment lying along the line.
    def line_meets_segment(base, dir, s, e)
      r = [e[0] - s[0], e[1] - s[1], e[2] - s[2]]
      w0 = [base[0] - s[0], base[1] - s[1], base[2] - s[2]]
      b = vdot(dir, r)
      c = vdot(r, r)
      d = vdot(dir, w0)
      f = vdot(r, w0)
      denom = c - b * b
      if denom.abs < 1e-12 * [c, 1.0].max
        off = w0.each_with_index.map { |v, k| v - dir[k] * d }
        return [] if Math.sqrt(vdot(off, off)) > SOLID_TOLERANCE
        return [-d, vdot(dir, r) - d]
      end
      t = (b * f - c * d) / denom
      w = (f - b * d) / denom
      return [] if w < -1e-9 || w > 1 + 1e-9
      on_line = [base[0] + dir[0] * t, base[1] + dir[1] * t, base[2] + dir[2] * t]
      on_seg = [s[0] + r[0] * w, s[1] + r[1] * w, s[2] + r[2] * w]
      gap = (0..2).map { |k| on_line[k] - on_seg[k] }
      Math.sqrt(vdot(gap, gap)) > SOLID_TOLERANCE ? [] : [t]
    end

    # World points where a face of `a` crosses a face of `b` through both
    # their interiors. Two closed surfaces cross only where the solids share
    # volume, and a divider pushed through a shelf at an angle shows up only
    # here: no edge of either lies inside the other, and the shared region is
    # too thin for the samples to land in. The crossing is cut where either
    # face's edges meet it, so each piece is wholly on both faces or not.
    def faces_crossing(a, b)
      inside = Sketchup::Face::PointInside
      found = []
      a[:faces].each do |fa|
        b[:faces].each do |fb|
          next if (0..2).any? { |k|
            fa[:max][k] < fb[:min][k] - SOLID_TOLERANCE || fb[:max][k] < fa[:min][k] - SOLID_TOLERANCE }
          u = vcross(fa[:world_normal], fb[:world_normal])
          uu = vdot(u, u)
          next if uu < 1e-12
          # The point on both planes nearest the origin, and the line's way.
          p1 = vcross(fb[:world_normal], u).map { |v| v * fa[:world_d] }
          p2 = vcross(u, fa[:world_normal]).map { |v| v * fb[:world_d] }
          base = (0..2).map { |k| (p1[k] + p2[k]) / uu }
          dir = u.map { |v| v / Math.sqrt(uu) }

          ts = (fa[:world_edges] + fb[:world_edges]).flat_map { |s, e| line_meets_segment(base, dir, s, e) }
          ts.sort.each_cons(2) do |t0, t1|
            next if t1 - t0 < SOLID_TOLERANCE
            m = Geom::Point3d.new(*(0..2).map { |k| base[k] + dir[k] * (t0 + t1) / 2 })
            next unless fa[:face].classify_point(m.transform(a[:inverse])) == inside &&
                        fb[:face].classify_point(m.transform(b[:inverse])) == inside
            found << Geom::Point3d.new(*(0..2).map { |k| base[k] + dir[k] * t0 })
            found << Geom::Point3d.new(*(0..2).map { |k| base[k] + dir[k] * t1 })
          end
        end
      end
      found
    end

    def signed_distance(face, point)
      o = face[:origin]
      n = face[:normal]
      (point.x - o.x) * n.x + (point.y - o.y) * n.y + (point.z - o.z) * n.z
    end

    def point_along(a, b, t)
      Geom::Point3d.new(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, a.z + (b.z - a.z) * t)
    end

    def touches_face?(face, point)
      c = face[:face].classify_point(point)
      c == Sketchup::Face::PointInside || c == Sketchup::Face::PointOnEdge ||
        c == Sketchup::Face::PointOnVertex
    end

    # Is a point, in the part's own coordinates, strictly inside it? Ray-cast
    # parity against its faces; model.raytest hits any geometry, so it cannot
    # say which solid a point is in. nil when every ray grazed an edge.
    def inside_solid?(part, point)
      part[:faces].each do |f|
        d = signed_distance(f, point)
        next if d.abs > SOLID_TOLERANCE
        n = f[:normal]
        on_plane = Geom::Point3d.new(point.x - n.x * d, point.y - n.y * d, point.z - n.z * d)
        return false if touches_face?(f, on_plane)
      end

      RAY_DIRECTIONS.each do |dir|
        hits = 0
        clean = part[:faces].all? do |f|
          n = f[:normal]
          along = dir[0] * n.x + dir[1] * n.y + dir[2] * n.z
          next true if along.abs < 1e-9
          t = -signed_distance(f, point) / along
          next true if t <= 0
          hit = Geom::Point3d.new(point.x + dir[0] * t, point.y + dir[1] * t, point.z + dir[2] * t)
          c = f[:face].classify_point(hit)
          hits += 1 if c == Sketchup::Face::PointInside
          c != Sketchup::Face::PointOnEdge && c != Sketchup::Face::PointOnVertex
        end
        return hits.odd? if clean
      end
      nil
    end

    # The stretches of `a`'s edges that lie strictly inside `b`, as world end
    # points. Each edge is split wherever it meets `b`'s surface, so every
    # piece is wholly inside or wholly outside, and its midpoint says which.
    def edges_inside(a, b, lo, hi)
      to_b = b[:inverse] * a[:transform]
      found = []
      a[:edges].each do |s, e|
        ws = s.transform(a[:transform])
        we = e.transform(a[:transform])
        # An edge on the shared box's boundary can still run inside `b`.
        clear = (0..2).any? { |k|
          [ws.to_a[k], we.to_a[k]].max < lo[k] - SOLID_TOLERANCE ||
            [ws.to_a[k], we.to_a[k]].min > hi[k] + SOLID_TOLERANCE }
        next if clear

        p = s.transform(to_b)
        q = e.transform(to_b)
        cuts = [0.0, 1.0]
        b[:faces].each do |f|
          dp = signed_distance(f, p)
          dq = signed_distance(f, q)
          next unless (dp > SOLID_TOLERANCE && dq < -SOLID_TOLERANCE) ||
                      (dp < -SOLID_TOLERANCE && dq > SOLID_TOLERANCE)
          t = dp / (dp - dq)
          cuts << t if touches_face?(f, point_along(p, q, t))
        end
        cuts = cuts.sort
        cuts.each_cons(2) do |t0, t1|
          next if t1 - t0 < 1e-9
          next unless inside_solid?(b, point_along(p, q, (t0 + t1) / 2))
          found << point_along(ws, we, t0) << point_along(ws, we, t1)
        end
      end
      found
    end

    # Evidence that two parts share volume, in world inches: stretches of
    # either's edges inside the other, faces crossing, and sample points
    # inside both.
    def shared_volume(a, b, lo, hi)
      evidence = edges_inside(a, b, lo, hi) + edges_inside(b, a, lo, hi) + faces_crossing(a, b)

      n = SOLID_SAMPLES
      (0...n).each do |i|
        (0...n).each do |j|
          (0...n).each do |k|
            w = Geom::Point3d.new(lo[0] + (hi[0] - lo[0]) * (i + 0.5) / n,
                                  lo[1] + (hi[1] - lo[1]) * (j + 0.5) / n,
                                  lo[2] + (hi[2] - lo[2]) * (k + 0.5) / n)
            next unless inside_solid?(a, w.transform(a[:inverse]))
            evidence << w if inside_solid?(b, w.transform(b[:inverse]))
          end
        end
      end
      evidence
    end

    # Pairs of closed parts sharing volume. Swept along X so only parts whose
    # bounds overlap are ever compared.
    def interpenetrations(model)
      parts = solid_parts(model).sort_by { |p| p[:min][0] }
      pairs = []
      checked = 0
      skipped = 0
      spent = 0

      parts.each_with_index do |a, i|
        ((i + 1)...parts.length).each do |j|
          b = parts[j]
          break if b[:min][0] >= a[:max][0] - SOLID_TOLERANCE
          # Hardware set into a board lives inside it by design.
          next if a[:ancestors].include?(b[:entity].entityID) ||
                  b[:ancestors].include?(a[:entity].entityID)
          lo = (0..2).map { |k| [a[:min][k], b[:min][k]].max }
          hi = (0..2).map { |k| [a[:max][k], b[:max][k]].min }
          # Touching parts meet in a box with no thickness; that is contact.
          next if (0..2).any? { |k| hi[k] - lo[k] <= SOLID_TOLERANCE }

          # Splitting edges, crossing faces, then ray-casting the pieces and
          # the samples.
          cost = 5 * (a[:edges].length * b[:faces].length + b[:edges].length * a[:faces].length) +
                 8 * a[:faces].length * b[:faces].length +
                 SOLID_SAMPLES ** 3 * 4 * (a[:faces].length + b[:faces].length)
          # Over budget, a pair is skipped and counted, never passed as clean.
          if spent + cost > SOLID_BUDGET
            skipped += 1
            next
          end
          spent += cost
          checked += 1

          evidence = shared_volume(a, b, lo, hi)
          next if evidence.empty?
          min = (0..2).map { |k| evidence.map { |pt| pt.to_a[k] }.min }
          max = (0..2).map { |k| evidence.map { |pt| pt.to_a[k] }.max }
          pairs << {
            a: { id: a[:entity].entityID, name: a[:label] },
            b: { id: b[:entity].entityID, name: b[:label] },
            overlap_cm: { min: min.map { |v| (v * 2.54).round(3) },
                          max: max.map { |v| (v * 2.54).round(3) },
                          size: (0..2).map { |k| ((max[k] - min[k]) * 2.54).round(3) } }
          }
        end
      end

      { pairs: pairs, checked: checked, skipped: skipped }
    end

    def check_model(params)
      model = Sketchup.active_model
      raise "No active model" unless model

      reject_unknown_params!(params, %w[limit max_faces verbose], "check_model")
      limit = (params["limit"] || 50).to_i
      max_faces = (params["max_faces"] || 4000).to_i
      verbose = params["verbose"] == true

      entries = each_world_face(model)
      truncated_scan = entries.length > max_faces
      entries = entries[0, max_faces] if truncated_scan

      # Bucket by plane, so only faces that could possibly clash are compared.
      buckets = {}
      entries.each do |entry|
        face = entry[:face]
        verts = face.outer_loop.vertices
        next if verts.length < 3
        point = verts[0].position.transform(entry[:transform])
        normal = face.normal.transform(entry[:transform])
        next if normal.length == 0
        normal.normalize!
        plane = canonical_plane(normal, point)
        next unless plane

        key = [plane[0].map { |v| (v * 100).round }, (plane[1] * 100).round]
        entry[:point]  = point
        entry[:normal] = normal
        box = Geom::BoundingBox.new
        verts.each { |vv| box.add(vv.position.transform(entry[:transform])) }
        entry[:box]  = box
        entry[:area] = face.area * (2.54 ** 2)
        (buckets[key] ||= []) << entry
      end

      overlaps = []
      by_design = 0
      touching = 0
      buckets.each_value do |group|
        next if group.length < 2
        group.each_with_index do |a, i|
          ((i + 1)...group.length).each do |j|
            b = group[j]
            # Same container and sharing edges is normal; SketchUp would have
            # merged a genuine duplicate there, so only real area counts.
            next unless faces_share_area?(a, b, a[:normal])
            # Exactly one side inside a glue-to component is that component
            # sitting on its host face, which is how glue-to works. Two glued
            # components overlapping EACH OTHER is still a fault, so only the
            # mixed case is excused.
            if a[:glued] != b[:glued]
              by_design += 1
              next
            end
            if solid_contact?(a, b)
              touching += 1
              next
            end
            overlaps << {
              a: { id: a[:face].entityID, container: a[:path],
                   area_cm2: a[:area].round(2), glued: a[:glued],
                   material: (a[:face].material ? a[:face].material.name : nil) },
              b: { id: b[:face].entityID, container: b[:path],
                   area_cm2: b[:area].round(2), glued: b[:glued],
                   material: (b[:face].material ? b[:face].material.name : nil) },
              plane_cm: point_to_cm(a[:point]),
              normal: [a[:normal].x.round(3), a[:normal].y.round(3), a[:normal].z.round(3)]
            }
          end
        end
      end

      # Groups that look like solids but are not close up: the other thing
      # that quietly breaks volume, boolean ops and export.
      open_shells = []
      model.entities.each do |e|
        next unless e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)
        next if (e.manifold? rescue true)
        ents = e.is_a?(Sketchup::Group) ? e.entities : e.definition.entities
        next if closed_shell?(ents.grep(Sketchup::Face))
        faces = ents.grep(Sketchup::Face).length
        next if faces < 4   # a single face or two is deliberate, not a broken solid
        # Flat by construction -- a pane, a decal, a cut-out outline. It was
        # never going to be a solid, so calling it a broken one is just noise.
        b = e.bounds
        next if [b.width, b.height, b.depth].any? { |d| d.abs < 1e-6 }
        open_shells << { id: e.entityID,
                         name: (e.respond_to?(:name) ? e.name : ""),
                         faces: faces,
                         bounds_cm: solid_stats(e)[:bounds_cm] }
      end

      coplanar = {
        count: overlaps.length,
        shown: [overlaps.length, limit].min,
        by_design_ignored: by_design,
        touching_ignored: touching,
        pairs: overlaps[0, limit]
      }
      shells = { count: open_shells.length, items: open_shells[0, limit] }

      # The notes run to a paragraph each, and the tool is meant to be run
      # after every change, so they come only with something to act on.
      if verbose || overlaps.any?
        coplanar.merge!(
          note: "Two faces on the same plane covering the same area. The " \
                "depth buffer has no way to order them, so the surface " \
                "flickers between them as the camera moves. Usually one is " \
                "loose geometry drawn on top of a face inside a group. Fix " \
                "by deleting whichever is redundant, or by moving the " \
                "stray face into the group so SketchUp can merge it. Do NOT " \
                "nudge one off the plane: that leaves two surfaces with a " \
                "gap between them, which still measures and exports wrongly.",
          by_design_note: "by_design_ignored counts pairs where exactly one " \
                "face sits inside a glue-to component -- a window or door " \
                "stuck to a wall. Those are MEANT to be coplanar with the " \
                "face they are glued to, and SketchUp snaps them back if " \
                "you move them, so they are not faults. A reported pair " \
                "carries glued on each side; where that is true, move the " \
                "component within its plane or delete it, never merge it " \
                "into its host.",
          touching_note: "touching_ignored counts back-to-back faces of two " \
                "closed solids -- parts in contact, like stacked posts or " \
                "the mating faces of a joint. Each face is buried against " \
                "the other solid, so nothing flickers. Solids that overlap " \
                "flush, facing the same way, are still reported. Parts that " \
                "share volume without a common face are under interpenetrations."
        )
      end
      if verbose || open_shells.any?
        shells[:note] = "Groups with several faces that do not close into a solid. " \
                        "They report no volume and cannot take part in solid " \
                        "operations or a clean export."
      end

      clashes = interpenetrations(model)
      penetrating = {
        count: clashes[:pairs].length,
        shown: [clashes[:pairs].length, limit].min,
        pairs_checked: clashes[:checked],
        pairs_skipped: clashes[:skipped],
        pairs: clashes[:pairs][0, limit]
      }
      if verbose || clashes[:pairs].any? || clashes[:skipped] > 0
        penetrating[:note] = "Closed parts, inside assemblies too, that share volume -- a "                              "tenon running past the bottom of its mortise into the next "                              "part, two parts placed through each other, a part "                              "duplicated in place. Parts that only touch are not "                              "reported. overlap_cm is the extent of the evidence found, "                              "an approximation of the shared region. Fix by shortening "                              "or moving the part that overruns; when one part should be "                              "cut by the other, cut the joint with the joinery tools "                              "instead. pairs_skipped counts overlapping pairs left "                              "unchecked when the work budget ran out; they are "                              "unknown, not clean."
      end

      {
        success: true,
        result: {
          faces_scanned: entries.length,
          scan_truncated: truncated_scan,
          coplanar_overlaps: coplanar,
          interpenetrations: penetrating,
          open_shells: shells
        }
      }
    end

    def repeat_instance(source)
      copy = source.parent.entities.add_instance(source.definition, source.transformation)
      copy.material = source.material
      copy.layer = source.layer
      copy
    end

    # Repeat an entity along a vector -- slats, pickets, balusters, shelves,
    # drawer runs.
    #
    # This is the one thing create_components cannot express: it repeats a
    # FINISHED entity, whatever that entity is. A board with a dovetail
    # already cut into it, a whole assembly, a component instance -- all
    # repeat as they are, where listing primitives out would mean rebuilding
    # the joinery on every one.
    #
    # A Group is copied with Group#copy. A ComponentInstance has no #copy, so
    # it is repeated by adding new instances of its definition, which keeps
    # every copy sharing it.
    def array_copy(params)
      model = Sketchup.active_model
      raise "No active model" unless model

      reject_unknown_params!(params, %w[id count offset unglue], "array_copy")
      source = resolve_solid(model, params["id"], "source")

      count = (params["count"] || 0).to_i
      if count < 2
        raise "count must be at least 2 -- it is the total number of items in " \
              "the finished array, including the original, so count 12 adds 11 copies"
      end

      offset = params["offset"]
      unless offset.is_a?(Array) && offset.length == 3
        raise "offset must be [dx, dy, dz] in cm -- the step from one item to the next"
      end
      step_cm = offset.map { |v| v.to_f }
      if step_cm.all? { |v| v.abs < 1e-6 }
        raise "offset is zero, so every copy would land on top of the original"
      end

      before = solid_stats(source)
      source_transform = source.transformation

      # Every copy is stepped by the same vector, so if the step leaves the
      # glue plane then all of them do. Checked before anything is created.
      if glue_to_container?(source) && !params["unglue"]
        stepped = Geom::Transformation.translation(
          Geom::Vector3d.new(step_cm[0] / 2.54, step_cm[1] / 2.54, step_cm[2] / 2.54)) *
          source_transform
        violation = glue_plane_violation(source_transform, stepped)
        raise glue_refusal_message(source, violation, "this offset") if violation
      end

      own = nil
      committed = false
      copies = []
      begin
        own = begin_operation(model, "MCP array_copy")

        (1...count).each do |i|
          copy = if source.is_a?(Sketchup::ComponentInstance)
                   repeat_instance(source)
                 else
                   source.copy
                 end
          raise "copy #{i} failed" unless copy && copy.valid?
          shift = Geom::Transformation.translation(
            Geom::Vector3d.new(step_cm[0] * i / 2.54,
                               step_cm[1] * i / 2.54,
                               step_cm[2] * i / 2.54))
          # Pre-multiply: the step is a world-space move, not a local one.
          copy.transformation = shift * source_transform
          copies << copy
        end

        # Each copy must sit exactly one step further along than the last.
        # Getting this wrong is how an array comes out at 2.54x its spacing,
        # or with the steps accumulating twice.
        stats = copies.each_with_index.map do |copy, idx|
          i = idx + 1
          after = solid_stats(copy)
          (0..2).each do |axis|
            want = before[:bounds_cm][:min][axis] + step_cm[axis] * i
            got  = after[:bounds_cm][:min][axis]
            if (got - want).abs > 0.01
              raise "copy #{i} landed at #{got.round(3)} cm on " \
                    "#{AXIS_NAMES[axis]} where #{want.round(3)} was expected, " \
                    "so the spacing is wrong. Nothing was created."
            end
          end
          if before[:manifold] && !after[:manifold]
            raise "copy #{i} is not a solid although the original is. " \
                  "Nothing was created."
          end
          after
        end

        model.commit_operation if own
        committed = true

        {
          success: true,
          result: {
            count: count,
            ids: [source.entityID] + copies.map { |c| c.entityID },
            added: copies.length,
            offset_cm: step_cm,
            source: before,
            copies: stats
          }
        }
      ensure
        fail_creation(model, own, "array_copy", copies) unless committed
      end
    end

    # Place one more instance of an existing definition -- a leg at each
    # corner of a frame, a handed part mirrored to the other side, a rail
    # turned 90 degrees. array_copy can only step along a vector.
    #
    # The instance's origin lands at position, the same point measure reports
    # as position_cm. The part is mirrored first, in its own axes, then rotated
    # about X, Y and Z in that order, about world axes through that origin.
    def place_instance(params)
      model = Sketchup.active_model
      raise "No active model" unless model

      reject_unknown_params!(params, %w[definition position rotation mirror name], "place_instance")

      key = params["definition"]
      unless key.is_a?(String) && !key.strip.empty?
        raise "definition must be the name or GUID of a component definition, " \
              "as list_definitions reports it, got #{key.inspect}"
      end
      definition = model.definitions[key]
      if definition.nil? || definition.group? || definition.image?
        raise "No component definition named '#{key}'. list_definitions shows " \
              "the names; a group's definition can't be placed -- make the part " \
              "with create_component's component flag instead."
      end

      pos = params["position"]
      unless pos.is_a?(Array) && pos.length == 3 && pos.all? { |v| v.is_a?(Numeric) && v.to_f.finite? }
        raise "position must be [x, y, z] in cm, got #{pos.inspect}"
      end
      rot = params["rotation"] || [0, 0, 0]
      unless rot.is_a?(Array) && rot.length == 3 && rot.all? { |v| v.is_a?(Numeric) && v.to_f.finite? }
        raise "rotation must be [rx, ry, rz] in degrees, got #{rot.inspect}"
      end
      mirror = params["mirror"]
      unless mirror.nil? || AXIS_NAMES.include?(mirror)
        raise "mirror must be one of #{AXIS_NAMES.join(', ')}, the part's own axis " \
              "to flip along, got #{mirror.inspect}"
      end
      name = params["name"]
      unless name.nil? || name.is_a?(String)
        raise "name must be a string, got #{name.inspect}"
      end

      # Placing a part inside itself, while one of its instances is open for
      # editing, would make the definition contain itself.
      if model.active_path && model.active_path.any? { |editing| editing.definition == definition }
        raise "'#{definition.name}' is open for editing, so an instance of it " \
              "can't be placed inside it. Close the component first."
      end

      origin = Geom::Point3d.new(0, 0, 0)
      transform = Geom::Transformation.translation(
        Geom::Vector3d.new(pos[0].to_f / 2.54, pos[1].to_f / 2.54, pos[2].to_f / 2.54))
      [[2, Geom::Vector3d.new(0, 0, 1)], [1, Geom::Vector3d.new(0, 1, 0)],
       [0, Geom::Vector3d.new(1, 0, 0)]].each do |axis, vector|
        next if rot[axis] == 0
        transform = transform * Geom::Transformation.rotation(origin, vector, rot[axis].to_f * Math::PI / 180)
      end
      if mirror
        flip = [1, 1, 1]
        flip[AXIS_NAMES.index(mirror)] = -1
        transform = transform * Geom::Transformation.scaling(origin, flip[0], flip[1], flip[2])
      end

      own = nil
      committed = false
      instance = nil
      begin
        own = begin_operation(model, "MCP place_instance")
        instance = model.active_entities.add_instance(definition, transform)
        raise "SketchUp did not place the instance" unless instance && instance.valid?
        instance.name = name if name
        model.commit_operation if own
        committed = true
        { id: instance.entityID, success: true, result: after_state(instance) }
      ensure
        unless committed
          # Not discard_part: it empties a definition left with no instances,
          # and this one may have had none before -- its geometry is the user's.
          if own == false
            instance.erase! if instance && instance.valid?
          else
            fail_operation(model, own, "place_instance")
          end
        end
      end
    end

    REFERENCE_LAYER = "Reference images"
    REFERENCE_FORMATS = %w[.png .jpg .jpeg .bmp .tif .tiff .tga]

    # A photo standing square-on to one of snapshot's views, to trace over or
    # check a recreation against. It goes in a locked group so it can't be
    # dragged by accident, on a layer per view: a photo placed behind the model
    # from its own view stands in front of it from the opposite one, so hiding
    # the front photos must leave the back ones showing.
    def add_reference_image(params)
      model = Sketchup.active_model
      raise "No active model" unless model

      reject_unknown_params!(params, %w[path view width position name], "add_reference_image")

      raw = params["path"]
      unless raw.is_a?(String) && !raw.strip.empty?
        raise "path must be the image file to place, got #{raw.inspect}"
      end
      path = File.expand_path(raw)
      raise "No image file at #{path}" unless File.file?(path)
      unless REFERENCE_FORMATS.include?(File.extname(path).downcase)
        raise "path must be a #{REFERENCE_FORMATS.join(', ')} image, got #{File.basename(path)}"
      end

      view_name = (params["view"] || "front").to_s.downcase
      if view_name == "iso" || !STANDARD_VIEWS.key?(view_name)
        raise "view must be one of #{(STANDARD_VIEWS.keys - ['iso']).join(', ')} -- the " \
              "snapshot view that sees the image square-on, got #{params['view'].inspect}"
      end
      width = params["width"]
      unless width.is_a?(Numeric) && width.to_f.finite? && width > 0
        raise "width must be the image's width in cm, greater than 0, got #{width.inspect}"
      end
      pos = params["position"] || [0, 0, 0]
      unless pos.is_a?(Array) && pos.length == 3 && pos.all? { |v| v.is_a?(Numeric) && v.to_f.finite? }
        raise "position must be [x, y, z] in cm, got #{pos.inspect}"
      end
      name = params["name"]
      unless name.nil? || name.is_a?(String)
        raise "name must be a string, got #{name.inspect}"
      end

      # The image is laid in the group's XY plane, facing +Z. The group's axes
      # turn that to face the view's camera, right and up as that view shows
      # them -- the same frame framing_camera builds -- so it never reads
      # mirrored.
      direction, up = STANDARD_VIEWS[view_name]
      normal = Geom::Vector3d.new(*direction)
      up = Geom::Vector3d.new(*up)
      right = up.cross(normal)
      origin = Geom::Point3d.new(pos[0].to_f / 2.54, pos[1].to_f / 2.54, pos[2].to_f / 2.54)

      own = nil
      committed = false
      group = nil
      begin
        own = begin_operation(model, "MCP add_reference_image")
        layer = model.layers.add("#{REFERENCE_LAYER}: #{view_name}")
        # Top level, not active_entities: inside a part open for editing it
        # would join that part's definition, and position would be local.
        group = model.entities.add_group
        image = group.entities.add_image(path, Geom::Point3d.new(0, 0, 0), width.to_f / 2.54)
        raise "SketchUp could not load #{path} as an image" unless image && image.valid?
        group.transformation = Geom::Transformation.axes(origin, right, up, normal)
        group.name = name || "Reference: #{File.basename(path)}"
        group.layer = layer
        group.locked = true
        model.commit_operation if own
        committed = true
        data = measure_data(group)
        data.merge!(image_id: image.entityID, path: path, view: view_name,
                    width_cm: (image.width.to_f * 2.54).round(3),
                    height_cm: (image.height.to_f * 2.54).round(3),
                    pixels: [image.pixelwidth, image.pixelheight],
                    layer: layer.name, layer_visible: layer.visible?)
        { id: group.entityID, success: true, result: data }
      ensure
        unless committed
          if own == false
            group.erase! if group && group.valid?
          else
            fail_operation(model, own, "add_reference_image")
          end
        end
      end
    end

    # set_layer_visibility({ "layer": "Dimensions", "visible": false })
    # set_layer_visibility({ "view": "front", "visible": false })
    #
    # view names add_reference_image's layer for that view. Layer0 is refused
    # for hiding because SketchUp 2017 ignores it without a word, and the
    # current layer because new geometry lands on it and would vanish as it
    # was drawn -- SketchUp's own Layers dialog refuses both.
    def set_layer_visibility(params)
      model = Sketchup.active_model
      raise "No active model" unless model

      reject_unknown_params!(params, %w[layer view visible], "set_layer_visibility")
      visible = params["visible"]
      unless visible == true || visible == false
        raise "visible must be true or false, got #{visible.inspect}"
      end
      name = params["layer"]
      view = params["view"]
      if name.nil? == view.nil?
        raise "Pass layer (a layer's name) or view (whose reference photos), " \
              "not #{name.nil? ? 'neither' : 'both'}"
      end
      unless view.nil?
        view = view.to_s.downcase
        if view == "iso" || !STANDARD_VIEWS.key?(view)
          raise "view must be one of #{(STANDARD_VIEWS.keys - ['iso']).join(', ')}, " \
                "as add_reference_image takes it, got #{params['view'].inspect}"
        end
        name = "#{REFERENCE_LAYER}: #{view}"
      end
      # A number would index Layers rather than name a layer.
      unless name.is_a?(String) && !name.empty?
        raise "layer must be a layer's name, got #{name.inspect}"
      end

      layers = model.layers
      layer = layers[name]
      unless layer
        hint = view ? " No photo has been placed for that view with add_reference_image." : ""
        raise "No layer named #{name.inspect}, so nothing was changed.#{hint} " \
              "Layers in this model: #{layers.map { |l| l.name.inspect }.join(', ')}."
      end
      unless visible
        if layer == layers[0]
          raise "#{layer.name} is the default layer and can't be hidden: SketchUp " \
                "ignores it. Hide the layers drawn over it instead."
        end
        if layer == model.active_layer
          raise "#{layer.name} is the current layer and can't be hidden: new " \
                "geometry is drawn on it. Make another layer current first."
        end
      end

      changed = layer.visible? != visible
      if changed
        own = nil
        committed = false
        begin
          own = begin_operation(model, "MCP set_layer_visibility")
          layer.visible = visible
          model.commit_operation if own
          committed = true
        ensure
          fail_operation(model, own, "set_layer_visibility") unless committed
        end
      end
      { success: true,
        result: { layer: layer.name, visible: layer.visible?, changed: changed,
                  layers: layers.map { |l| { name: l.name, visible: l.visible? } } } }
    end

    # Create several primitives in one call and one undo step.
    #
    # A model is rarely one box. Building a run of parts a call at a time
    # leaves a partial model behind when the fifth one is wrong, and a dozen
    # entries in the undo history to unpick by hand -- so callers reached for
    # eval_ruby instead and lost the unit handling with it.
    #
    # Every item is validated BEFORE anything is built, and the whole run is
    # one abortable operation, so a bad spec anywhere means nothing is created
    # rather than a half-built assembly to clean up.
    def create_components(params)
      model = Sketchup.active_model
      raise "No active model" unless model

      reject_unknown_params!(params, %w[items], "create_components")
      items = params["items"]
      unless items.is_a?(Array) && !items.empty?
        raise "items must be a non-empty array of component specs, each like " \
              "the arguments to create_component"
      end

      items.each_with_index do |spec, i|
        raise "items[#{i}] must be an object, got #{spec.class}" unless spec.is_a?(Hash)
        reject_unknown_params!(spec, COMPONENT_PARAMS, "create_components items[#{i}]")
        begin
          check_component_spec!(spec)
        rescue ArgumentError => e
          raise "items[#{i}]: #{e.message}"
        end
      end

      own = nil
      committed = false
      created = []
      begin
        own = begin_operation(model, "MCP create_components")

        items.each_with_index do |spec, i|
          begin
            created << build_component(spec)
          rescue StandardError => e
            raise "items[#{i}] (#{spec['type']}) failed: #{e.message}. " \
                  "Nothing was created."
          end
        end

        stats = created.map do |group|
          raise "a component vanished after creation. Nothing was created." unless group.valid?
          solid_stats(group)
        end

        bad = stats.each_with_index.select { |s, _i| !s[:manifold] }
        unless bad.empty?
          raise "items #{bad.map { |_, i| i }.inspect} did not come out as solids, " \
                "so the dimensions are probably degenerate. Nothing was created."
        end

        model.commit_operation if own
        committed = true

        {
          success: true,
          result: {
            count: created.length,
            ids: created.map(&:entityID),
            components: stats
          }
        }
      ensure
        fail_creation(model, own, "create_components", created) unless committed
      end
    end

    COMPONENT_TYPES = %w[cube cylinder sphere cone frustum]
    COMPONENT_PARAMS = %w[type position dimensions units name component top_diameter top_dimensions]

    # Round parts are inscribed polygons of this many sides, so they come out
    # a little under true volume: about 1.1% for a cylinder, cone or frustum.
    ROUND_SEGMENTS = 24

    # One undo step: add_group, add_face and pushpull each land in the undo
    # stack on their own, so undoing a cube used to leave a flat face behind.
    #
    # Inside batch or an open transaction it joins their operation instead.
    # SketchUp doesn't nest them: starting one commits theirs, and their abort
    # then undoes nothing.
    def create_component(params)
      model = Sketchup.active_model
      raise "No active model" unless model

      reject_unknown_params!(params, COMPONENT_PARAMS, "create_component")
      check_component_spec!(params)

      own = nil
      committed = false
      group = nil
      begin
        own = begin_operation(model, "MCP create_component")
        group = build_component(params)
        unless group.manifold?
          raise "the #{params['type']} did not come out as a solid, so the dimensions " \
                "are probably degenerate. Nothing was created."
        end
        model.commit_operation if own
        committed = true
        { id: group.entityID, success: true, result: after_state(group) }
      ensure
        fail_creation(model, own, "create_component", [group]) unless committed
      end
    end

    # Refuses a spec before anything is drawn. These went through unchecked:
    # [10, -5, 0] left a flat face, and a cylinder asked for at 10 x 6 came out
    # 10 x 10 because only dimensions[0] was read.
    def check_component_spec!(spec)
      type = spec["type"]
      unless COMPONENT_TYPES.include?(type)
        raise ArgumentError, "type must be one of #{COMPONENT_TYPES.join(', ')}, got #{type.inspect}"
      end

      dims = spec["dimensions"] || [1, 1, 1]
      unless dims.is_a?(Array) && dims.length == 3 &&
             dims.all? { |v| v.is_a?(Numeric) && v.to_f.finite? && v > 0 }
        raise ArgumentError, "dimensions must be three lengths greater than 0, got #{dims.inspect}"
      end

      pos = spec["position"] || [0, 0, 0]
      unless pos.is_a?(Array) && pos.length == 3 && pos.all? { |v| v.is_a?(Numeric) && v.to_f.finite? }
        raise ArgumentError, "position must be [x, y, z], got #{pos.inspect}"
      end

      units = spec["units"]
      unless units.nil? || %w[cm in].include?(units.to_s.downcase)
        raise ArgumentError, "units must be \"cm\" or \"in\", got #{units.inspect}"
      end

      name = spec["name"]
      unless name.nil? || name.is_a?(String)
        raise ArgumentError, "name must be a string, got #{name.inspect}"
      end

      component = spec["component"]
      unless component.nil? || component == true || component == false
        raise ArgumentError, "component must be true or false, got #{component.inspect}"
      end
      if component && (name.nil? || name.strip.empty?)
        raise ArgumentError, "component needs a name: it becomes the name of the shared definition"
      end

      top = spec["top_diameter"]
      if type == "frustum"
        unless top.is_a?(Numeric) && top.to_f.finite? && top > 0
          raise ArgumentError, "a frustum needs top_diameter, the diameter of its top end, " \
                               "greater than 0, got #{top.inspect}. For a point, use a cone."
        end
      elsif !top.nil?
        raise ArgumentError, "top_diameter is only for a frustum, not a #{type}"
      end

      top = spec["top_dimensions"]
      unless top.nil?
        raise ArgumentError, "top_dimensions is only for a cube, not a #{type}" unless type == "cube"
        unless top.is_a?(Array) && top.length == 2 &&
               top.all? { |v| v.is_a?(Numeric) && v.to_f.finite? && v > 0 }
          raise ArgumentError, "top_dimensions must be [x, y], the size of the top face, each " \
                               "greater than 0, got #{top.inspect}"
        end
      end

      round = { "cylinder" => 2, "cone" => 2, "frustum" => 2, "sphere" => 3 }[type]
      if round && dims.first(round).map(&:to_f).uniq.length > 1
        raise ArgumentError, "a #{type}'s first #{round} dimensions are its diameter and must be " \
                             "equal, got #{dims.inspect}. Ovals aren't supported."
      end
    end

    # Draws one checked spec and returns its group. Opens no operation of its
    # own, so create_components can build a run of these as one undo step.
    def build_component(params)
      # Lengths at the tool boundary are centimetres; SketchUp geometry is
      # inches. This was passing values through raw, so asking for a 10cm cube
      # produced a 25.4cm one -- no error, and dimensionally plausible enough to
      # go unnoticed. Pass units: "in" to supply SketchUp internal units.
      scale = (params["units"].to_s.downcase == "in") ? 1.0 : (1.0 / 2.54)
      pos  = (params["position"]   || [0, 0, 0]).map { |v| v.to_f * scale }
      dims = (params["dimensions"] || [1, 1, 1]).map { |v| v.to_f * scale }

      # Each shape is drawn at its group's own origin and the group is then
      # placed, so that position_cm is where the part is. Drawn in place
      # instead, the origin stayed at 0,0,0 and transform_component's absolute
      # "position" missed by however far away the part was created.
      placement = Geom::Transformation.translation(Geom::Vector3d.new(pos[0], pos[1], pos[2]))
      log "Creating #{params['type']} at #{pos.inspect} with dimensions #{dims.inspect}"

      # component: true draws into a definition of that name instead of a
      # group, so array_copy repeats it as instances that share it, and a cut
      # made on one is made on all of them.
      active = Sketchup.active_model.active_entities
      definition = params["component"] ? new_part_definition(Sketchup.active_model, params["name"]) : nil
      group = definition ? nil : active.add_group
      entities = definition ? definition.entities : group.entities
      radius = dims[0] / 2.0
      up = Geom::Vector3d.new(0, 0, 1)

      case params["type"]
      when "cube"
        if params["top_dimensions"]
          # A square taper. Both ends are centred on the wider of the two along
          # each axis, so position stays the corner of the bounds when the top
          # flares out past the base.
          top = params["top_dimensions"].map { |v| v.to_f * scale }
          wide = [[dims[0], top[0]].max, [dims[1], top[1]].max]
          rect = lambda do |size, z|
            x0 = (wide[0] - size[0]) / 2.0
            y0 = (wide[1] - size[1]) / 2.0
            [[x0, y0, z], [x0 + size[0], y0, z], [x0 + size[0], y0 + size[1], z], [x0, y0 + size[1], z]]
          end
          base = rect.call(dims, 0)
          crown = rect.call(top, dims[2])
          centre = [wide[0] / 2.0, wide[1] / 2.0, dims[2] / 2.0]
          loops = [base, crown] + (0...4).map { |i| j = (i + 1) % 4; [base[i], base[j], crown[j], crown[i]] }
          loops.each do |points|
            face = entities.add_face(points)
            out = points[0].zip(centre).map { |a, b| a - b }
            face.reverse! if face.normal % Geom::Vector3d.new(out[0], out[1], out[2]) < 0
          end
        else
          face = entities.add_face([0, 0, 0], [dims[0], 0, 0], [dims[0], dims[1], 0], [0, dims[1], 0])
          extrude_up(face, dims[2])
        end
      when "cylinder"
        # add_circle rather than loose points, so SketchUp knows the rim is an arc.
        circle = entities.add_circle([radius, radius, 0], up, radius, ROUND_SEGMENTS)
        extrude_up(entities.add_face(circle), dims[2])
      when "cone"
        circle = entities.add_circle([radius, radius, 0], up, radius, ROUND_SEGMENTS)
        base = entities.add_face(circle)
        base.reverse! if base.normal.z > 0
        rim = circle.map { |edge| edge.start.position }
        apex = [radius, radius, dims[2]]
        rim.each_with_index do |point, i|
          side = entities.add_face(point, rim[(i + 1) % rim.length], apex)
          side.reverse! if side.normal.z < 0
        end
      when "frustum"
        # Centred on the wider end, so position stays the corner of the bounds
        # when the top flares out past the base.
        top_radius = params["top_diameter"].to_f * scale / 2.0
        centre = [[radius, top_radius].max] * 2
        base_circle = entities.add_circle(centre + [0], up, radius, ROUND_SEGMENTS)
        top_circle = entities.add_circle(centre + [dims[2]], up, top_radius, ROUND_SEGMENTS)
        base = entities.add_face(base_circle)
        base.reverse! if base.normal.z > 0
        top = entities.add_face(top_circle)
        top.reverse! if top.normal.z < 0

        # Each side joins a base vertex to the top vertex on the same bearing,
        # matched by direction rather than trusting both circles to start alike.
        bearing = lambda { |p| Geom::Vector3d.new(p[0] - centre[0], p[1] - centre[1], 0) }
        rim = base_circle.map { |edge| edge.start.position }
        crown = top_circle.map { |edge| edge.start.position }
        crown = rim.map { |p| crown.max_by { |q| bearing.call(p) % bearing.call(q) } }
        sides = rim.each_index.map do |i|
          j = (i + 1) % rim.length
          side = entities.add_face(rim[i], rim[j], crown[j], crown[i])
          side.reverse! if side.normal % bearing.call(rim[i]) < 0
          side
        end
        # Only between sides: a squat or flared frustum meets its cap at well
        # under 45 degrees, which soften_facets would take for a facet.
        entities.grep(Sketchup::Edge).each do |edge|
          next unless edge.faces.length == 2 && edge.faces.all? { |f| sides.include?(f) }
          edge.soft = true
          edge.smooth = true
        end
      when "sphere"
        # Triangles at the poles. These used to be quads with two corners on
        # the pole, which add_face refuses, so the sphere was left open there.
        lat_steps = ROUND_SEGMENTS / 2
        centre = [radius, radius, radius]
        rings = (1...lat_steps).map do |i|
          lat = Math::PI * i / lat_steps
          (0...ROUND_SEGMENTS).map do |j|
            lon = 2 * Math::PI * j / ROUND_SEGMENTS
            [centre[0] + radius * Math.sin(lat) * Math.cos(lon),
             centre[1] + radius * Math.sin(lat) * Math.sin(lon),
             centre[2] + radius * Math.cos(lat)]
          end
        end
        top    = [centre[0], centre[1], centre[2] + radius]
        bottom = [centre[0], centre[1], centre[2] - radius]

        loops = []
        ROUND_SEGMENTS.times do |j|
          k = (j + 1) % ROUND_SEGMENTS
          loops << [top, rings.first[j], rings.first[k]]
          loops << [bottom, rings.last[k], rings.last[j]]
          rings.each_cons(2) { |a, b| loops << [a[j], a[k], b[k], b[j]] }
        end
        loops.each do |points|
          face = entities.add_face(points)
          out = points[1].zip(centre).map { |a, b| a - b }
          face.reverse! if face.normal % Geom::Vector3d.new(out[0], out[1], out[2]) < 0
        end
      end

      soften_facets(entities) unless %w[cube frustum].include?(params["type"])
      return active.add_instance(definition, placement) if definition
      group.name = params["name"] if params["name"]
      group.transformation = placement
      group
    rescue StandardError => e
      log "Error creating #{params['type']}: #{e.message}"
      group.erase! if group && group.valid?
      definition.entities.clear! if definition && definition.valid? && definition.count_instances == 0
      raise
    end

    # Removes a part built inside someone else's operation, which their abort
    # would not undo. A component's definition is emptied too, so the name is
    # free to build it again.
    def discard_part(part)
      return unless part && part.valid?
      definition = part.is_a?(Sketchup::ComponentInstance) ? part.definition : nil
      part.erase!
      definition.entities.clear! if definition && definition.count_instances == 0
    end

    OUTER_ABORTED = "aborted the enclosing batch or transaction"

    # SketchUp doesn't nest operations: starting one while batch or an open
    # transaction holds theirs commits it, and their abort then undoes nothing.
    # So inside one, a tool joins it. True when the tool opened its own.
    def begin_operation(model, name)
      return false if @outer_operation
      model.start_operation(name, true)
      true
    end

    # Rolls back a tool that failed after begin_operation (own is nil before
    # it). A joined tool can't be rolled back on its own, so the whole outer
    # operation goes rather than leave a half-cut part the caller might commit.
    def fail_operation(model, own, tool)
      if own
        model.abort_operation rescue nil
      elsif own == false
        model.abort_operation rescue nil
        @outer_operation = false
        @outer_aborted = tool
      end
    end

    # A tool that only adds parts can undo a joined failure by erasing them,
    # leaving the outer operation open. build_component erases a part that
    # raised half-built itself.
    def fail_creation(model, own, tool, parts)
      if own == false
        parts.each { |part| discard_part(part) }
      else
        fail_operation(model, own, tool)
      end
    end

    # Hides the edges between the facets of a curved surface so it renders
    # smooth, as SketchUp's own Soften Edges would. Facets meet at well under
    # 45 degrees; a rim meets its cap at 90 or more and stays hard.
    def soften_facets(entities)
      entities.grep(Sketchup::Edge).each do |edge|
        faces = edge.faces
        next unless faces.length == 2 && faces[0].normal.angle_between(faces[1].normal) < Math::PI / 4
        edge.soft = true
        edge.smooth = true
      end
    end

    def new_part_definition(model, name)
      existing = model.definitions[name]
      if existing
        # Left empty by a build that failed part-way: reuse it, rather than
        # make the caller pick a new name for a part that was never made.
        return existing if existing.count_instances == 0 && existing.entities.length == 0
        raise "A component definition named '#{name}' already exists. To add " \
              "another of that part, place_instance it, or array_copy one of " \
              "its instances; for a different part, use a different name."
      end
      model.definitions.add(name)
    end

    def delete_component(params)
      model = Sketchup.active_model
      
      # Handle ID format - strip quotes if present
      id_str = params["id"].to_s.gsub('"', '')
      log "Looking for entity with ID: #{id_str}"
      
      entity = model.find_entity_by_id(id_str.to_i)
      
      if entity
        log "Found entity: #{entity.inspect}"
        deleted_id = entity.entityID
        # Measured before erasing, since nothing can be read from it afterwards,
        # so the caller can see what was removed. deleted is read back from the
        # entity rather than assumed.
        data = measure_data(entity)
        entity.erase!
        data[:valid] = entity.valid?
        data[:deleted] = !data[:valid]
        { success: true, id: deleted_id, result: data }
      else
        raise "Entity not found"
      end
    end

    def transform_component(params)
      model = Sketchup.active_model
      
      # Handle ID format - strip quotes if present
      id_str = params["id"].to_s.gsub('"', '')
      log "Looking for entity with ID: #{id_str}"
      
      entity = model.find_entity_by_id(id_str.to_i)
      
      if entity
        log "Found entity: #{entity.inspect}"
        
        # Position. Two defects were fixed here, both silent:
        #
        # 1. Values were passed straight to Geom::Point3d, which takes inches,
        #    while the boundary is centimetres. Asking to move 10 moved 25.4.
        # 2. Geom::Transformation.translation is a RELATIVE offset, but the
        #    argument is called "position" and measure reports "position_cm",
        #    so callers reasonably read it as absolute. It silently accumulated.
        #
        # Both meanings are now available and named for what they do. "position"
        # is absolute, matching measure's position_cm (the transformation
        # origin); "translate" is a relative offset.
        if params["position"] && params["translate"]
          raise "Pass either position (absolute) or translate (relative), not both"
        end

        # Checked before anything moves, so a refusal leaves the part untouched.
        triple = lambda { |v| v.is_a?(Array) && v.length == 3 && v.all? { |n| n.is_a?(Numeric) && n.to_f.finite? } }
        if params["rotation"] && !triple.call(params["rotation"])
          raise "rotation must be [rx, ry, rz] in degrees, got #{params['rotation'].inspect}"
        end
        if params["rotation"] && params["axis"]
          raise "Pass either rotation (about X, Y and Z) or axis with angle, not both"
        end
        if params["axis"]
          axis = params["axis"]
          unless triple.call(axis) && axis.any? { |n| n != 0 }
            raise "axis must be a direction [dx, dy, dz], not all zero, got #{axis.inspect}"
          end
          unless params["angle"].is_a?(Numeric) && params["angle"].to_f.finite?
            raise "axis needs angle, in degrees, got #{params['angle'].inspect}"
          end
        elsif params.key?("angle")
          raise "angle needs axis, the direction to turn about"
        end
        pivot = nil
        if params["pivot"]
          unless triple.call(params["pivot"])
            raise "pivot must be [x, y, z] in cm, got #{params['pivot'].inspect}"
          end
          unless params["rotation"] || params["axis"]
            raise "pivot only applies to a turn: pass rotation, or axis with angle"
          end
          pivot = Geom::Point3d.new(*params["pivot"].map { |n| n.to_f / 2.54 })
        end

        before_transform = entity.respond_to?(:transformation) ? entity.transformation : nil
        before_origin = before_transform ? before_transform.origin : nil
        # Checked after every step below, so rotation and scale are covered too.
        guard_glue = before_transform && glue_to_container?(entity) && !params["unglue"]

        if params["translate"]
          delta = params["translate"]
          offset = Geom::Vector3d.new(delta[0].to_f / 2.54, delta[1].to_f / 2.54, delta[2].to_f / 2.54)
          log "Translating by #{delta.inspect} cm"
          entity.transform!(Geom::Transformation.translation(offset))

        elsif params["position"]
          pos = params["position"]
          target = Geom::Point3d.new(pos[0].to_f / 2.54, pos[1].to_f / 2.54, pos[2].to_f / 2.54)
          log "Moving to absolute position #{pos.inspect} cm"

          unless before_origin
            raise "This entity has no transformation, so it cannot be positioned " \
                  "absolutely. Use translate instead."
          end

          entity.transform!(Geom::Transformation.translation(target - before_origin))
        end
        
        # Handle rotation (in degrees). Each turn is about axes through pivot
        # when given, else through the bounds centre as it stands at that step.
        if params["rotation"]
          rot = params["rotation"]
          log "Rotating by #{rot.inspect} degrees about #{pivot ? pivot.inspect : 'the bounds centre'}"

          [[0, Geom::Vector3d.new(1, 0, 0)], [1, Geom::Vector3d.new(0, 1, 0)],
           [2, Geom::Vector3d.new(0, 0, 1)]].each do |index, vector|
            next if rot[index] == 0
            entity.transform!(Geom::Transformation.rotation(pivot || entity.bounds.center, vector,
                                                            rot[index].to_f * Math::PI / 180))
          end
        end

        if params["axis"]
          axis = params["axis"]
          log "Rotating by #{params['angle']} degrees about #{axis.inspect} through " \
              "#{pivot ? pivot.inspect : 'the bounds centre'}"
          entity.transform!(Geom::Transformation.rotation(
            pivot || entity.bounds.center,
            Geom::Vector3d.new(axis[0].to_f, axis[1].to_f, axis[2].to_f),
            params["angle"].to_f * Math::PI / 180))
        end
        
        # Handle scale
        if params["scale"]
          scale = params["scale"]
          log "Scaling by #{scale.inspect}"
          
          # Create a transformation to scale the entity
          center = entity.bounds.center
          scaling = Geom::Transformation.scaling(center, scale[0], scale[1], scale[2])
          entity.transform!(scaling)
        end
        
        if guard_glue
          violation = glue_plane_violation(before_transform, entity.transformation)
          if violation
            # Restore exactly, so a refusal leaves nothing half-applied.
            entity.transformation = before_transform
            raise glue_refusal_message(entity, violation, "this transform")
          end
        end

        { success: true, id: entity.entityID, result: after_state(entity) }
      else
        raise "Entity not found"
      end
    end

    def get_selection
      model = Sketchup.active_model
      selection = model.selection
      
      log "Getting selection, count: #{selection.length}"
      
      selected_entities = selection.map do |entity|
        {
          id: entity.entityID,
          type: entity.typename.downcase
        }
      end
      
      { success: true, entities: selected_entities }
    end
    
    # model.export returns false, or raises, when no exporter is registered for
    # the target extension. Report that plainly.
    #
    # This replaces guards of the form `if Sketchup.require("sketchup.rb")`.
    # Sketchup.require returns false when the file is *already loaded*, and
    # sketchup.rb always is, so those guards took the else branch every time
    # and raised "<FORMAT> exporter not available" without ever attempting an
    # export -- on installs where the export in fact works fine.
    def perform_export(model, path, options, label)
      result = begin
        model.export(path, options)
      rescue ArgumentError, NotImplementedError, RuntimeError => e
        raise "#{label} exporter is not available in this SketchUp edition (#{e.message})"
      end

      raise "#{label} exporter is not available in this SketchUp edition" unless result
      raise "#{label} export reported success but wrote no file to #{path}" unless File.exist?(path)

      result
    end

    # export_scene({ "format": "png", "width": 1920, "height": 1080 })
    # Writes to a timestamped file in %TEMP%\sketchup_exports and returns its
    # path. png is the default: it works on any model, saved or not.
    def export_scene(params)
      log "Exporting scene with params: #{params.inspect}"
      params ||= {}
      reject_unknown_params!(params, %w[format width height], "export_scene")
      model = Sketchup.active_model
      
      format = (params["format"] || "png").to_s
      size = {}
      %w[width height].each do |key|
        value = params.fetch(key, key == "width" ? 1920 : 1080)
        unless value.is_a?(Integer) && value > 0
          raise "#{key} must be a whole number of pixels above 0, got #{value.inspect}"
        end
        size[key] = value
      end
      
      begin
        # Create a temporary directory for exports
        temp_dir = File.join(ENV['TEMP'] || ENV['TMP'] || Dir.tmpdir, "sketchup_exports")
        FileUtils.mkdir_p(temp_dir) unless Dir.exist?(temp_dir)
        
        # Generate a unique filename
        timestamp = Time.now.strftime("%Y%m%d_%H%M%S")
        filename = "sketchup_export_#{timestamp}"
        
        case format.downcase
        when "skp"
          # Export as SketchUp file
          export_path = File.join(temp_dir, "#{filename}.skp")
          log "Exporting to SketchUp file: #{export_path}"
          # SketchUp 2017's save_copy raises "Model must be saved before
          # copying." for a model that has never been saved, and save is no
          # way round it: that is Save As, which moves the open model here.
          if model.path.to_s.empty?
            raise "This model has never been saved, so SketchUp can't save a " \
                  "copy of it. Save it first (File > Save), or export png or jpg."
          end
          # Not save, which is Save As: it moved the open model to this temp
          # file, so the user's own file silently stopped being updated.
          unless model.save_copy(export_path) && File.exist?(export_path)
            raise "SketchUp could not save a copy to #{export_path}"
          end
          
        when "obj"
          # OBJ is a Pro exporter. On Make 2017 without Pro, model.export does
          # not fail: it blocks in native code with no file and no dialog, and
          # the server can only answer "busy" until SketchUp is quit. Refuse
          # before calling it. is_pro? is true on Pro and during Make's Pro
          # trial, when the export does work.
          unless (Sketchup.is_pro? rescue nil) == true
            raise "OBJ export needs SketchUp Pro, and on SketchUp Make it " \
                  "hangs SketchUp instead of failing. Export dae (COLLADA) " \
                  "instead, which Make supports."
          end

          export_path = File.join(temp_dir, "#{filename}.obj")
          log "Exporting to OBJ file: #{export_path}"
          
          options = {
            :triangulated_faces => true,
            :double_sided_faces => true,
            :edges => false,
            :texture_maps => true
          }
          perform_export(model, export_path, options, "OBJ")
          
        when "dae"
          # Export as COLLADA file
          export_path = File.join(temp_dir, "#{filename}.dae")
          log "Exporting to COLLADA file: #{export_path}"
          
          options = { :triangulated_faces => true }
          perform_export(model, export_path, options, "COLLADA")
          
        when "stl"
          # Verified twice on SketchUp Make 2017: this blocks for minutes,
          # writes no file, and the request times out. model.export enters
          # SketchUp's native code, where Ruby's Timeout cannot reach it, so
          # there is no way to bound the call from here -- the only safe option
          # is to refuse before making it. File > Export still works
          # interactively, where whatever it is waiting on would be visible.
          unless ENV['SKETCHUP_MCP_ALLOW_STL'] == '1'
            raise "STL export is disabled: on SketchUp Make 2017 it blocks " \
                  "indefinitely without producing a file, and cannot be " \
                  "interrupted once started. Use File > Export in SketchUp " \
                  "instead, or set SKETCHUP_MCP_ALLOW_STL=1 to try anyway."
          end

          export_path = File.join(temp_dir, "#{filename}.stl")
          log "Exporting to STL file: #{export_path}"
          
          options = { :units => "model" }
          perform_export(model, export_path, options, "STL")
          
        when "png", "jpg", "jpeg"
          # Export as image
          ext = format.downcase == "jpg" ? "jpeg" : format.downcase
          export_path = File.join(temp_dir, "#{filename}.#{ext}")
          log "Exporting to image file: #{export_path}"
          
          # Get the current view
          view = model.active_view
          
          # Set up options for the export
          options = {
            :filename => export_path,
            :width => size["width"],
            :height => size["height"],
            :antialias => true,
            :transparent => (ext == "png")
          }
          
          # Export the image
          unless view.write_image(options) && File.exist?(export_path)
            raise "SketchUp could not write the image to #{export_path}"
          end
          
        else
          raise "Unsupported export format: #{format}. Use png, jpg, skp, dae, obj or stl."
        end
        
        log "Export completed successfully to: #{export_path}"
        
        { 
          success: true, 
          path: export_path,
          format: format
        }
      rescue StandardError => e
        log "Error in export_scene: #{e.message}"
        log e.backtrace.join("\n")
        raise
      end
    end
    
    # Colours set_material knows by name when it has to create a material.
    MATERIAL_COLOURS = {
      "red" => [255, 0, 0], "green" => [0, 255, 0], "blue" => [0, 0, 255],
      "yellow" => [255, 255, 0], "cyan" => [0, 255, 255], "turquoise" => [0, 255, 255],
      "magenta" => [255, 0, 255], "purple" => [255, 0, 255],
      "white" => [255, 255, 255], "black" => [0, 0, 0], "brown" => [139, 69, 19],
      "orange" => [255, 165, 0], "gray" => [128, 128, 128], "grey" => [128, 128, 128]
    }

    # set_material({ "id": 12, "material": "Oak", "color": [184, 134, 72], "alpha": 1.0 })
    #
    # A name that is not already a material in the model, not a colour name and
    # not "#rrggbb" used to become a wood colour with no word said, so "Glass",
    # "Steel" and "Walnut" all came out the same brown. It is now refused unless
    # color says what it should look like.
    def set_material(params)
      log "Setting material with params: #{params.inspect}"
      model = Sketchup.active_model
      raise "No active model" unless model

      reject_unknown_params!(params, %w[id material color alpha], "set_material")
      material_name = params["material"].to_s
      raise "material is required" if material_name.strip.empty?

      color = params["color"].nil? ? nil : parse_colour(params["color"])
      alpha = params["alpha"]
      unless alpha.nil? || (alpha.is_a?(Numeric) && alpha >= 0 && alpha <= 1)
        raise "alpha must be a number from 0 (clear) to 1 (opaque), got #{alpha.inspect}"
      end

      # Handle ID format - strip quotes if present
      id_str = params["id"].to_s.gsub('"', '')
      entity = model.find_entity_by_id(id_str.to_i)
      raise "Entity not found: #{id_str}" unless entity

      material = model.materials[material_name]
      unless material
        color ||= MATERIAL_COLOURS[material_name.downcase]
        color ||= parse_colour(material_name) if material_name =~ /\A#\h{6}\z/
        unless color
          raise "No material named '#{material_name}' in this model, and it is not a " \
                "colour name (#{MATERIAL_COLOURS.keys.join(', ')}) or #rrggbb. " \
                "Pass color: [r, g, b] or \"#rrggbb\" to create it with that colour."
        end
        material = model.materials.add(material_name)
      end

      # On an existing material this recolours it everywhere it is used, which
      # is what changing a material means in SketchUp.
      material.color = Sketchup::Color.new(*color) if color
      material.alpha = alpha.to_f unless alpha.nil?

      # Apply the material to the entity
      if entity.respond_to?(:material=)
        entity.material = material
      elsif entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
        # For groups and components, we need to apply to all faces
        entities = entity.is_a?(Sketchup::Group) ? entity.entities : entity.definition.entities
        entities.grep(Sketchup::Face).each { |face| face.material = material }
      end

      { success: true, id: entity.entityID, result: after_state(entity) }
    end

    # [r, g, b] with each 0..255, or "#rrggbb".
    def parse_colour(value)
      if value.is_a?(String) && value =~ /\A#\h{6}\z/
        return [value[1..2].to_i(16), value[3..4].to_i(16), value[5..6].to_i(16)]
      end
      if value.is_a?(Array) && value.length == 3 &&
         value.all? { |c| c.is_a?(Numeric) && c >= 0 && c <= 255 }
        return value.map { |c| c.round }
      end
      raise "color must be [r, g, b] with each 0-255, or \"#rrggbb\", got #{value.inspect}"
    end
    
    # Reject arguments the handler does not understand.
    #
    # A dropped argument is the same failure mode as a wrong unit conversion:
    # the call succeeds and quietly does something other than what was asked.
    # units was silently discarded for exactly this reason, so anyone passing
    # units: "in" got centimetres and no way to tell.
    def reject_unknown_params!(params, allowed, tool)
      return unless params.is_a?(Hash)

      unknown = params.keys.map { |k| k.to_s } - allowed
      return if unknown.empty?

      raise "#{tool}: unknown argument(s): #{unknown.join(', ')}. " \
            "Accepted: #{allowed.join(', ')}."
    end

    # Extrude a base face upward.
    #
    # add_face derives its normal from winding order, so a base face can come
    # out pointing -Z. pushpull then builds the solid *below* the requested
    # position -- a box asked for at z=0 spanning z=-30..0, with nothing to
    # indicate anything went wrong.
    def extrude_up(face, distance)
      face.reverse! if face.normal.z < 0
      face.pushpull(distance)
    end

    # Push a face into the solid it sits on.
    #
    # Which sign cuts inward depends on the face's winding order, which is not
    # something to reason about per orientation branch. Decide from geometry
    # instead: if the face normal points toward the middle of the surrounding
    # geometry, a positive push goes inward.
    #
    # Everything here is in the group's local coordinates, so no transform is
    # involved.
    def pushpull_into(face, entities, depth_inches)
      box = Geom::BoundingBox.new
      entities.each { |e| box.add(e.bounds) if e.respond_to?(:bounds) }

      toward_middle = face.bounds.center.vector_to(box.center)
      inward = if toward_middle.length > 0 && (face.normal % toward_middle) < 0
                 -1.0
               else
                 1.0
               end

      face.pushpull(depth_inches * inward)
    end

    # Draw a cut profile on a face of a solid, returning the face it makes.
    #
    # The points must run the same way round as the face they lie on. When they
    # ran the other way and the profile shared one edge with the face, SketchUp
    # laid the new face on top instead of splitting the old one, and pushing it
    # in left the solid open.
    def draw_profile(entities, points)
      host = entities.grep(Sketchup::Face).find do |face|
        points.all? { |p| p.distance_to_plane(face.plane).abs < 0.001 }
      end
      points = points.reverse if host && (host.normal % winding_normal(points)) < 0
      entities.add_face(points)
    end

    # The way a loop of points faces, by the right-hand rule.
    def winding_normal(points)
      sum = [0.0, 0.0, 0.0]
      points.each_with_index do |p, i|
        q = points[(i + 1) % points.length]
        sum[0] += (p.y - q.y) * (p.z + q.z)
        sum[1] += (p.z - q.z) * (p.x + q.x)
        sum[2] += (p.x - q.x) * (p.y + q.y)
      end
      Geom::Vector3d.new(sum[0], sum[1], sum[2])
    end

    # Cut a prismatic pocket into a solid by drawing a profile on one of its
    # faces and pushing inward -- exactly the gesture a person uses in SketchUp.
    #
    # This is the non-Pro path for material removal. Solid operations
    # (solid_op) are a Pro feature, but the great majority of real cuts --
    # mortises, notches, rebates, slots, holes -- are a flat profile extruded
    # into a face, which push/pull does natively on every edition.
    #
    # Only handles prismatic cuts from a planar face. Anything needing genuine
    # CSG (cutting with an arbitrary solid, angled or curved intersections)
    # still needs solid_op and therefore Pro.
    #
    # tool is the name the caller used, for cut_groove and cut_rebate, so a
    # failure inside a transaction is reported against it.
    def cut_pocket(params, tool = "cut_pocket")
      own = nil
      committed = false
      model = Sketchup.active_model
      raise "No active model" unless model

      reject_unknown_params!(params, %w[id points depth all_instances make_unique], tool)
      target = resolve_solid(model, params["id"], "target")
      shared = shared_edit_plan(target, params, tool)
      points = params["points"]
      unless points.is_a?(Array) && points.length >= 3
        raise "points must be an array of at least 3 [x, y, z] coordinates in cm, " \
              "describing a closed profile lying on one face of the solid"
      end

      depth_cm = params["depth"].to_f
      raise "depth must be greater than 0" unless depth_cm > 0

      before = solid_stats(target)

      # Wrap the whole cut so a failed one is a no-op. Detecting a bad result
      # and then leaving it in the model -- telling the caller to run undo_last
      # -- makes the caller clean up after us.
      own = begin_operation(model, "MCP #{tool}")
      shared = apply_shared_edit_plan(target, shared)
      entities = target.is_a?(Sketchup::Group) ? target.entities : target.definition.entities

      # Caller works in world-space centimetres, matching the bounds measure
      # reports; SketchUp geometry is inches in the group's OWN space. Those
      # coincide only while the group sits at the origin untransformed, so a
      # profile taken from measure landed somewhere else entirely once the
      # solid had been moved -- and a profile that misses the surface adds a
      # detached slab rather than cutting.
      pts = points.map { |p| world_cm_to_local(target, p) }

      face = draw_profile(entities, pts)
      raise "Could not create a face from those points -- they must be coplanar " \
            "and describe a non-degenerate profile" unless face

      pushpull_into(face, entities, depth_cm / 2.54)

      after = solid_stats(target)

      unless after[:manifold]
        raise "The cut left the solid non-manifold. The profile probably does " \
              "not lie flat on a single face, or the depth passes through the " \
              "far side. The model was left unchanged."
      end

      if before[:volume_cm3] && after[:volume_cm3] && after[:volume_cm3] >= before[:volume_cm3]
        raise "The cut removed no material (#{before[:volume_cm3].round(1)} -> " \
              "#{after[:volume_cm3].round(1)} cm3). The profile is probably not " \
              "lying on the face you meant. The model was left unchanged."
      end

      model.commit_operation if own
      committed = true

      {
        success: true,
        result: {
          id: target.entityID,
          depth_cm: depth_cm,
          removed_cm3: (before[:volume_cm3] && after[:volume_cm3] ?
                        (before[:volume_cm3] - after[:volume_cm3]).round(3) : nil),
          before: before,
          after: after
        }.merge(shared_edit_result(target, shared))
      }
    ensure
      # Any raise above -- profile off the surface, cut removed nothing,
      # non-manifold result -- rolls back instead of leaving debris behind.
      fail_operation(model, own, tool) unless committed
    end

    # cut_groove({ "id": 12, "face": "+z", "along": "x", "offset": 1.2,
    #              "width": 0.6, "depth": 0.6 })
    # cut_rebate({ "id": 12, "face": "+x", "edge": "+y", "width": 1.2,
    #              "depth": 0.6 })
    #
    # The commonest casework cuts, named by face and edge rather than by a
    # profile worked out by hand. Both build the rectangle on the face from the
    # part's world bounds and hand it to cut_pocket, so they share its
    # push/pull path, its rollback and its handling of shared components.
    # A rebate is a groove at offset 0 from the edge it runs along.
    def cut_groove(params)
      reject_unknown_params!(params, %w[id face along offset from_edge width depth
                                        start end all_instances make_unique], "cut_groove")
      face = named_side(params["face"], "face")
      along = named_axis(params["along"], "along")
      if along == face[0]
        raise "cut_groove: along must lie in the face -- a groove on " \
              "#{params['face']} runs along one of the other two axes"
      end
      cross = 3 - face[0] - along
      from = params["from_edge"].nil? ? [cross, :min] : named_side(params["from_edge"], "from_edge")
      unless from[0] == cross
        raise "cut_groove: from_edge names the side of the face the offset is " \
              "measured from, so it must be on the #{AXIS_NAMES[cross]} axis " \
              "(-#{AXIS_NAMES[cross]} or +#{AXIS_NAMES[cross]})"
      end
      raise "cut_groove: offset is required (cm)" if params["offset"].nil?
      cut_channel(params, "cut_groove", face, along, from, params["offset"].to_f)
    end

    def cut_rebate(params)
      reject_unknown_params!(params, %w[id face edge width depth start end
                                        all_instances make_unique], "cut_rebate")
      face = named_side(params["face"], "face")
      edge = named_side(params["edge"], "edge")
      if edge[0] == face[0]
        raise "cut_rebate: edge names the side of the face the rebate runs " \
              "along, so it must be on another axis than the face"
      end
      cut_channel(params, "cut_rebate", face, 3 - face[0] - edge[0], edge, 0.0)
    end

    # face and from are [axis, :min or :max]. Everything here is world cm, the
    # same space measure's bounds are in.
    def cut_channel(params, tool, face, along, from, offset)
      model = Sketchup.active_model
      raise "No active model" unless model
      target = resolve_solid(model, params["id"], "target")

      # The profile is drawn on the face of the world bounds, which is only a
      # face of the part while the part is square to the world axes.
      t = target.transformation
      unless [t.xaxis, t.yaxis, t.zaxis].all? { |v| [v.x, v.y, v.z].count { |c| c.abs > 1e-6 } == 1 }
        raise "#{tool}: ##{target.entityID} is rotated off the world axes, so its " \
              "faces are not where its bounds say. Use cut_pocket with a profile " \
              "on the face instead."
      end

      width = params["width"].to_f
      depth = params["depth"].to_f
      raise "#{tool}: width must be greater than 0 (cm)" unless width > 0
      raise "#{tool}: depth must be greater than 0 (cm)" unless depth > 0
      raise "#{tool}: offset must not be negative (cm)" if offset < 0

      box = world_bounds_cm(target)
      cross = from[0]
      thickness = box[:max][face[0]] - box[:min][face[0]]
      breadth = box[:max][cross] - box[:min][cross]
      length = box[:max][along] - box[:min][along]

      unless depth < thickness - 1e-3
        raise "#{tool}: depth #{depth} cm reaches through the part, which is " \
              "#{thickness.round(3)} cm thick on the #{AXIS_NAMES[face[0]]} axis"
      end
      unless offset + width <= breadth + 1e-3
        raise "#{tool}: offset #{offset} + width #{width} cm runs off the face, " \
              "which is #{breadth.round(3)} cm across on the #{AXIS_NAMES[cross]} axis"
      end

      start = params["start"].nil? ? 0.0 : params["start"].to_f
      stop = params["end"].nil? ? length : params["end"].to_f
      unless start >= 0 && stop <= length + 1e-3 && start < stop
        raise "#{tool}: start and end are measured from the -#{AXIS_NAMES[along]} " \
              "end of the part, and must satisfy 0 <= start < end <= " \
              "#{length.round(3)} (cm)"
      end

      across = if from[1] == :min
                 [box[:min][cross] + offset, box[:min][cross] + offset + width]
               else
                 [box[:max][cross] - offset - width, box[:max][cross] - offset]
               end
      across = [[across[0], box[:min][cross]].max, [across[1], box[:max][cross]].min]
      run = [box[:min][along] + start, box[:min][along] + [stop, length].min]

      corners = [[run[0], across[0]], [run[1], across[0]], [run[1], across[1]], [run[0], across[1]]]
      points = corners.map do |a, c|
        p = [0.0, 0.0, 0.0]
        p[face[0]] = box[face[1]][face[0]]
        p[along] = a
        p[cross] = c
        p
      end

      pocket = { "id" => params["id"], "points" => points, "depth" => depth }
      %w[all_instances make_unique].each { |k| pocket[k] = params[k] if params.key?(k) }
      response = cut_pocket(pocket, tool)
      response[:result][:profile_cm] = points.map { |p| p.map { |v| v.round(3) } }
      response
    end

    # "+x" -> [0, :max]. A face or edge of a part, named by its outward side.
    def named_side(value, label)
      key = value.to_s.downcase.strip
      axis = AXIS_NAMES.index(key[1..-1].to_s)
      unless %w[+ -].include?(key[0]) && axis
        raise "#{label} must be one of +x, -x, +y, -y, +z, -z, got #{value.inspect}"
      end
      [axis, key[0] == "+" ? :max : :min]
    end

    def named_axis(value, label)
      axis = AXIS_NAMES.index(value.to_s.downcase.strip.sub(/\A[-+]/, ""))
      raise "#{label} must be one of x, y, z, got #{value.inspect}" unless axis
      axis
    end

    # cut_hole({ "id": 12, "centre": [30, 2, 8], "normal": [0, 0, 1],
    #            "diameter": 0.8, "depth": 3.7 })
    #
    # A round hole -- dowel, peg, bolt, cable -- without working out the ring
    # of points. The circle is checked against the face it is drawn on before
    # anything is cut: one that runs off the face's edge, into a rounded
    # corner or past a step, forms no closed face, so there is nothing to
    # push. through: true bores to the far side, which must be a parallel face
    # the whole circle lies on, or push/pull can't open it. The ring is then
    # cut by cut_pocket, so it shares its push/pull path, rollback and
    # handling of shared components.
    #
    # Everything here is world inches, as hole_faces gives the faces.
    def cut_hole(params)
      tool = "cut_hole"
      reject_unknown_params!(params, %w[id centre normal diameter depth through segments
                                        all_instances make_unique], tool)
      model = Sketchup.active_model
      raise "No active model" unless model
      target = resolve_solid(model, params["id"], "target")

      centre = params["centre"]
      unless centre.is_a?(Array) && centre.length == 3 && centre.all? { |v| v.is_a?(Numeric) }
        raise "#{tool}: centre must be [x, y, z] in cm, on the face to bore into, got #{centre.inspect}"
      end
      normal = params["normal"]
      unless normal.is_a?(Array) && normal.length == 3 && normal.all? { |v| v.is_a?(Numeric) } &&
             vdot(normal, normal) > 0
        raise "#{tool}: normal must be a non-zero [x, y, z] square to the face, got #{normal.inspect}"
      end
      diameter = params["diameter"]
      unless diameter.is_a?(Numeric) && diameter > 0
        raise "#{tool}: diameter must be greater than 0 (cm), got #{diameter.inspect}"
      end
      segments = params["segments"].nil? ? ROUND_SEGMENTS : params["segments"]
      unless segments.is_a?(Integer) && segments >= 6 && segments <= 96
        raise "#{tool}: segments must be a whole number from 6 to 96, got #{segments.inspect}"
      end
      through = params["through"] == true
      raise "#{tool}: pass depth or through, not both" if through && !params["depth"].nil?
      unless through || (params["depth"].is_a?(Numeric) && params["depth"] > 0)
        raise "#{tool}: depth must be greater than 0 (cm), or pass through: true"
      end

      c = centre.map { |v| v / 2.54 }
      n = normal.map { |v| v / Math.sqrt(vdot(normal, normal)) }
      r = diameter / 2.0 / 2.54
      faces = hole_faces(target)

      on_plane = lambda { |f| (0..2).map { |k| c[k] - f[:normal][k] * (vdot(f[:normal], c) - f[:d]) } }
      host = faces.find do |f|
        vdot(f[:normal], n).abs > 1 - 1e-6 && (vdot(f[:normal], c) - f[:d]).abs < SOLID_TOLERANCE &&
          f[:contains].call(on_plane.call(f))
      end
      unless host
        raise "#{tool}: centre #{centre.inspect} cm is not on a face of ##{target.entityID} " \
              "square to #{normal.inspect}. Give a point on the face to bore into, as " \
              "measure's bounds give it."
      end
      c = on_plane.call(host)
      refuse_hole_overhang(tool, host, c, r, diameter, "runs")

      inward = host[:normal].map { |v| -v }
      far = hole_far_side(faces, host, c, inward)
      if through
        unless far && vdot(far[:face][:normal], n).abs > 1 - 1e-6
          raise "#{tool}: through needs a far side parallel to the face, and " \
                "##{target.entityID} has none behind #{centre.inspect} cm. Give a depth instead."
        end
        exit_point = (0..2).map { |k| c[k] + inward[k] * far[:distance] }
        refuse_hole_overhang(tool, far[:face], exit_point, r, diameter, "would come out")
        depth = far[:distance] * 2.54
      else
        depth = params["depth"].to_f
        if far && depth / 2.54 >= far[:distance] - SOLID_TOLERANCE
          raise "#{tool}: depth #{depth} cm reaches the far side, " \
                "#{(far[:distance] * 2.54).round(3)} cm in from the face. Pass " \
                "through: true for a hole right through, or a shallower depth."
        end
      end

      u = vcross(host[:normal], host[:normal][2].abs < 0.9 ? [0.0, 0.0, 1.0] : [1.0, 0.0, 0.0])
      u = u.map { |v| v / Math.sqrt(vdot(u, u)) }
      v = vcross(host[:normal], u)
      points = (0...segments).map do |i|
        a = 2 * Math::PI * i / segments
        (0..2).map { |k| (c[k] + r * (Math.cos(a) * u[k] + Math.sin(a) * v[k])) * 2.54 }
      end

      pocket = { "id" => params["id"], "points" => points, "depth" => depth }
      %w[all_instances make_unique].each { |k| pocket[k] = params[k] if params.key?(k) }
      response = cut_pocket(pocket, tool)
      response[:result].merge!(centre_cm: c.map { |x| (x * 2.54).round(3) },
                               diameter_cm: diameter, through: through)
      response
    end

    # The faces of a part as cut_hole reads them, in world inches: outward
    # normal, plane offset and edges, and whether a point lies on the face --
    # inside it or on its rim, not off its edge or in a hole through it.
    def hole_faces(target)
      t = target.transformation
      inverse = t.inverse
      on = [Sketchup::Face::PointInside, Sketchup::Face::PointOnEdge, Sketchup::Face::PointOnVertex]
      container_entities(target).grep(Sketchup::Face).map do |f|
        ring = f.outer_loop.vertices.map { |v| v.position.transform(t).to_a }
        n = newell_normal(ring)
        # A mirrored part runs the loop the other way round in world space.
        n = n.map { |x| -x } if vdot(n, f.normal.transform(t).to_a) < 0
        { normal: n, d: vdot(n, ring[0]),
          edges: f.edges.map { |e| [e.start.position.transform(t).to_a, e.end.position.transform(t).to_a] },
          contains: lambda { |p| on.include?(f.classify_point(Geom::Point3d.new(*p).transform(inverse))) } }
      end
    end

    # The face the line from c along inward first meets, and how far in.
    def hole_far_side(faces, host, c, inward)
      hits = faces.map do |f|
        next if f.equal?(host)
        along = vdot(f[:normal], inward)
        next if along.abs < 1e-9
        t = (f[:d] - vdot(f[:normal], c)) / along
        next if t <= SOLID_TOLERANCE
        next unless f[:contains].call((0..2).map { |k| c[k] + inward[k] * t })
        { face: f, distance: t }
      end
      hits.compact.min_by { |h| h[:distance] }
    end

    # Refuse a circle that doesn't lie wholly on face, saying which face and
    # by how much it misses.
    def refuse_hole_overhang(tool, face, c, r, diameter, verb)
      nearest = face[:edges].map { |s, e| distance_to_segment(c, s, e) }.min
      return if nearest - r > SOLID_TOLERANCE
      past = r - nearest
      miss = past > SOLID_TOLERANCE ? "#{verb} #{(past * 2.54).round(3)} cm past" : "#{verb} up to"
      raise "#{tool}: a #{diameter} cm circle at #{c.map { |x| (x * 2.54).round(3) }.inspect} cm " \
            "#{miss} the edge of #{hole_face_label(face)}, so it would not form a closed face to " \
            "push. Move the centre at least #{(r * 2.54).round(3)} cm in from every edge of that " \
            "face, or use a smaller diameter."
    end

    def hole_face_label(face)
      n = face[:normal]
      axis = (0..2).find { |k| n[k].abs > 1 - 1e-6 }
      side = axis ? "#{n[axis] > 0 ? '+' : '-'}#{AXIS_NAMES[axis]}" : n.map { |x| x.round(3) }.inspect
      pts = face[:edges].flatten(1)
      lo = (0..2).map { |k| (pts.map { |p| p[k] }.min * 2.54).round(3) }
      hi = (0..2).map { |k| (pts.map { |p| p[k] }.max * 2.54).round(3) }
      "the #{side} face spanning #{lo.inspect} to #{hi.inspect} cm"
    end

    def distance_to_segment(p, s, e)
      d = (0..2).map { |k| e[k] - s[k] }
      w = (0..2).map { |k| p[k] - s[k] }
      len2 = vdot(d, d)
      t = len2 > 0 ? [[vdot(w, d) / len2, 0.0].max, 1.0].min : 0.0
      gap = (0..2).map { |k| w[k] - d[k] * t }
      Math.sqrt(vdot(gap, gap))
    end

    # Solid (boolean) operations.
    #
    # Two things make this easy to get catastrophically wrong by hand, which is
    # why it is a tool rather than something callers write in eval_ruby:
    #
    # 1. Sketchup::Group#subtract subtracts the RECEIVER from the ARGUMENT.
    #    So a.subtract(b) means "b minus a" -- the receiver is the cutter, and
    #    it reads backwards. Getting it wrong consumes the solid you meant to
    #    keep and leaves the cutter behind, and the result looks plausible.
    # 2. Solid operations are a SketchUp Pro feature. On Make they are absent.
    #
    # Callers name operands by role -- target is kept, tool does the cutting --
    # and never have to know the underlying order.
    def boolean_operation(params)
      model = Sketchup.active_model
      raise "No active model" unless model

      operation = normalise_boolean_operation(params["operation"])
      target = resolve_solid(model, params["target_id"], "target")
      tool   = resolve_solid(model, params["tool_id"], "tool")

      if target.entityID == tool.entityID
        raise "target_id and tool_id are the same entity (#{target.entityID})"
      end

      unless solid_tools_available?
        raise "Solid operations are not available in this SketchUp edition -- " \
              "they are a SketchUp Pro feature, absent from Make. " \
              "Use cut_pocket instead: give it a profile on a face of the " \
              "solid and a depth, and it removes the material by push/pull, " \
              "which works on every edition. That covers prismatic cuts -- " \
              "mortises, notches, rebates, slots, holes -- which is most of " \
              "them. Only genuinely non-prismatic cutting needs Pro."
      end

      before      = solid_stats(target)
      tool_before = solid_stats(tool)

      unless before[:manifold]
        raise "target ##{target.entityID} is not a manifold solid, so the result " \
              "would be undefined. Fix the geometry before a boolean operation."
      end
      unless tool_before[:manifold]
        raise "tool ##{tool.entityID} is not a manifold solid, so the result " \
              "would be undefined. Fix the geometry before a boolean operation."
      end

      # Solid ops consume both operands, and the checks below can reject the
      # result after the fact. Without a wrapper that rejection leaves the
      # model mangled -- the same defect cut_pocket had.
      own = begin_operation(model, "MCP solid_op")
      committed = false

      # Solid ops consume both operands. Copy the tool when the caller wants it
      # to survive, so "keep_tool" does not depend on operand order.
      operand = if !params["keep_tool"]
                  tool
                elsif tool.is_a?(Sketchup::ComponentInstance)
                  repeat_instance(tool)
                else
                  tool.copy
                end

      # The receiver is the cutter, the argument survives. Confirmed on
      # SketchUp 2017: a 10cm cube subtract a 20cm cube (125cm3 overlap)
      # returns 7875cm3, i.e. the argument minus the overlap.
      result = case operation
               when "subtract"  then operand.subtract(target)
               when "union"     then operand.union(target)
               when "intersect" then operand.intersect(target)
               end

      if result.nil? || !result.valid?
        raise "#{operation} produced no result. The solids may not intersect, or " \
              "the operation may be unavailable in this SketchUp edition."
      end

      after = solid_stats(result)

      # The failure this guard exists for: the operands come back inverted, so
      # what survives is the tool with a bite out of it rather than the target
      # with a hole in it. That result looks entirely plausible -- manifold,
      # sensible face count -- and is only caught by rendering the model.
      #
      # Both operands are consumed and a new group returned, so the check is on
      # volume: a subtract can only remove material from whichever solid
      # survived. If the result matches the tool's starting volume more closely
      # than the target's, the wrong one survived.
      if operation == "subtract" && after[:volume_cm3] &&
         before[:volume_cm3] && tool_before[:volume_cm3]
        from_target = (before[:volume_cm3] - after[:volume_cm3]).abs
        from_tool   = (tool_before[:volume_cm3] - after[:volume_cm3]).abs

        if after[:volume_cm3] > before[:volume_cm3] * 1.01
          raise "subtract produced a solid LARGER than the target " \
                "(target was #{before[:volume_cm3].round(1)} cm3, result is " \
                "#{after[:volume_cm3].round(1)} cm3). The wrong operand survived. " \
                "The model was left unchanged."
        end

        # Only meaningful when the two solids differ in size; with equal volumes
        # both readings give the same answer and nothing can be concluded.
        if (before[:volume_cm3] - tool_before[:volume_cm3]).abs > 0.01 &&
           from_tool < from_target
          raise "subtract appears to have kept the tool rather than the target " \
                "(target #{before[:volume_cm3].round(1)} cm3, tool " \
                "#{tool_before[:volume_cm3].round(1)} cm3, result " \
                "#{after[:volume_cm3].round(1)} cm3). The model has changed -- " \
                "the model was left unchanged. Report this: it means the " \
                "operand order in boolean_operation is wrong for this SketchUp build."
        end
      end

      model.commit_operation if own
      committed = true

      {
        success: true,
        result: {
          id: result.entityID,
          operation: operation,
          target_before: before,
          result_after: after,
          tool_kept: params["keep_tool"] ? true : false
        }
      }
    ensure
      fail_operation(model, own, "solid_op") unless committed
    end

    # Solid operations are a SketchUp Pro feature. The methods existing is not
    # enough: Make 2017 defines Group#subtract and friends, then raises
    # "'subtract' is a Pro only feature" when they are called. is_pro? is what
    # decides it -- true on Pro and during Make's Pro trial, when they work.
    def solid_tools_available?
      # Lets the Make/non-Pro path be exercised on a Pro (or trial) install,
      # rather than waiting for a licence to lapse to find out what breaks.
      return false if ENV['SKETCHUP_MCP_NO_SOLID_TOOLS'] == '1'

      Sketchup.is_pro? == true &&
        Sketchup::Group.instance_methods.include?(:subtract) &&
        Sketchup::Group.instance_methods.include?(:union)
    rescue StandardError
      false
    end

    # Accept the names people reach for, not just one spelling.
    def normalise_boolean_operation(value)
      case value.to_s.downcase
      when "subtract", "difference", "minus" then "subtract"
      when "union", "add", "join"            then "union"
      when "intersect", "intersection"       then "intersect"
      else
        raise "Invalid operation: #{value.inspect}. " \
              "Use 'subtract', 'union' or 'intersect'."
      end
    end

    def resolve_solid(model, raw_id, role)
      id = raw_id.to_s.gsub('"', '')
      raise "#{role}_id is required" if id.empty?

      entity = model.find_entity_by_id(id.to_i)
      raise "#{role} entity ##{id} not found" unless entity

      unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
        raise "#{role} ##{id} is a #{entity.class}; solid operations need a " \
              "group or component instance"
      end

      entity
    end

    # What an edit to entity's geometry does about its other copies: nil when
    # there are none, otherwise a hash of
    #   split:     make entity unique first
    #   instances: the other instances of its definition the edit will change
    #   parents:   enclosing definitions placed more than once
    #   copies:    how many places in the model the edit shows up
    #
    # Every instance of a component shares its definition, so cutting one
    # cuts them all. Sometimes that is meant -- four identical legs -- but it
    # is the classic way to wreck a model by accident, so it is refused unless
    # the caller says which. A copied group is made unique, as SketchUp does
    # when one is edited by hand.
    #
    # The same goes for a part inside a component placed more than once: a
    # door in a cabinet placed twice is in both. make_unique can't help there.
    # The id names the door in the cabinet's definition, not in one placement
    # of it, so there is no telling which cabinet to split off.
    def shared_edit_plan(entity, params, tool)
      instances = entity.definition.instances
      around = placements(entity.parent)
      return nil if instances.length < 2 && around < 2

      all = params["all_instances"] == true
      unique = params["make_unique"] == true
      raise "#{tool}: pass all_instances or make_unique, not both" if all && unique

      split = instances.length > 1 && (unique || entity.is_a?(Sketchup::Group))
      copies = split ? around : placements(entity.definition)
      parents = repeated_parents(entity)
      if around > 1 && !all
        named = parents.map { |d|
          "'#{d.name}' (#{listed_ids(d.instances)})"
        }.join(", ")
        raise "#{tool}: ##{entity.entityID} sits inside #{named}, so it is in " \
              "#{copies} places in the model and changing its geometry changes " \
              "every one. " +
              (unique ? "make_unique splits off only the part, not the component around it. " : "") +
              "Pass all_instances: true to change every one, or to change one, " \
              "make that copy of the enclosing component unique first and edit " \
              "the part inside it, which then has a new id."
      end

      if instances.length > 1 && !split && !all
        others = instances.reject { |i| i.equal?(entity) }
        raise "#{tool}: ##{entity.entityID} is one of #{instances.length} instances of " \
              "'#{entity.definition.name}' (also #{listed_ids(others)}), so changing its geometry " \
              "changes all of them. Pass make_unique: true to change only this one, " \
              "or all_instances: true to change every one."
      end

      { split: split,
        instances: split || instances.length < 2 ? nil : instances.to_a,
        parents: parents,
        copies: copies }
    end

    # How many places a definition's contents show up in the model: once per
    # placement of each of its instances. The model itself is placed once.
    def placements(container)
      return 1 unless container.is_a?(Sketchup::ComponentDefinition)
      container.instances.inject(0) { |sum, i| sum + placements(i.parent) }
    end

    # Every definition entity sits inside, at any depth, that has more than
    # one instance. Nearest first.
    def repeated_parents(entity)
      found = []
      queue = [entity.parent]
      until queue.empty?
        container = queue.shift
        next unless container.is_a?(Sketchup::ComponentDefinition)
        next if found.any? { |d| d.equal?(container) }
        found << container
        queue.concat(container.instances.map(&:parent))
      end
      found.select { |d| d.instances.length > 1 }
    end

    def listed_ids(entities)
      ids = entities.map { |e| "##{e.entityID}" }
      ids.length > 10 ? ids.first(10).join(", ") + " and #{ids.length - 10} more" : ids.join(", ")
    end

    # Run inside the edit's operation, so a failed edit takes it back too.
    # Returns the plan as carried out: an earlier split may already have
    # left entity the only instance.
    def apply_shared_edit_plan(entity, plan)
      return plan unless plan && plan[:split]
      return plan.merge(split: false) if entity.definition.instances.length < 2
      entity.make_unique
      plan
    end

    # Said in the result whenever the edit reached past entity, or split it off.
    def shared_edit_result(entity, plan)
      return {} unless plan
      result = {}
      result[:instances_affected] = plan[:copies] if plan[:copies] > 1
      result[:instance_ids] = plan[:instances].map(&:entityID) if plan[:instances]
      unless plan[:parents].empty?
        result[:shared_parents] = plan[:parents].map { |d|
          { definition: d.name, instance_ids: d.instances.map(&:entityID) }
        }
      end
      if plan[:split] && entity.is_a?(Sketchup::ComponentInstance)
        result[:made_unique] = entity.definition.name
      end
      result
    end

    # Enough to tell whether an operation did what the caller intended.
    # SketchUp works in inches internally; 1 in3 = 16.387064 cm3.
    def solid_stats(entity)
      entities = entity.is_a?(Sketchup::Group) ? entity.entities : entity.definition.entities
      bounds = entity.bounds

      {
        id: entity.entityID,
        manifold: (entity.manifold? rescue false),
        volume_cm3: (entity.volume > 0 ? (entity.volume * 16.387064).round(3) : nil rescue nil),
        faces: entities.grep(Sketchup::Face).length,
        position_cm: point_to_cm(entity.transformation.origin),
        bounds_cm: {
          min:  point_to_cm(bounds.min),
          max:  point_to_cm(bounds.max),
          size: [(bounds.width * 2.54).round(3),
                 (bounds.height * 2.54).round(3),
                 (bounds.depth * 2.54).round(3)]
        }
      }
    end

    # Build a Point3d from caller-supplied coordinates, scaling into SketchUp's
    # internal inches.
    def point_from(coords, scale)
      Geom::Point3d.new(coords[0].to_f * scale,
                        coords[1].to_f * scale,
                        coords[2].to_f * scale)
    end

    def point_to_cm(point)
      [(point.x * 2.54).round(3), (point.y * 2.54).round(3), (point.z * 2.54).round(3)]
    end


    # chamfer_edges({ "id": 12, "edges": [[[x, y, z], [x, y, z]], ...], "distance": 0.5 })
    # fillet_edges({ "id": 12, "edges": [...], "radius": 0.5, "segments": 8 })
    #
    # Bevel or round edges of a solid the way a person does in SketchUp: draw
    # the profile on the face at the end of the edge, then Follow Me along it.
    # Edges are given by their two end points in world centimetres, as measure
    # reports them. Edges that meet are swept as one path so the corner mitres.
    #
    # Only straight edges that end at a face square to them -- the edges of a
    # board or box -- and, for a fillet, between two faces at right angles.
    # Anything else is refused rather than guessed at, and a sweep that does
    # not leave a smaller solid is rolled back.
    def chamfer_edges(params)
      reject_unknown_params!(params, %w[id edges distance all_instances make_unique], "chamfer_edges")
      distance_cm = params["distance"].to_f
      raise "distance must be greater than 0 (cm)" unless distance_cm > 0
      size = distance_cm / 2.54
      sweep_edges(params, "chamfer_edges", size, false) do |corner, v1, v2|
        [offset_point(corner, v1, size), offset_point(corner, v2, size)]
      end
    end

    def fillet_edges(params)
      reject_unknown_params!(params, %w[id edges radius segments all_instances make_unique], "fillet_edges")
      radius_cm = params["radius"].to_f
      raise "radius must be greater than 0 (cm)" unless radius_cm > 0
      segments = (params["segments"] || 8).to_i
      raise "segments must be from 2 to 48" unless segments >= 2 && segments <= 48
      r = radius_cm / 2.54
      sweep_edges(params, "fillet_edges", r, true) do |corner, v1, v2|
        centre = offset_point(offset_point(corner, v1, r), v2, r)
        # A quarter circle from the point r along v1 to the point r along v2,
        # bowed toward the corner it replaces.
        (0..segments).map do |i|
          t = Math::PI / 2 * i / segments
          offset_point(offset_point(centre, v2, -r * Math.cos(t)), v1, -r * Math.sin(t))
        end
      end
    end

    def offset_point(point, vector, distance)
      Geom::Point3d.new(point.x + vector.x * distance,
                        point.y + vector.y * distance,
                        point.z + vector.z * distance)
    end

    def sweep_edges(params, tool, size, square_only)
      model = Sketchup.active_model
      raise "No active model" unless model
      target = resolve_solid(model, params["id"], "target")
      shared = shared_edit_plan(target, params, tool)

      wanted = params["edges"]
      unless wanted.is_a?(Array) && !wanted.empty? &&
             wanted.all? { |e| e.is_a?(Array) && e.length == 2 && e.all? { |p| p.is_a?(Array) && p.length == 3 } }
        raise "edges must be a list of edges, each [[x, y, z], [x, y, z]]: its two " \
              "end points in cm, as measure reports the part's corners"
      end
      segments = wanted.map { |a, b| [world_cm_to_local(target, a), world_cm_to_local(target, b)] }
      to_world = lambda { |p| point_to_cm(p.transform(target.transformation)) }
      chains = edge_chains(segments, to_world)

      before = solid_stats(target)
      raise "##{target.entityID} is not a solid, so there is no material to cut" unless before[:manifold]

      after = nil
      committed = false
      own = begin_operation(model, "MCP #{tool}")
      begin
        shared = apply_shared_edit_plan(target, shared)
        entities = target.is_a?(Sketchup::Group) ? target.entities : target.definition.entities
        chains.each do |chain|
          closed = chain.last[1].distance(chain.first[0]) < 0.01
          chain = close_with_first(chain, find_edge(entities, chain.first[0], chain.first[1], to_world)) if closed
          # Found afresh for each chain: an earlier sweep may have split edges.
          path = chain.map { |a, b| find_edge(entities, a, b, to_world) }
          first = path.first
          corner = chain.first[0]
          where = "the edge from #{to_world.call(corner).inspect} cm"
          vertex = [first.start, first.end].find { |v| v.position.distance(corner) < 0.01 }
          along = vertex.position.vector_to(first.other_vertex(vertex).position).normalize

          raise "#{where} is not between two faces, so not an edge of the solid" unless first.faces.length == 2
          end_face = (vertex.faces - first.faces).find { |f| f.normal.parallel?(along) }
          raise "#{where} does not end at a face square to it; only box-like edges are supported" unless end_face

          # Into each face, away from the edge.
          mid = Geom.linear_combination(0.5, first.start.position, 0.5, first.end.position)
          v1, v2 = first.faces.map do |face|
            v = (along * face.normal).normalize
            face.classify_point(offset_point(mid, v, 0.01)) == Sketchup::Face::PointOutside ? v.reverse : v
          end
          if square_only && (v1 % v2).abs > 1e-3
            raise "a fillet needs the two faces at #{where} to meet at a right angle"
          end

          # Material at the corner, so the edge is convex and the profile fits.
          inside = offset_point(offset_point(corner, v1, size * 0.1), v2, size * 0.1)
          unless end_face.classify_point(inside) == Sketchup::Face::PointInside
            raise "#{where} is an inside corner, or already cut, so there is nothing to take off"
          end

          cut = yield(corner, v1, v2)
          [cut.first, cut.last].each do |p|
            if end_face.classify_point(p) == Sketchup::Face::PointOutside
              raise "#{(size * 2.54).round(3)} cm is wider than a face at #{where}"
            end
          end

          cut.length == 2 ? entities.add_line(*cut) : entities.add_curve(cut)
          # The new line or arc splits the end face; the profile is the piece at the corner.
          profile = entities.grep(Sketchup::Face).find do |f|
            f.classify_point(inside) == Sketchup::Face::PointInside
          end
          raise "could not find the profile drawn at #{where}" unless profile
          raise "Follow Me failed along #{where}" unless profile.followme(path)

          # Follow Me cuts the sweep but leaves the profile standing at the
          # start of the path, a flap whose outer edges have one face each.
          # The material at the corner is gone, so any face still through it
          # is that flap.
          flap = entities.grep(Sketchup::Face).select do |f|
            f.classify_point(inside) == Sketchup::Face::PointInside
          end
          unless flap.empty?
            edges = flap.map(&:edges).flatten.uniq
            entities.erase_entities(flap)
            loose = edges.select { |e| e.valid? && e.faces.empty? }
            entities.erase_entities(loose) unless loose.empty?
          end

          if closed
            back = corner.vector_to(chain.last[0]).normalize
            mitre_loop_start(entities, corner, along, back, size, where)
          end
        end

        after = solid_stats(target)
        raise "#{tool} left the part non-manifold. The model was left unchanged." unless after[:manifold]
        if before[:volume_cm3] && after[:volume_cm3] && after[:volume_cm3] >= before[:volume_cm3]
          raise "#{tool} removed no material (#{before[:volume_cm3]} -> " \
                "#{after[:volume_cm3]} cm3). The model was left unchanged."
        end

        model.commit_operation if own
        committed = true
      ensure
        fail_operation(model, own, tool) unless committed
      end

      {
        success: true,
        result: {
          id: target.entityID,
          edges: segments.length,
          removed_cm3: (before[:volume_cm3] && after[:volume_cm3] ?
                        (before[:volume_cm3] - after[:volume_cm3]).round(3) : nil),
          before: before,
          after: after
        }.merge(shared_edit_result(target, shared))
      }
    end

    # Follow Me leaves a lump mitre_loop_start can clear only when the closing
    # edge of a loop runs into the start corner in its own direction; otherwise
    # it leaves the corner broken. Any edge can close a loop, so restart the
    # loop to end with its first edge, travelled the way that edge points.
    def close_with_first(chain, edge)
      if edge.end.position.distance(chain.first[1]) < 0.01
        chain.rotate(1)
      else
        chain.reverse.map(&:reverse)
      end
    end

    # Follow Me does not mitre a closed path where it starts: the closing edge's
    # sweep stops square against the first edge's, leaving a lump at the corner
    # capped by the closing profile. Carry the closing sweep's surface on from
    # that cap to the mitre plane, then erase what bounded the lump.
    def mitre_loop_start(entities, corner, along, back, size, where)
      reach = size * 3
      near = lambda { |f| f.vertices.all? { |v| v.position.distance(corner) < reach } }
      caps = entities.grep(Sketchup::Face).select do |f|
        f.normal.parallel?(back) && near.call(f) &&
          f.vertices.all? { |v| corner.vector_to(v.position) % back > 0.001 }
      end
      return if caps.empty?
      raise "could not tell which face closes the loop at #{where}" if caps.length > 1
      cap = caps.first
      depth = corner.vector_to(cap.vertices.first.position) % back

      # Points of the cap slid back along the closing edge onto the mitre plane.
      mitre = [corner, (along - back).normalize]
      onto = lambda { |p| Geom.intersect_line_plane([p, back], mitre) }
      closing = cap.edges.select do |e|
        other = (e.faces - [cap]).first
        other && other.normal.perpendicular?(back) && !other.normal.parallel?(along)
      end
      added = closing.map do |e|
        p = e.start.position
        q = e.end.position
        pts = [p, q, onto.call(q), onto.call(p)]
        pts = pts.each_with_object([]) { |pt, all| all << pt unless all.any? { |o| o.distance(pt) < 0.001 } }
        pts.length >= 3 ? entities.add_face(pts) : nil
      end.compact

      # The lump lies between the mitre plane and the cap.
      lump = entities.grep(Sketchup::Face).select do |f|
        !added.include?(f) && near.call(f) && f.vertices.all? do |v|
          d = corner.vector_to(v.position)
          d % (along - back) < 0.001 && d % back < depth + 0.001
        end
      end
      entities.erase_entities(lump) unless lump.empty?
      loose = entities.grep(Sketchup::Edge).select do |e|
        e.faces.empty? && [e.start, e.end].all? { |v| v.position.distance(corner) < reach }
      end
      entities.erase_entities(loose) unless loose.empty?

      # Merge each new face into the closing sweep's face it continues.
      seams = added.select(&:valid?).map(&:edges).flatten.uniq.select do |e|
        e.faces.length == 2 && e.faces[0].normal.parallel?(e.faces[1].normal) &&
          e.faces[0].normal % e.faces[1].normal > 0
      end
      entities.erase_entities(seams) unless seams.empty?
    end

    # The edge of entities running between two local points, either way round.
    def find_edge(entities, a, b, to_world)
      edge = entities.grep(Sketchup::Edge).find do |e|
        s = e.start.position
        t = e.end.position
        (s.distance(a) < 0.01 && t.distance(b) < 0.01) ||
          (s.distance(b) < 0.01 && t.distance(a) < 0.01)
      end
      raise "no edge of the part runs from #{to_world.call(a).inspect} to #{to_world.call(b).inspect} cm" unless edge
      edge
    end

    # Group edges, each [a, b], into paths of edges that meet end to end. Each
    # path is ordered from one end, and every edge in it runs [from, to].
    def edge_chains(segments, to_world)
      key = lambda { |p| [p.x, p.y, p.z].map { |v| (v * 100).round } }
      at = Hash.new { |h, k| h[k] = [] }
      segments.each_with_index { |(a, b), i| at[key.call(a)] << i; at[key.call(b)] << i }
      crowded = segments.inject([]) { |all, s| all + s }.find { |p| at[key.call(p)].length > 2 }
      if crowded
        raise "more than two of the edges meet at #{to_world.call(crowded).inspect} cm; " \
              "sweep each run of edges in its own call"
      end

      left = (0...segments.length).to_a
      chains = []
      until left.empty?
        # Start at an end that meets no other edge, if there is one.
        start = left.find { |i| segments[i].any? { |p| at[key.call(p)].length == 1 } } || left.first
        a, b = segments[start]
        a, b = b, a if at[key.call(a)].length > 1 && at[key.call(b)].length == 1
        chain = [[a, b]]
        left.delete(start)
        loop do
          tip = chain.last[1]
          nxt = at[key.call(tip)].find { |i| left.include?(i) }
          break unless nxt
          left.delete(nxt)
          c, d = segments[nxt]
          chain << (key.call(c) == key.call(tip) ? [c, d] : [d, c])
        end
        chains << chain
      end
      chains
    end
    
    # ──────────────────────────────────────────────────────────────────
    # Joinery
    # ──────────────────────────────────────────────────────────────────
    #
    # All three joints are the same shape of problem: two boards that
    # overlap in space, and a set of prismatic cuts inside that overlap
    # which leave the two halves interlocking. Nothing here needs Pro --
    # every cut is a profile pushed into a face, the same gesture
    # cut_pocket uses.
    #
    # The previous implementations took abstract width/height/depth plus
    # offsets and guessed a face from a direction vector. They read the
    # boards' WORLD bounds and then added faces into the boards' LOCAL
    # entities, so the moment a board was moved the cuts landed somewhere
    # else -- which is how they came to shear and displace the workpiece
    # instead of cutting it. Geometry is derived from the overlap here,
    # every point is converted world -> local before use, and each board
    # is addressed by the ROLE the caller gave it rather than by where it
    # happens to sit.

    AXIS_NAMES = %w[x y z].freeze

    # Caller coordinates are world-space centimetres, matching what
    # measure reports. Group geometry lives in the group's own space.
    def world_cm_to_local(entity, coords)
      point = Geom::Point3d.new(coords[0].to_f / 2.54,
                                coords[1].to_f / 2.54,
                                coords[2].to_f / 2.54)
      point.transform(entity.transformation.inverse)
    end

    def world_bounds_cm(entity)
      bb = entity.bounds
      { :min => [bb.min.x * 2.54, bb.min.y * 2.54, bb.min.z * 2.54],
        :max => [bb.max.x * 2.54, bb.max.y * 2.54, bb.max.z * 2.54] }
    end

    def bounds_centre_cm(box)
      (0..2).map { |i| (box[:min][i] + box[:max][i]) / 2.0 }
    end

    # The region the joint is cut in: where the two boards share space.
    def joint_overlap_cm(a, b)
      ba = world_bounds_cm(a)
      bb = world_bounds_cm(b)
      min = (0..2).map { |i| [ba[:min][i], bb[:min][i]].max }
      max = (0..2).map { |i| [ba[:max][i], bb[:max][i]].min }

      if (0..2).any? { |i| max[i] - min[i] <= 1e-6 }
        raise "The two boards do not overlap, so there is no region to cut " \
              "the joint in. Position them so the joint end of one sits " \
              "inside the other by the depth of the joint. Board bounds " \
              "(cm): #{ba[:min].map { |v| v.round(2) }}-" \
              "#{ba[:max].map { |v| v.round(2) }} and " \
              "#{bb[:min].map { |v| v.round(2) }}-#{bb[:max].map { |v| v.round(2) }}."
      end

      { :min => min, :max => max }
    end

    # The axis a board enters the joint along, and where its end is, or nil if
    # no end of it is in the overlap. An end is in the overlap when the board
    # stops there on one side and carries on past it on the other. In a box
    # corner that is a different axis for each board. Where several qualify,
    # the board's length is the one it carries on furthest along.
    def joint_end(board, overlap)
      box = world_bounds_cm(board)
      ends = (0..2).map do |i|
        before = overlap[:min][i] - box[:min][i]
        after  = box[:max][i] - overlap[:max][i]
        next if (before > 1e-3) == (after > 1e-3)
        { :axis => i, :beyond => [before, after].max,
          :plane    => before > after ? overlap[:max][i] : overlap[:min][i],
          :shoulder => before > after ? overlap[:min][i] : overlap[:max][i] }
      end
      ends.compact.max_by { |e| e[:beyond] }
    end

    # The side of the overlap, on one axis, that is also a face of the board.
    # A profile drawn anywhere else would be inside the wood.
    def joint_face(board, overlap, axis)
      box = world_bounds_cm(board)
      [:max, :min].each do |side|
        return overlap[side][axis] if (box[side][axis] - overlap[side][axis]).abs < 1e-3
      end
      raise "board ##{board.entityID} has no face to cut from on the " \
            "#{AXIS_NAMES[axis]} axis: line the boards up so that their edges " \
            "are flush there."
    end

    # A profile in the plane perpendicular to `normal_axis`, built from
    # (u, v) pairs and returned as world-centimetre points.
    def joint_profile(normal_axis, u_axis, v_axis, plane, uv_pairs)
      uv_pairs.map do |pair|
        p = [0.0, 0.0, 0.0]
        p[normal_axis] = plane
        p[u_axis] = pair[0]
        p[v_axis] = pair[1]
        p
      end
    end

    def joint_rect(normal_axis, u_axis, v_axis, plane, u0, u1, v0, v1)
      joint_profile(normal_axis, u_axis, v_axis, plane,
                    [[u0, v0], [u1, v0], [u1, v1], [u0, v1]])
    end

    # One prismatic cut. Deliberately does NOT open an operation: a joint is
    # several coordinated cuts and a half-cut joint is worse than none, so
    # the caller wraps the whole set in a single abortable operation.
    def apply_joint_cut(entity, points_world_cm, depth_cm)
      entities = entity.is_a?(Sketchup::Group) ? entity.entities : entity.definition.entities
      face = draw_profile(entities, points_world_cm.map { |p| world_cm_to_local(entity, p) })
      raise "Could not create a cut profile on ##{entity.entityID}: the " \
            "profile must be coplanar and lie on one face of the board." unless face
      pushpull_into(face, entities, depth_cm / 2.54)
    end

    # The two boards a joint is cut into, what editing each does to its other
    # copies, and their stats before the cut. Refuses anything that is not
    # two distinct manifold solids.
    def joint_boards(model, params, name, id_keys)
      role_a, role_b = id_keys.map { |k| k.sub(/_id\z/, "") }
      a = resolve_solid(model, params[id_keys[0]], role_a)
      b = resolve_solid(model, params[id_keys[1]], role_b)
      if a.entityID == b.entityID
        raise "#{name}: #{id_keys[0]} and #{id_keys[1]} are the same entity " \
              "(##{a.entityID})"
      end
      shared = { a.entityID => shared_edit_plan(a, params, name),
                 b.entityID => shared_edit_plan(b, params, name) }
      if a.is_a?(Sketchup::ComponentInstance) && a.definition == b.definition &&
         params["make_unique"] != true
        raise "#{name}: both boards are instances of '#{a.definition.name}', so a " \
              "cut into one is a cut into the other. Pass make_unique: true."
      end

      before_a = solid_stats(a)
      before_b = solid_stats(b)
      [[a, before_a], [b, before_b]].each do |entity, stats|
        unless stats[:manifold] && stats[:volume_cm3]
          raise "board ##{entity.entityID} is not a manifold solid, so a joint " \
                "cut into it would be undefined. Fix the geometry first."
        end
      end
      [a, b, shared, before_a, before_b]
    end

    # Shared driver: work out the joint frame, run the cuts inside one
    # operation, and verify the result before committing.
    #
    # The post-condition that matters is the volume identity. After any of
    # these joints the two boards must between them fill the overlap region
    # exactly once, so:
    #
    #   volume(a) + volume(b) == before(a) + before(b) - volume(overlap)
    #
    # That single identity catches material added instead of removed, cuts
    # placed on the wrong board, cuts that missed the overlap, gaps, and
    # the two halves interpenetrating -- every failure mode the old
    # implementations shipped with.
    #
    # `enters` lists the roles whose end may define the joint, in order of
    # preference: a tenon has to be the end of the tenon board, but fingers
    # can follow either.
    def build_joint(params, name, id_keys, extra_keys, enters)
      model = Sketchup.active_model
      raise "No active model" unless model
      reject_unknown_params!(params, id_keys + extra_keys + %w[verbose all_instances make_unique], name)

      role_a, role_b = id_keys.map { |k| k.sub(/_id\z/, "") }
      a, b, shared, before_a, before_b = joint_boards(model, params, name, id_keys)

      overlap = joint_overlap_cm(a, b)
      ends = {}
      [a, b].each { |board| ends[board.entityID] = joint_end(board, overlap) }
      entering = enters.map { |key| key == id_keys[0] ? a : b }.find { |board| ends[board.entityID] }
      unless entering
        raise "The boards do not meet at an end: #{enters.join(' or ')} must " \
              "have one end inside the other board, by the depth of the joint. " \
              "Here one passes through the other or sits wholly inside it."
      end

      other = entering.equal?(a) ? b : a
      main  = ends[entering.entityID]
      axis  = main[:axis]
      j0 = overlap[:min][axis]
      j1 = overlap[:max][axis]

      others = (0..2).to_a - [axis]
      across = if params["across"]
                 idx = AXIS_NAMES.index(params["across"].to_s.downcase)
                 raise "across must be one of x, y, z" unless idx
                 if idx == axis
                   raise "across cannot be #{AXIS_NAMES[axis]}: that is the " \
                         "axis the boards meet along."
                 end
                 idx
               else
                 # Fingers and tails run across the width of a board, so
                 # default to the wider of the two remaining directions.
                 others.max_by { |i| overlap[:max][i] - overlap[:min][i] }
               end
      through = (others - [across])[0]

      # Cuts along the joint axis start from the entering board's end, and from
      # the face of the other board that it enters through. Bind this to the
      # board, not to a position, so a planner that says "cut the socket into
      # the mortise board" cannot silently cut the other one.
      end_plane      = { entering.entityID => main[:plane],    other.entityID => main[:shoulder] }
      shoulder_plane = { entering.entityID => main[:shoulder], other.entityID => main[:plane] }

      frame = {
        :axis => axis, :across => across, :through => through,
        :depth => j1 - j0, :overlap => overlap, :ends => ends,
        :a0 => overlap[:min][across], :a1 => overlap[:max][across],
        :t0 => overlap[:min][through], :t1 => overlap[:max][through],
        :a => a, :b => b,
        :end_plane => end_plane, :shoulder_plane => shoulder_plane
      }

      cuts = yield(frame, params)

      overlap_volume = (0..2).inject(1.0) do |acc, i|
        acc * (overlap[:max][i] - overlap[:min][i])
      end

      own = nil
      committed = false
      begin
        own = begin_operation(model, "MCP #{name}")
        [a, b].each { |board| shared[board.entityID] = apply_shared_edit_plan(board, shared[board.entityID]) }
        cuts.each { |cut| apply_joint_cut(cut[0], cut[1], cut[2]) }

        after_a = solid_stats(a)
        after_b = solid_stats(b)

        unless after_a[:manifold] && after_b[:manifold] &&
               after_a[:volume_cm3] && after_b[:volume_cm3]
          raise "The joint left a board non-manifold, so the cuts did not lie " \
                "cleanly on the boards. The model was left unchanged."
        end

        expected  = before_a[:volume_cm3] + before_b[:volume_cm3] - overlap_volume
        actual    = after_a[:volume_cm3] + after_b[:volume_cm3]
        tolerance = [overlap_volume * 0.001, 0.01].max

        if (actual - expected).abs > tolerance
          raise "The joint does not interlock: the two boards together come " \
                "to #{actual.round(3)} cm3, where halves filling the overlap " \
                "exactly once would be #{expected.round(3)} cm3 (out by " \
                "#{(actual - expected).round(3)}). They overlap or leave a " \
                "gap. The model was left unchanged."
        end

        model.commit_operation if own
        committed = true

        {
          success: true,
          result: {
            joint: name,
            axis: AXIS_NAMES[axis],
            across: AXIS_NAMES[across],
            depth_cm: (j1 - j0).round(3),
            overlap_cm3: overlap_volume.round(3),
            cuts: cuts.length,
            boards: [[a, role_a, before_a, after_a], [b, role_b, before_b, after_b]].map { |board, role, before, after|
              summary = { id: board.entityID, role: role,
                          removed_cm3: (before[:volume_cm3] - after[:volume_cm3]).round(3),
                          manifold: after[:manifold], volume_cm3: after[:volume_cm3] }
                        .merge(shared_edit_result(board, shared[board.entityID]))
              params["verbose"] == true ? summary.merge(before: before, after: after) : summary
            }
          }
        }
      ensure
        fail_operation(model, own, name) unless committed
      end
    end

    # Box joint: alternating square fingers across the width of the joint.
    def create_finger_joint(params)
      build_joint(params, "create_finger_joint",
                  %w[board1_id board2_id], %w[fingers across],
                  %w[board1_id board2_id]) do |f, p|
        count = (p["fingers"] || 5).to_i
        raise "fingers must be at least 2" if count < 2

        width = (f[:a1] - f[:a0]) / count.to_f
        cuts = []
        (0...count).each do |i|
          u0 = f[:a0] + i * width
          # board1 keeps the even bands, board2 the odd ones, so between
          # them they fill the overlap exactly once.
          board = i.odd? ? f[:a] : f[:b]

          # Cut in from the board's own end, which in a corner is not on the
          # joint axis for both of them.
          own = f[:ends][board.entityID]
          if own && own[:axis] != f[:across]
            axis, plane = own[:axis], own[:plane]
          else
            axis, plane = f[:axis], f[:end_plane][board.entityID]
          end
          rest = ((0..2).to_a - [axis, f[:across]])[0]
          low, high = f[:overlap][:min], f[:overlap][:max]
          cuts << [board,
                   joint_rect(axis, f[:across], rest, plane,
                              u0, u0 + width, low[rest], high[rest]),
                   high[axis] - low[axis]]
        end
        cuts
      end
    end

    # Mortise and tenon: a rectangular socket in one board, and the matching
    # stub left on the other by cutting its four shoulders away.
    def create_mortise_tenon(params)
      build_joint(params, "create_mortise_tenon",
                  %w[mortise_id tenon_id], %w[width height across],
                  %w[tenon_id]) do |f, p|
        span_a = f[:a1] - f[:a0]
        span_t = f[:t1] - f[:t0]
        w = (p["width"]  || span_a / 2.0).to_f
        h = (p["height"] || span_t / 3.0).to_f

        if w <= 0 || w >= span_a
          raise "width must be between 0 and #{span_a.round(2)} cm, the joint's " \
                "extent across #{AXIS_NAMES[f[:across]]}"
        end
        if h <= 0 || h >= span_t
          raise "height must be between 0 and #{span_t.round(2)} cm, the joint's " \
                "extent across #{AXIS_NAMES[f[:through]]}"
        end

        # Centred on the overlap.
        ac = (f[:a0] + f[:a1]) / 2.0
        tc = (f[:t0] + f[:t1]) / 2.0
        u0 = ac - w / 2.0
        u1 = ac + w / 2.0
        v0 = tc - h / 2.0
        v1 = tc + h / 2.0

        mortise = f[:a]
        tenon   = f[:b]
        cuts = []
        # The socket, cut into the mortise board's end face.
        cuts << [mortise,
                 joint_rect(f[:axis], f[:across], f[:through],
                            f[:end_plane][mortise.entityID], u0, u1, v0, v1),
                 f[:depth]]
        # The four shoulders, cut off the tenon board, leaving the stub.
        [[f[:a0], f[:a1], f[:t0], v0],
         [f[:a0], f[:a1], v1, f[:t1]],
         [f[:a0], u0, v0, v1],
         [u1, f[:a1], v0, v1]].each do |s|
          next if (s[1] - s[0]).abs < 1e-9 || (s[3] - s[2]).abs < 1e-9
          cuts << [tenon,
                   joint_rect(f[:axis], f[:across], f[:through],
                              f[:end_plane][tenon.entityID], s[0], s[1], s[2], s[3]),
                   f[:depth]]
        end
        cuts
      end
    end

    # Through dovetail. The taper lies in the plane of the boards' faces, so
    # each waste region is still a flat profile pushed straight through the
    # thickness -- prismatic, and therefore no Pro requirement.
    def create_dovetail(params)
      build_joint(params, "create_dovetail",
                  %w[tail_id pin_id], %w[tails angle across],
                  %w[tail_id]) do |f, p|
        count = (p["tails"] || 2).to_i
        raise "tails must be at least 1" if count < 1
        angle = (p["angle"] || 10.0).to_f
        raise "angle must be between 0 and 45 degrees" if angle <= 0 || angle >= 45

        span  = f[:a1] - f[:a0]
        unit  = span / (2 * count + 1).to_f
        splay = f[:depth] * Math.tan(angle * Math::PI / 180.0)
        if splay >= unit
          raise "angle #{angle} splays the tails by #{splay.round(2)} cm over a " \
                "#{f[:depth].round(2)} cm joint, wider than the #{unit.round(2)} " \
                "cm spacing. Use a smaller angle or fewer tails."
        end

        tail_board = f[:a]
        pin_board  = f[:b]
        # Tails are narrow at the shoulder and wide at the tail board's own
        # end -- the flare is what stops the joint pulling apart.
        shoulder = f[:shoulder_plane][tail_board.entityID]
        tip      = f[:end_plane][tail_board.entityID]
        thickness = f[:t1] - f[:t0]
        tail_face = joint_face(tail_board, f[:overlap], f[:through])
        pin_face  = joint_face(pin_board, f[:overlap], f[:through])

        tails = (0...count).map do |k|
          lo_edge = f[:a0] + (2 * k + 1) * unit
          [lo_edge, lo_edge + unit]
        end

        # Waste between and outside the tails, taken off the tail board. The
        # profile lies on the board's face and is pushed through the full
        # thickness, so the taper stays a flat extrusion.
        regions = []
        prev = f[:a0]
        tails.each do |t|
          regions << [prev, t[0]]
          prev = t[1]
        end
        regions << [prev, f[:a1]]

        cuts = []
        regions.each_with_index do |r, i|
          next if (r[1] - r[0]).abs < 1e-9
          # A waste region narrows by the splay wherever it abuts a tail; the
          # two outer regions abut one on a single side only.
          e0 = (i == 0) ? r[0] : r[0] + splay
          e1 = (i == regions.length - 1) ? r[1] : r[1] - splay
          cuts << [tail_board,
                   joint_profile(f[:through], f[:axis], f[:across], tail_face,
                                 [[shoulder, r[0]], [tip, e0],
                                  [tip, e1], [shoulder, r[1]]]),
                   thickness]
        end

        # Sockets in the pin board, exactly the tail shapes.
        tails.each do |t|
          cuts << [pin_board,
                   joint_profile(f[:through], f[:axis], f[:across], pin_face,
                                 [[shoulder, t[0]], [tip, t[0] - splay],
                                  [tip, t[1] + splay], [shoulder, t[1]]]),
                   thickness]
        end
        cuts
      end
    end

    # create_dowel_joint({ "board1_id": 12, "board2_id": 13, "count": 3,
    #                      "diameter": 0.8, "depth_into_second": 3,
    #                      "through_first": true })
    #
    # A dowelled butt joint: the boards touch face to face rather than
    # overlap, so nothing is cut from the joint itself. Matching holes are
    # bored into both from the face they share, and one shared Dowel
    # definition is placed in each pair of holes.
    #
    # By hand that is a circle per hole pushed the right way, which is easy to
    # get backwards and puts the dowels outside the frame. Here every hole is
    # checked to remove exactly its own volume, and every dowel to sit exactly
    # where its holes are, before anything is committed.
    #
    # plug_diameter and plug_depth also counterbore board1's outer face over
    # each blind dowel and fill it with a flush plug of its own definition.
    def create_dowel_joint(params)
      name = "create_dowel_joint"
      model = Sketchup.active_model
      raise "No active model" unless model
      reject_unknown_params!(params, %w[board1_id board2_id count diameter depth_into_second
                                        depth_into_first through_first across plug_diameter
                                        plug_depth verbose all_instances make_unique], name)

      count = params["count"]
      unless count.is_a?(Numeric) && count == count.to_i && count >= 1
        raise "count must be a whole number of dowels, at least 1, got #{count.inspect}"
      end
      count = count.to_i
      diameter = dowel_length_param(params, "diameter", true)
      depth2 = dowel_length_param(params, "depth_into_second", true)
      depth1 = dowel_length_param(params, "depth_into_first", false)
      through = params["through_first"] == true
      if through && depth1
        raise "depth_into_first and through_first both say how deep board1 is " \
              "bored: through_first bores right through it, so leave depth_into_first out."
      end
      plug_diameter = dowel_length_param(params, "plug_diameter", false)
      plug_depth = dowel_length_param(params, "plug_depth", false)
      plugged = !(plug_diameter.nil? && plug_depth.nil?)
      if plugged
        unless plug_diameter && plug_depth
          raise "plug_diameter and plug_depth go together: pass both for plugs, or neither."
        end
        if through
          raise "Plugs cover blind dowels from board1's outer face, where through_first " \
                "brings the dowel ends out. Leave through_first out for plugs."
        end
        if plug_diameter <= diameter
          raise "plug_diameter must be wider than the dowel it covers, #{diameter} cm, " \
                "got #{plug_diameter}."
        end
      end

      a, b, shared, before_a, before_b = joint_boards(model, params, name, %w[board1_id board2_id])
      [[a, "board1"], [b, "board2"]].each do |board, role|
        plan = shared[board.entityID]
        next unless plan && plan[:instances]
        raise "#{name}: #{role} ##{board.entityID} is one of #{plan[:instances].length} " \
              "instances of '#{board.definition.name}'. Holes bored into it go into " \
              "every one, but the dowels go only into this joint. Pass make_unique: " \
              "true, or dowel each joint in turn."
      end
      contact = joint_contact_cm(a, b)
      axis = contact[:axis]
      plane = contact[:plane]
      box_a = world_bounds_cm(a)
      box_b = world_bounds_cm(b)
      thick_a = box_a[:max][axis] - box_a[:min][axis]
      thick_b = box_b[:max][axis] - box_b[:min][axis]
      # +1 when board2 lies on the high side of the shared face.
      toward_b = (box_b[:max][axis] - plane).abs < 1e-3 ? -1 : 1

      if through
        depth1 = thick_a
      else
        # Rounded to 0.1 mm so dowels from boards of one thickness share a
        # definition rather than differing in the last decimal.
        depth1 ||= [depth2, (thick_a * 2.0 / 3.0).round(2)].min
        if depth1 >= thick_a - 1e-6
          raise "depth_into_first of #{depth1.round(3)} cm would break out of board1, " \
                "which is #{thick_a.round(3)} cm thick along #{AXIS_NAMES[axis]}. " \
                "Bore less deep, or pass through_first: true for through-dowels."
        end
        if plugged && depth1 + plug_depth >= thick_a - 1e-6
          raise "A #{plug_depth} cm counterbore for the plugs would meet the " \
                "#{depth1.round(3)} cm dowel holes in board1, which is " \
                "#{thick_a.round(3)} cm thick along #{AXIS_NAMES[axis]}. Use a " \
                "shallower plug_depth or depth_into_first."
        end
      end
      if depth2 >= thick_b - 1e-6
        raise "depth_into_second of #{depth2.round(3)} cm would break out of board2, " \
              "which is #{thick_b.round(3)} cm long along #{AXIS_NAMES[axis]}."
      end

      others = (0..2).to_a - [axis]
      across = if params["across"]
                 idx = AXIS_NAMES.index(params["across"].to_s.downcase)
                 raise "across must be one of x, y, z" unless idx
                 if idx == axis
                   raise "across cannot be #{AXIS_NAMES[axis]}: that is the axis " \
                         "the dowels run along."
                 end
                 idx
               else
                 others.max_by { |i| contact[:max][i] - contact[:min][i] }
               end
      side = (others - [across])[0]
      span = contact[:max][across] - contact[:min][across]
      width = contact[:max][side] - contact[:min][side]
      pitch = span / count
      if diameter >= width
        raise "a #{diameter} cm dowel does not fit in the #{width.round(3)} cm the " \
              "boards share across #{AXIS_NAMES[side]}."
      end
      if diameter >= pitch
        raise "#{count} dowels of #{diameter} cm do not fit side by side in the " \
              "#{span.round(3)} cm the boards share across #{AXIS_NAMES[across]}. " \
              "Use fewer or thinner dowels."
      end

      radius = diameter / 2.0
      angles = (0...ROUND_SEGMENTS).map { |k| 2 * Math::PI * k / ROUND_SEGMENTS }
      area = 0.5 * ROUND_SEGMENTS * radius * radius * Math.sin(2 * Math::PI / ROUND_SEGMENTS)
      centre_side = (contact[:min][side] + contact[:max][side]) / 2.0
      centres = (0...count).map { |i| contact[:min][across] + (i + 0.5) * pitch }
      circles = lambda do |at, r|
        centres.map do |c|
          joint_profile(axis, across, side, at,
                        angles.map { |t| [c + r * Math.cos(t), centre_side + r * Math.sin(t)] })
        end
      end
      boxes = lambda do |r, low, len|
        centres.map do |c|
          lo = [0.0, 0.0, 0.0]
          hi = [0.0, 0.0, 0.0]
          lo[axis], hi[axis] = low, low + len
          lo[across], hi[across] = c - r, c + r
          lo[side], hi[side] = centre_side - r, centre_side + r
          { :min => lo, :max => hi }
        end
      end
      holes = circles.call(plane, radius)

      length = depth1 + depth2
      low = toward_b > 0 ? plane - depth1 : plane - depth2
      dowel_boxes = boxes.call(radius, low, length)

      plug_radius = plug_area = counterbores = nil
      plug_boxes = []
      if plugged
        plug_radius = plug_diameter / 2.0
        plug_area = area * (plug_radius / radius)**2
        if plug_diameter >= pitch
          raise "#{count} plugs of #{plug_diameter} cm do not fit side by side in the " \
                "#{span.round(3)} cm the boards share across #{AXIS_NAMES[across]}. " \
                "Use fewer dowels or a smaller plug_diameter."
        end
        if centre_side - plug_radius < box_a[:min][side] - 1e-6 ||
           centre_side + plug_radius > box_a[:max][side] + 1e-6 ||
           centres.first - plug_radius < box_a[:min][across] - 1e-6 ||
           centres.last + plug_radius > box_a[:max][across] + 1e-6
          raise "a #{plug_diameter} cm plug does not fit on board1's outer face: it " \
                "would run past the board's edge."
        end
        # board1 lies on the far side of the shared face from board2.
        outer = toward_b > 0 ? box_a[:min][axis] : box_a[:max][axis]
        counterbores = circles.call(outer, plug_radius)
        plug_boxes = boxes.call(plug_radius, toward_b > 0 ? outer : outer - plug_depth, plug_depth)
      end

      own = nil
      committed = false
      begin
        own = begin_operation(model, "MCP #{name}")
        [a, b].each { |board| shared[board.entityID] = apply_shared_edit_plan(board, shared[board.entityID]) }
        holes.each do |hole|
          apply_joint_cut(a, hole, depth1)
          apply_joint_cut(b, hole, depth2)
        end
        (counterbores || []).each { |counterbore| apply_joint_cut(a, counterbore, plug_depth) }

        container = a.parent.respond_to?(:entities) ? a.parent.entities : model.active_entities
        place = lambda do |definition, r, at|
          at.map do |box|
            origin = box[:min].dup
            origin[across] += r
            origin[side] += r
            add_dowel(container, definition, origin, axis, across, side)
          end
        end
        definition = dowel_definition(model, diameter, length)
        dowels = place.call(definition, radius, dowel_boxes)
        plug_definition = plugged ? dowel_definition(model, plug_diameter, plug_depth, "Dowel plug") : nil
        plugs = plugged ? place.call(plug_definition, plug_radius, plug_boxes) : []

        after_a = solid_stats(a)
        after_b = solid_stats(b)
        unless after_a[:manifold] && after_b[:manifold] &&
               after_a[:volume_cm3] && after_b[:volume_cm3]
          raise "Boring the holes left a board non-manifold, so they did not lie " \
                "cleanly on the face the boards share. The model was left unchanged."
        end

        # Each board loses exactly its holes, and each dowel sits exactly in
        # its pair. Together these are the volume identity -- dowels plus
        # bored boards come to the boards before -- with positions as well,
        # which volume alone does not see. Plugs count the same way against
        # their counterbores.
        [[a, "board1", before_a, after_a, depth1], [b, "board2", before_b, after_b, depth2]].each do |board, role, before, after, depth|
          expected = count * area * depth
          described = "#{count} holes of #{diameter} cm, #{depth.round(3)} cm deep"
          if plugged && board == a
            expected += count * plug_area * plug_depth
            described += ", and their counterbores of #{plug_diameter} cm, #{plug_depth} cm deep,"
          end
          removed = before[:volume_cm3] - after[:volume_cm3]
          next if (removed - expected).abs <= [expected * 0.001, 0.01].max
          raise "#{role} ##{board.entityID} lost #{removed.round(3)} cm3 where " \
                "#{described} are #{expected.round(3)} cm3. The holes went the wrong " \
                "way or missed the board. The model was left unchanged."
        end
        [[dowels, dowel_boxes, "dowel"], [plugs, plug_boxes, "plug"]].each do |parts, at_boxes, what|
          parts.zip(at_boxes).each do |part, box|
            at = world_bounds_cm(part)
            next if (0..2).all? { |i| (at[:min][i] - box[:min][i]).abs < 1e-3 && (at[:max][i] - box[:max][i]).abs < 1e-3 }
            raise "A #{what} came out at #{at[:min].map { |v| v.round(3) }}-" \
                  "#{at[:max].map { |v| v.round(3) }} rather than in its holes at " \
                  "#{box[:min].map { |v| v.round(3) }}-#{box[:max].map { |v| v.round(3) }}. " \
                  "The model was left unchanged."
          end
        end

        model.commit_operation if own
        committed = true

        dowel_cm3 = (area * length).round(3)
        result = {
          joint: name,
          axis: AXIS_NAMES[axis],
          across: AXIS_NAMES[across],
          count: count,
          diameter_cm: diameter,
          through_first: through,
          depth_into_first_cm: depth1.round(3),
          depth_into_second_cm: depth2.round(3),
          dowels: { definition: definition.name, length_cm: length.round(3),
                    volume_cm3: dowel_cm3, ids: dowels.map(&:entityID) },
          boards: [[a, "board1", before_a, after_a], [b, "board2", before_b, after_b]].map { |board, role, before, after|
            summary = { id: board.entityID, role: role,
                        removed_cm3: (before[:volume_cm3] - after[:volume_cm3]).round(3),
                        manifold: after[:manifold], volume_cm3: after[:volume_cm3] }
                      .merge(shared_edit_result(board, shared[board.entityID]))
            params["verbose"] == true ? summary.merge(before: before, after: after) : summary
          }
        }
        if plugged
          result[:plugs] = { definition: plug_definition.name, diameter_cm: plug_diameter,
                             depth_cm: plug_depth, volume_cm3: (plug_area * plug_depth).round(3),
                             ids: plugs.map(&:entityID) }
        end
        { success: true, result: result }
      ensure
        fail_operation(model, own, name) unless committed
      end
    end

    def dowel_length_param(params, key, required)
      value = params[key]
      if value.nil?
        raise "#{key} is required, in cm" if required
        return nil
      end
      unless value.is_a?(Numeric) && value.to_f.finite? && value > 0
        raise "#{key} must be a length in cm greater than 0, got #{value.inspect}"
      end
      value.to_f
    end

    # Where two butted boards touch: the axis square to the face they share,
    # where that face is, and its extent. They must share a face and no
    # volume, so a gap, an overlap and a touch along an edge are refused.
    def joint_contact_cm(a, b)
      ba = world_bounds_cm(a)
      bb = world_bounds_cm(b)
      min = (0..2).map { |i| [ba[:min][i], bb[:min][i]].max }
      max = (0..2).map { |i| [ba[:max][i], bb[:max][i]].min }
      gaps = (0..2).map { |i| max[i] - min[i] }
      described = "Board bounds (cm): #{ba[:min].map { |v| v.round(2) }}-" \
                  "#{ba[:max].map { |v| v.round(2) }} and " \
                  "#{bb[:min].map { |v| v.round(2) }}-#{bb[:max].map { |v| v.round(2) }}."

      if gaps.any? { |g| g < -1e-3 }
        raise "The two boards do not touch. A dowel joint butts the end of one " \
              "against a face of the other: move them together. #{described}"
      end
      touching = (0..2).select { |i| gaps[i].abs <= 1e-3 }
      if touching.empty?
        raise "The two boards overlap. A dowel joint butts them face to face with " \
              "nothing cut away, so move one back until they only touch. #{described}"
      end
      if touching.length > 1
        raise "The two boards meet only along an edge, with no face between them " \
              "to bore into. #{described}"
      end

      axis = touching[0]
      { :axis => axis, :plane => (min[axis] + max[axis]) / 2.0, :min => min, :max => max }
    end

    # One definition per size, so cut_list counts the dowels together and a
    # later joint with the same dowels reuses it. Drawn standing on its own
    # origin, centred on it, as the same polygon the holes are bored with.
    def dowel_definition(model, diameter_cm, length_cm, kind = "Dowel")
      label = "#{kind} #{cut_list_number((diameter_cm * 10).round(2))}x" \
              "#{cut_list_number((length_cm * 10).round(2))}mm"
      definition = model.definitions[label]
      if definition && definition.entities.length > 0
        bb = definition.bounds
        size = [bb.width, bb.height, bb.depth].map { |v| v.to_f * 2.54 }
        return definition if size.zip([diameter_cm, diameter_cm, length_cm]).all? { |s, w| (s - w).abs < 1e-3 }
        raise "A definition named '#{label}' already exists and is not a " \
              "#{diameter_cm} cm by #{length_cm.round(3)} cm #{kind.downcase}. Rename it first."
      end
      definition ||= model.definitions.add(label)

      r = diameter_cm / 2.0 / 2.54
      points = (0...ROUND_SEGMENTS).map do |k|
        t = 2 * Math::PI * k / ROUND_SEGMENTS
        [r * Math.cos(t), r * Math.sin(t), 0.0]
      end
      extrude_up(definition.entities.add_face(points), length_cm / 2.54)
      soften_facets(definition.entities)
      definition
    end

    # Stands a dowel on `origin_cm` along `axis`, its local x and y on
    # `across` and `side`. When those two make a left-handed set with `axis`,
    # y is flipped; the polygon is symmetric about x, so its corners still
    # land on the holes'.
    def add_dowel(entities, definition, origin_cm, axis, across, side)
      unit = lambda do |i, sign|
        v = [0, 0, 0]
        v[i] = sign
        Geom::Vector3d.new(*v)
      end
      right_handed = (side - across) % 3 == 1
      origin = Geom::Point3d.new(*origin_cm.map { |v| v / 2.54 })
      entities.add_instance(definition,
                            Geom::Transformation.axes(origin, unit.call(across, 1),
                                                      unit.call(side, right_handed ? 1 : -1),
                                                      unit.call(axis, 1)))
    end

    # ──────────────────────────────────────────────────────────────────
    # 3D text
    # ──────────────────────────────────────────────────────────────────
    #
    # Raised lettering -- house numbers, signage, labels. SketchUp builds the
    # glyph outlines itself via add_3d_text, so this is real letterforms with
    # curves and counters, not something assembled from points.
    #
    # Two things make it worth a tool rather than raw eval_ruby:
    #
    # 1. add_3d_text returns true/false, NOT the geometry it created. Call it
    #    on active_entities and the result is loose in the model with nothing
    #    identifying it. It has to be given its own group first.
    # 2. Standing text up on a wall means building an axes transform. Get the
    #    handedness wrong and the text comes out MIRRORED -- and a mirrored
    #    glyph has identical bounds, volume and face count to a correct one,
    #    so nothing but looking at it will tell you. The reading direction is
    #    derived here rather than left to the caller.

    # Outward direction the lettering faces, i.e. the side you read it from.
    TEXT_FACINGS = {
      "+x" => [1.0, 0.0, 0.0], "-x" => [-1.0, 0.0, 0.0],
      "+y" => [0.0, 1.0, 0.0], "-y" => [0.0, -1.0, 0.0],
      "+z" => [0.0, 0.0, 1.0], "-z" => [0.0, 0.0, -1.0]
    }.freeze

    def create_text(params)
      model = Sketchup.active_model
      raise "No active model" unless model

      reject_unknown_params!(params, %w[text position facing height depth sink
                                        font bold italic name], "create_text")

      text = params["text"].to_s
      raise "text must not be empty" if text.strip.empty?

      key = (params["facing"] || "+z").to_s.downcase.strip
      key = "+" + key unless key =~ /\A[-+]/
      normal = TEXT_FACINGS[key]
      unless normal
        raise "facing must be one of #{TEXT_FACINGS.keys.join(', ')} -- the " \
              "direction the lettering faces, which is the side you read it from"
      end

      height_cm = (params["height"] || 5.0).to_f
      raise "height must be greater than 0" unless height_cm > 0
      depth_cm = (params["depth"] || 0.3).to_f
      raise "depth must be greater than 0" unless depth_cm > 0

      # Bedded this far into the surface so the back face is buried rather than
      # coplanar with it. 0 restores the flush placement, which looks correct
      # in every measurement and flickers on screen.
      sink_cm = params.key?("sink") ? params["sink"].to_f : 0.05
      raise "sink must be 0 or more" if sink_cm < 0

      position = params["position"] || [0.0, 0.0, 0.0]
      unless position.is_a?(Array) && position.length == 3
        raise "position must be [x, y, z] in cm -- where the lettering is " \
              "centred on the surface it sits on"
      end

      font   = (params["font"] || "Arial").to_s
      bold   = params["bold"] ? true : false
      italic = params["italic"] ? true : false

      # Reading direction from the facing, so the caller cannot produce
      # mirrored text: with up fixed, right = up x facing is the only
      # right-handed choice.
      facing = Geom::Vector3d.new(normal[0], normal[1], normal[2])
      up = if normal[2].abs > 0.5
             Geom::Vector3d.new(0, 1, 0)   # lettering laid flat
           else
             Geom::Vector3d.new(0, 0, 1)   # lettering standing on a wall
           end
      right = up.cross(facing)

      own = nil
      committed = false
      group = nil
      begin
        own = begin_operation(model, "MCP create_text")
        group = model.active_entities.add_group
        group.name = (params["name"] || "text #{text}").to_s

        built = group.entities.add_3d_text(
          text, TextAlignLeft, font, bold, italic,
          height_cm / 2.54, 0.0, 0.0, true,
          # Long enough to stand `depth` proud AND reach `sink` behind the
          # surface, so the back face is buried rather than coplanar with it.
          (depth_cm + sink_cm) / 2.54)

        unless built && group.entities.grep(Sketchup::Face).length > 0
          raise "SketchUp could not build 3D text for #{text.inspect} in font " \
                "#{font.inspect}. The font may not be installed -- try Arial."
        end

        # add_3d_text lays the glyphs in the XY plane extruded along +Z. Move
        # that frame onto the surface: reading along `right`, up along `up`,
        # and growing outward along `facing`, with the glyphs centred on the
        # requested point.
        #
        # The back face is bedded slightly INTO the surface rather than laid
        # flush on it. Flush means two faces on one plane covering the same
        # area, which gives the depth buffer a tie to break -- so the lettering
        # flickers against the wall as the camera moves. Burying the back face
        # removes the tie. It is the same defect check_model looks for, and
        # this tool used to create one every time it ran.
        b = group.bounds
        cx = (b.min.x + b.max.x) / 2.0
        cy = (b.min.y + b.max.y) / 2.0
        px = position[0].to_f / 2.54
        py = position[1].to_f / 2.54
        pz = position[2].to_f / 2.54
        back = -sink_cm / 2.54   # along `facing`, so negative is into the surface

        origin = Geom::Point3d.new(px - cx * right.x - cy * up.x + back * facing.x,
                                   py - cx * right.y - cy * up.y + back * facing.y,
                                   pz - cx * right.z - cy * up.z + back * facing.z)
        group.transformation = Geom::Transformation.axes(origin, right, up, facing)

        stats = solid_stats(group)

        # The lettering must stand proud of the surface by `depth` and reach
        # `sink` behind it -- not straddle the surface the wrong way round, and
        # not sit flush.
        axis = normal.index { |v| v != 0.0 }
        sign = normal[axis]
        near_face = stats[:bounds_cm][:min][axis]
        far_face  = stats[:bounds_cm][:max][axis]
        at = position[axis].to_f
        lo = sign > 0 ? at - sink_cm : at - depth_cm
        hi = sign > 0 ? at + depth_cm : at + sink_cm
        if (near_face - lo).abs > 0.01 || (far_face - hi).abs > 0.01
          raise "The lettering did not land on the surface: it spans " \
                "#{near_face.round(2)}..#{far_face.round(2)} cm on " \
                "#{AXIS_NAMES[axis]} where #{lo.round(2)}..#{hi.round(2)} was " \
                "expected. The model was left unchanged."
        end

        model.commit_operation if own
        committed = true

        {
          success: true,
          result: {
            id: group.entityID,
            name: group.name,
            text: text,
            facing: key,
            height_cm: height_cm,
            depth_cm: depth_cm,
            sink_cm: sink_cm,
            font: font,
            solid: stats[:manifold],
            volume_cm3: stats[:volume_cm3],
            faces: stats[:faces],
            bounds_cm: stats[:bounds_cm]
          }
        }
      ensure
        fail_creation(model, own, "create_text", [group]) unless committed
      end
    end
    
    # ──────────────────────────────────────────────────────────────────
    # Phase B: batch & undo_last
    # ──────────────────────────────────────────────────────────────────

    # batch({ "calls": [{"tool": "eval_ruby", "args": {...}}, ...],
    #         "wrap_undo": true, "undo_name": "MCP batch", "stop_on_error": true })
    # Runs each sub-call inside ONE model.start_operation / commit_operation,
    # returning an array of per-call results. Any call that raises either
    # aborts the whole batch (stop_on_error) or is recorded as an error
    # entry and the batch continues.
    def batch(params)
      calls = Array(params["calls"])
      wrap_undo     = params["wrap_undo"] != false  # default true
      undo_name     = params["undo_name"] || "MCP batch"
      stop_on_error = params["stop_on_error"] != false
      # A batch is sent again when its reply is late, which would run a
      # script twice, and its time limit is the request's, not the script's.
      if calls.any? { |c| c.is_a?(Hash) && (c["tool"] || c[:tool]).to_s == "run_script" }
        raise "run_script can't run inside a batch. Call it on its own."
      end

      results = []
      model = Sketchup.active_model

      runner = lambda do
        calls.each_with_index do |call, i|
          begin
            tool_name = call["tool"] || call[:tool]
            args      = call["args"] || call[:args] || {}
            sub_req = {
              "jsonrpc" => "2.0",
              "method"  => "tools/call",
              "params"  => { "name" => tool_name, "arguments" => args },
              "id"      => "batch-#{i}"
            }
            resp = handle_tool_call(sub_req)
            if resp[:error] || resp["error"]
              err = resp[:error] || resp["error"]
              msg = err[:message] || err["message"]
              results << { index: i, success: false, error: msg }
              raise "batch[#{i}] failed: #{msg}" if stop_on_error
            else
              # The sub-response carries its payload twice, as JSON text and
              # as a Hash. Passing both on sent every result escaped, then
              # again, so keep one.
              payload = resp[:result]
              value = payload.key?(:structured) ? payload[:structured] : payload[:content][0][:text]
              results << { index: i, success: true, result: value }
            end
          rescue StandardError => e
            results << { index: i, success: false, error: e.message }
            raise if stop_on_error
          end
          # The operation is gone, so later calls would land outside it.
          raise results.last[:error] if @outer_aborted
        end
      end

      # Set aside an abort left by an earlier transaction, so that inside this
      # batch @outer_aborted means one of its calls aborted the operation.
      stale, @outer_aborted = @outer_aborted, nil
      joined = @outer_operation
      begin
        if wrap_undo && model
          # Inside a transaction this joins it, and a failure aborts it: there
          # is no undoing only this batch's calls.
          own = begin_operation(model, undo_name)
          outer, @outer_operation = @outer_operation, :batch
          committed = false
          begin
            runner.call
            model.commit_operation if own
            committed = true
          rescue StandardError => e
            return { success: false, error: e.message, result: { completed: results.size, results: results } }
          ensure
            unless @outer_aborted
              @outer_operation = outer
              fail_operation(model, own, "batch") unless committed
            end
          end
        else
          runner.call
        end
      ensure
        # An abort of the transaction this batch joined is its to report.
        @outer_aborted = stale unless @outer_aborted && joined
      end

      { success: true, result: { count: results.size, results: results } }
    end

    # undo_last({ "steps": 1 }) — undo N operations in active model
    def undo_last(params)
      steps = (params && params["steps"] || 1).to_i
      steps = 1 if steps < 1
      model = Sketchup.active_model
      raise "No active model" unless model
      # Sketchup::Model has start_operation / commit_operation /
      # abort_operation, but no undo_operation -- calling it raises
      # NoMethodError. The old rescue swallowed that and reported
      # "undone: 0", which reads as "nothing to undo" rather than "this has
      # never worked". Programmatic undo goes through the menu action.
      undone = 0
      errors = []

      steps.times do
        begin
          if model.respond_to?(:undo_operation)
            model.undo_operation
          else
            Sketchup.send_action("editUndo:")
          end
          undone += 1
        rescue StandardError => e
          errors << "#{e.class}: #{e.message}"
          break
        end
      end

      result = { undone: undone, requested: steps }
      # Surface the reason rather than silently under-reporting.
      result[:errors] = errors unless errors.empty?
      # send_action posts to SketchUp's UI queue rather than running inline, so
      # "requested" is what was asked for and dispatched -- the model may not
      # reflect it until the queue drains. Re-query if you need certainty.
      result[:dispatched_async] = true unless model.respond_to?(:undo_operation)
      { success: true, result: result }
    end

    # ──────────────────────────────────────────────────────────────────
    # Phase C: new capability tools
    # ──────────────────────────────────────────────────────────────────

    # measure({ "id": 12345 }) — bounds + position + material + class
    def measure(params)
      entity_id = (params["id"] || params["entity_id"]).to_i
      model = Sketchup.active_model
      raise "No active model" unless model
      entity = model.find_entity_by_id(entity_id)
      raise "No entity with id=#{entity_id}" unless entity

      { success: true, result: after_state(entity) }
    end

    # What measure reports. The tools that create or change an entity return
    # this too, so confirming an edit doesn't cost a measure round trip.
    def measure_data(entity)
      data = {
        id: entity.entityID,
        class: entity.class.name,
        valid: entity.valid?
      }
      if entity.respond_to?(:bounds)
        bb = entity.bounds
        data[:bounds_cm] = {
          min: bb.min.to_a.map { |v| (v.to_f / 0.393700787).round(3) },
          max: bb.max.to_a.map { |v| (v.to_f / 0.393700787).round(3) },
          size: [bb.width, bb.height, bb.depth].map { |v| (v.to_f / 0.393700787).round(3) }
        }
      end
      if entity.respond_to?(:transformation)
        o = entity.transformation.origin
        data[:position_cm] = o.to_a.map { |v| (v.to_f / 0.393700787).round(3) }
      end
      if entity.respond_to?(:material) && entity.material
        data[:material] = { name: entity.material.display_name, color: entity.material.color.to_a }
      end
      if entity.is_a?(Sketchup::ComponentInstance)
        data[:definition] = entity.definition.name
      elsif entity.is_a?(Sketchup::Group)
        data[:group_name] = entity.name
      end
      data
    end

    # measure_data, plus solid state where the entity can be a solid.
    def after_state(entity)
      data = measure_data(entity)
      if entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
        stats = solid_stats(entity)
        data[:manifold]   = stats[:manifold]
        data[:volume_cm3] = stats[:volume_cm3]
      end
      data
    end

    # Direction from the target to the eye, and the camera's up, for each
    # standard view. Front looks along +Y, as SketchUp's own Front view does.
    STANDARD_VIEWS = {
      "iso"    => [[1, -1, 1],  [0, 0, 1]],
      "front"  => [[0, -1, 0],  [0, 0, 1]],
      "back"   => [[0, 1, 0],   [0, 0, 1]],
      "left"   => [[-1, 0, 0],  [0, 0, 1]],
      "right"  => [[1, 0, 0],   [0, 0, 1]],
      "top"    => [[0, 0, 1],   [0, 1, 0]],
      "bottom" => [[0, 0, -1],  [0, 1, 0]]
    }

    # snapshot({ "width": 1600, "height": 1000, "camera": {...optional...},
    #            "view": "iso", "zoom": "extents" | "selection" | [ids],
    #            "antialias": true })
    # Renders to a temp PNG and returns the absolute path plus width/height.
    # Base64 encoding skipped by default (large payload).
    #
    # view and zoom frame the shot without any camera maths, and put the
    # user's camera back afterwards. camera, given alone, is left set.
    def snapshot(params)
      params ||= {}
      reject_unknown_params!(params, %w[width height camera antialias compression path view zoom], "snapshot")
      width  = (params["width"]  || 1600).to_i
      height = (params["height"] || 1000).to_i
      antialias = params["antialias"] != false
      compression = (params["compression"] || 0.9).to_f
      # Absolute, so the client finds the same file SketchUp wrote.
      path = File.expand_path(params["path"] || File.join(Dir.tmpdir, "sketchup_mcp_snapshot_#{Time.now.to_i}.png"))

      model = Sketchup.active_model
      view = model.active_view

      view_name = params["view"] && params["view"].to_s.downcase
      if view_name && !STANDARD_VIEWS.key?(view_name)
        raise "view must be one of #{STANDARD_VIEWS.keys.join(', ')}, got #{params['view'].inspect}"
      end
      if view_name && params["camera"]
        raise "Pass view or camera, not both: view sets the camera itself"
      end
      # Resolved before the camera moves, so a bad id changes nothing.
      zoom_to = params["zoom"].nil? ? nil : zoom_targets(model, params["zoom"])
      framed = view_name || !params["zoom"].nil?
      # write_image returns false, rather than raising, into a missing folder.
      begin
        FileUtils.mkdir_p(File.dirname(path))
      rescue SystemCallError => e
        raise "snapshot: could not create the folder for #{path} (#{e.message})"
      end
      saved = framed ? copy_camera(view.camera) : nil

      begin
        if params["camera"]
          cam_p = params["camera"]
          # Camera coordinates are centimetres, matching measure and the rest of
          # the tool boundary. Geom::Point3d takes inches, so convert. Previously
          # these were passed straight through as inches, which silently placed
          # the camera ~2.5x too close -- often inside the model, producing a
          # render of the inside of a wall with no indication anything was wrong.
          # Pass units: "in" to supply SketchUp internal units instead.
          to_inches = (cam_p["units"].to_s.downcase == "in") ? 1.0 : (1.0 / 2.54)
          eye    = point_from(cam_p["eye"], to_inches)    if cam_p["eye"]
          target = point_from(cam_p["target"], to_inches) if cam_p["target"]
          up_v   = Geom::Vector3d.new(*cam_p["up"])    if cam_p["up"]
          persp  = cam_p.fetch("perspective", true)
          fov    = cam_p["fov"] || 50.0
          if eye && target && up_v
            view.camera = Sketchup::Camera.new(eye, target, up_v, persp, fov)
          end
        end

        if framed
          # Elevations and plans are orthographic so they measure true. Zoom
          # without a view keeps the current camera's direction.
          if view_name
            direction, up = STANDARD_VIEWS[view_name]
            perspective = view_name == "iso"
            fov = 30.0
          else
            cam = view.camera
            direction = cam.eye.to_a.zip(cam.target.to_a).map { |e, t| e - t }
            up = cam.up.to_a
            perspective = cam.perspective?
            fov = perspective ? cam.fov : 30.0
          end
          boxes = (zoom_to || []).map(&:bounds)
          unless zoom_to
            # model.bounds counts hidden geometry, so a part shown alone came
            # out a speck in the middle of the frame (#127). One box, not one
            # per entity, so a model of loose edges stays quick to frame.
            seen = Geom::BoundingBox.new
            model.entities.each { |e| seen.add(e.bounds) if e.visible? && (e.layer.nil? || e.layer.visible?) }
            boxes = [seen]
          end
          corners = boxes.flat_map do |bb|
            bb.empty? ? [] : (0..7).map { |i| bb.corner(i).to_a }
          end
          corners = [[0.0, 0.0, 0.0]] if corners.empty?
          view.camera = framing_camera(corners, direction, up, perspective, fov, width.to_f / height)
        end

        unless view.write_image(path, width, height, antialias, compression) && File.exist?(path)
          raise "snapshot: SketchUp could not write the image to #{path}"
        end
      ensure
        view.camera = saved if saved
      end
      { success: true, result: { path: path, width: width, height: height } }
    end

    # How much wider than the subject the frame is: 5% clear on each side.
    FRAME_MARGIN = 1.1

    # A camera looking along -direction that fits the points to an image of
    # the given aspect (width / height), centred on them. View#zoom fits a
    # bounding sphere with a margin of its own, which left a row of parts or
    # a flat board a small strip in the middle of the image.
    def framing_camera(points, direction, up, perspective, fov, aspect)
      dot = lambda { |a, b| a[0] * b[0] + a[1] * b[1] + a[2] * b[2] }
      cross = lambda { |a, b| [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]] }
      unit = lambda { |a| l = Math.sqrt(dot[a, a]); a.map { |v| v / l } }
      d = unit[direction.map(&:to_f)]
      r = unit[cross[up.map(&:to_f), d]]
      u = cross[d, r]

      xs = points.map { |p| dot[p, r] }
      ys = points.map { |p| dot[p, u] }
      zs = points.map { |p| dot[p, d] }
      mid = lambda { |vs| (vs.min + vs.max) / 2.0 }
      target = (0..2).map { |i| r[i] * mid[xs] + u[i] * mid[ys] + d[i] * mid[zs] }

      if perspective
        # SketchUp's fov is the vertical angle; the image's aspect sets the rest.
        tan_v = Math.tan(fov * Math::PI / 360) / FRAME_MARGIN
        tan_h = tan_v * aspect
        # Near corners draw bigger than far ones, so aiming at the middle of
        # the box left it low and to one side (#127). Back off until the
        # tighter axis just fits both ways, then slide the eye across until
        # the subject's edges sit equally far from each side of the image.
        reach = lambda do |cs, tan|
          (cs.zip(zs).map { |c, z| c + tan * z }.max + cs.zip(zs).map { |c, z| tan * z - c }.max) / (2 * tan)
        end
        ez = [reach[xs, tan_h], reach[ys, tan_v], zs.max + 1.0].max
        centre = lambda do |cs|
          lo, hi = cs.min, cs.max
          60.times do
            m = (lo + hi) / 2.0
            seen = cs.zip(zs).map { |c, z| (c - m) / (ez - z) }
            seen.max + seen.min > 0 ? lo = m : hi = m
          end
          (lo + hi) / 2.0
        end
        ex, ey = centre[xs], centre[ys]
        eye = (0..2).map { |i| r[i] * ex + u[i] * ey + d[i] * ez }
        target = (0..2).map { |i| eye[i] - d[i] * (ez - mid[zs]) }
      else
        # Far enough back that the near clipping plane cuts nothing.
        distance = [xs.max - xs.min, ys.max - ys.min, zs.max - zs.min, 100.0].max * 2
        eye = (0..2).map { |i| target[i] + d[i] * distance }
      end

      camera = Sketchup::Camera.new(Geom::Point3d.new(*eye), Geom::Point3d.new(*target),
                                    Geom::Vector3d.new(*u), perspective, fov)
      unless perspective
        span = [ys.max - ys.min, (xs.max - xs.min) / aspect].max
        camera.height = [span * FRAME_MARGIN, 1.0].max
      end
      camera
    end

    # What a snapshot zooms to: nil for the whole model, else the entities.
    def zoom_targets(model, zoom)
      return nil if zoom == "extents"
      if zoom == "selection"
        picked = model.selection.to_a
        raise "zoom is \"selection\" but nothing is selected" if picked.empty?
        return picked
      end
      unless zoom.is_a?(Array) && !zoom.empty?
        raise "zoom must be \"extents\", \"selection\" or a list of entity ids, got #{zoom.inspect}"
      end
      zoom.map do |raw|
        id = raw.to_s.gsub('"', '')
        entity = model.find_entity_by_id(id.to_i)
        unless entity && entity.respond_to?(:bounds)
          raise "zoom: entity ##{id} not found, so the frame would not show it"
        end
        entity
      end
    end

    # A detached copy: View#camera is live, so holding it would not keep the
    # old view once the camera moves.
    def copy_camera(camera)
      fov = camera.perspective? ? camera.fov : 30.0
      copy = Sketchup::Camera.new(camera.eye, camera.target, camera.up, camera.perspective?, fov)
      copy.height = camera.height unless camera.perspective?
      copy
    end

    # list_definitions({ "name_match": "Sofa", "include_bounds": true })
    def list_definitions(params)
      params ||= {}
      model = Sketchup.active_model
      raise "No active model" unless model
      match = params["name_match"]
      include_bounds = params["include_bounds"] != false

      results = model.definitions.map do |d|
        entry = {
          name: d.name,
          guid: (d.guid rescue nil),
          instance_count: d.count_instances,
          # Every entry here is a ComponentDefinition, groups' and images'
          # included, so the class says nothing.
          is_component: !(d.group? || d.image?)
        }
        if include_bounds
          bb = d.bounds
          entry[:bounds_cm] = {
            size: [bb.width, bb.height, bb.depth].map { |v| (v.to_f / 0.393700787).round(3) }
          }
        end
        entry
      end

      if match && !match.empty?
        rx = Regexp.new(match, Regexp::IGNORECASE)
        # Regexp#match? is Ruby 2.4+; SketchUp 2017 runs 2.2.4. =~ is equivalent
        # here -- only truthiness is used -- and works on every version.
        results = results.select { |e| rx =~ e[:name].to_s }
      end

      { success: true, result: { count: results.size, definitions: results } }
    end

    # list_instances({ "definition_name": "Single Sofa", "limit": 200,
    #                  "bounds": { "min": [x,y,z], "max": [x,y,z] } })
    def list_instances(params)
      params ||= {}
      model = Sketchup.active_model
      raise "No active model" unless model
      want_def = params["definition_name"]
      limit = (params["limit"] || 500).to_i
      bb_filter = bb_filter_inches(params["bounds"])

      collected = []
      walker = lambda do |ents|
        ents.each do |e|
          break if collected.size >= limit
          case e
          when Sketchup::ComponentInstance
            if !want_def || e.definition.name == want_def
              bb = e.bounds
              if pass_bb_filter?(bb, bb_filter)
                collected << {
                  id: e.entityID,
                  definition: e.definition.name,
                  position_cm: e.transformation.origin.to_a.map { |v| (v.to_f / 0.393700787).round(3) },
                  bounds_min_cm: bb.min.to_a.map { |v| (v.to_f / 0.393700787).round(3) },
                  bounds_max_cm: bb.max.to_a.map { |v| (v.to_f / 0.393700787).round(3) }
                }
              end
            end
          when Sketchup::Group
            if !want_def || e.name == want_def
              bb = e.bounds
              if pass_bb_filter?(bb, bb_filter)
                collected << {
                  id: e.entityID,
                  group_name: e.name,
                  bounds_min_cm: bb.min.to_a.map { |v| (v.to_f / 0.393700787).round(3) },
                  bounds_max_cm: bb.max.to_a.map { |v| (v.to_f / 0.393700787).round(3) }
                }
              end
            end
          end
        end
      end
      walker.call(model.entities)

      { success: true, result: { count: collected.size, instances: collected, truncated: collected.size >= limit } }
    end

    # The bounds filter arrives in centimetres; SketchUp's bounds are inches.
    # Checked before the walk, so a malformed filter is refused even when
    # there is nothing to test it against.
    def bb_filter_inches(filter)
      return nil if filter.nil?
      min, max = filter.is_a?(Hash) ? [filter["min"], filter["max"]] : []
      valid = [min, max].all? do |p|
        p.is_a?(Array) && p.length == 3 && p.all? { |v| v.is_a?(Numeric) }
      end
      raise "list_instances: bounds must be {\"min\": [x,y,z], \"max\": [x,y,z]} " \
            "in centimetres, got #{filter.inspect}" unless valid
      [min.map { |v| v / 2.54 }, max.map { |v| v / 2.54 }]
    end

    def pass_bb_filter?(bb, filter)
      return true unless filter
      min, max = filter
      !(bb.max.x < min[0] || bb.min.x > max[0] ||
        bb.max.y < min[1] || bb.min.y > max[1] ||
        bb.max.z < min[2] || bb.min.z > max[2])
    end

    # select({ "ids": [1234, 5678] }) — replaces current selection
    def select_entities(params)
      params ||= {}
      model = Sketchup.active_model
      raise "No active model" unless model
      ids = Array(params["ids"]).map(&:to_i)
      model.selection.clear
      resolved = ids.map { |i| model.find_entity_by_id(i) }.compact
      model.selection.add(resolved)
      { success: true, result: { requested: ids.size, selected: resolved.size, missing: ids.size - resolved.size } }
    end

    # units_info — expose length unit + conversion factors so the client
    # never has to guess inches vs cm.
    def units_info(params)
      model = Sketchup.active_model
      raise "No active model" unless model
      opts = model.options["UnitsOptions"]
      names = { 0 => "inches", 1 => "feet", 2 => "mm", 3 => "cm", 4 => "m" }
      {
        success: true,
        result: {
          length_unit_code: opts["LengthUnit"],
          length_unit_name: names[opts["LengthUnit"]] || "unknown",
          inches_per_cm: 1.cm.to_f,
          cm_per_inch: (1.0 / 1.cm.to_f),
          model_title: model.title,
          model_path: model.path
        }
      }
    end

    # ──────────────────────────────────────────────────────────────────
    # Cut list, and checking a build against a saved .skp
    # ──────────────────────────────────────────────────────────────────
    #
    # A part is a group or component instance with faces of its own. One that
    # holds only other containers is an assembly, walked through rather than
    # listed. A part's own sub-containers -- hardware in a board -- are parts too.

    # Units per inch, and the decimal places a row is rounded to.
    CUT_LIST_UNITS = { "mm" => [25.4, 1], "cm" => [2.54, 2], "in" => [1.0, 3] }.freeze

    def container_entities(e)
      e.is_a?(Sketchup::Group) ? e.entities : e.definition.entities
    end

    # The entities a cut list walks, and the transform of the context holding
    # them. find_entity_by_id gives a container but not the path to it, so an
    # id is found by walking down from the model.
    def cut_list_scope(model, container_id)
      return [model.entities, Geom::Transformation.new] if container_id.nil?

      id = container_id.to_i
      search = lambda do |entities, transform|
        entities.each do |e|
          next unless e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)
          return [[e], transform] if e.entityID == id
          found = search.call(container_entities(e), transform * e.transformation)
          return found if found
        end
        nil
      end
      search.call(model.entities, Geom::Transformation.new) or
        raise "No group or component with id=#{container_id} in the model"
    end

    # Every part under `entities`, with what was walked to find them. Faces
    # inside a component are counted once per instance, as they are built.
    def survey(entities, transform)
      out = { :parts => [], :groups => 0, :instances => 0, :faces => 0,
              :loose_faces => 0, :bounds => Geom::BoundingBox.new }
      walk = lambda do |ents, t, material, top|
        ents.each do |e|
          if e.is_a?(Sketchup::Face)
            out[:faces] += 1
            out[:loose_faces] += 1 if top
            e.vertices.each { |v| out[:bounds].add(v.position.transform(t)) }
          elsif e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)
            out[e.is_a?(Sketchup::Group) ? :groups : :instances] += 1
            world = t * e.transformation
            painted = e.material || material
            inner = container_entities(e)
            faces = inner.grep(Sketchup::Face)
            unless faces.empty?
              out[:parts] << { :entity => e, :faces => faces, :transform => world, :material => painted }
            end
            walk.call(inner, world, painted, false)
          end
        end
      end
      walk.call(entities, transform, nil, true)
      out
    end

    # In "part" axes a rotated board still reads as its own length, width and
    # thickness; "world" measures it as it sits, which a rotation inflates.
    def part_size_inches(part, axes)
      t = part[:transform]
      bb = Geom::BoundingBox.new
      if axes == "world"
        part[:faces].each { |f| f.vertices.each { |v| bb.add(v.position.transform(t)) } }
        return [bb.width, bb.height, bb.depth].map { |v| v.to_f }
      end
      part[:faces].each { |f| bb.add(f.bounds) }
      # BoundingBox#height is Y and #depth is Z.
      scale = [X_AXIS, Y_AXIS, Z_AXIS].map { |a| a.transform(t).length.to_f }
      [bb.width.to_f * scale[0], bb.height.to_f * scale[1], bb.depth.to_f * scale[2]]
    end

    # `renamed` maps a definition's entityID to the name to report instead.
    def part_name(e, renamed = {})
      name = e.name.to_s
      if name.empty? && e.is_a?(Sketchup::ComponentInstance)
        name = renamed[e.definition.entityID] || e.definition.name.to_s
      end
      name
    end

    # A face's own paint wins over the container's, as SketchUp draws it.
    def part_material(part)
      names = part[:faces].map { |f| m = f.material || part[:material]; m && m.display_name }.compact.uniq
      names.length > 1 ? "mixed" : names.first
    end

    def cut_list_number(v)
      v == v.round ? v.round.to_s : v.to_s
    end

    # Parts grouped by name, material and size, dimensions largest first.
    def cut_list_rows(parts, axes, units, renamed = {})
      per_inch, places = CUT_LIST_UNITS[units]
      rows = {}
      parts.each do |part|
        dims = part_size_inches(part, axes).map { |v| (v * per_inch).round(places) }.sort.reverse
        name = part_name(part[:entity], renamed)
        material = part_material(part)
        row = rows[[name, dims, material]] ||= {
          :quantity => 0, :name => name, :length => dims[0], :width => dims[1],
          :thickness => dims[2], :material => material, :ids => []
        }
        row[:quantity] += 1
        row[:ids] << part[:entity].entityID
      end
      rows.values.each do |r|
        size = [r[:length], r[:width], r[:thickness]].map { |v| cut_list_number(v) }.join(" × ")
        r[:label] = "#{r[:quantity]} × #{r[:name].empty? ? '(unnamed)' : r[:name]}: #{size} #{units}"
        r[:label] += " (#{r[:material]})" if r[:material]
      end
      rows.values.sort_by { |r| [r[:name], -r[:length], -r[:width], -r[:thickness], r[:material].to_s] }
    end

    # A closed solid: every edge of the part's own faces bounds exactly two of
    # them. A flat figure, such as the template's scale figure, or an open
    # shell fails. Group#manifold? isn't enough because it also fails a board
    # holding hardware in a sub-group, which is still a part.
    def solid_part?(part)
      closed_shell?(part[:faces])
    end

    def closed_shell?(faces)
      edges = faces.map { |f| f.edges }.flatten.uniq
      !edges.empty? && edges.all? { |e| e.faces.length == 2 }
    end

    def solid_container?(e)
      (e.manifold? rescue false) || closed_shell?(container_entities(e).grep(Sketchup::Face))
    end

    CUT_LIST_FORMATS = %w[json markdown csv].freeze
    # Each stock length is a separate fill of every piece.
    MAX_STOCK_LENGTHS = 20

    # Stock lengths and kerf, in the cut list's units.
    def cut_list_stock_params(params)
      lengths = params["stock_lengths"]
      kerf = params["kerf"]
      return [nil, nil] if lengths.nil? && kerf.nil?
      raise "cut_list: kerf needs stock_lengths" if lengths.nil?
      valid = lengths.is_a?(Array) && !lengths.empty? && lengths.length <= MAX_STOCK_LENGTHS &&
              lengths.all? { |v| v.is_a?(Numeric) && v > 0 }
      raise "cut_list: stock_lengths must be a list of 1 to #{MAX_STOCK_LENGTHS} positive lengths, "             "got #{lengths.inspect}" unless valid
      kerf = 0 if kerf.nil?
      raise "cut_list: kerf must be a length of 0 or more, got #{kerf.inspect}" unless kerf.is_a?(Numeric) && kerf >= 0
      [lengths.map { |v| v.to_f }.uniq.sort, kerf.to_f]
    end

    # First-fit decreasing, opening each new board at `open_length`, or at
    # `longest` for a piece too long for that. Kerf is charged between
    # pieces, not at the board's ends.
    def cut_list_fill(pieces, open_length, longest, kerf)
      boards = []
      pieces.each do |p|
        board = boards.find { |b| b[:used] + (b[:cuts].empty? ? 0 : kerf) + p[:length] <= b[:capacity] + 1e-6 }
        unless board
          board = { :capacity => p[:length] <= open_length + 1e-6 ? open_length : longest, :used => 0.0, :cuts => [] }
          boards << board
        end
        board[:used] += (board[:cuts].empty? ? 0 : kerf) + p[:length]
        board[:cuts] << p[:length]
      end
      boards
    end

    # A first-fit fill for each stock length to open boards at, each board
    # then cut down to the shortest length that holds what was put on it,
    # and whichever buys the least length.
    def cut_list_plan(pieces, stock_lengths, kerf, places)
      longest = stock_lengths.last
      too_long = {}
      fits = []
      pieces.sort_by { |p| -p[:length] }.each do |p|
        if p[:length] > longest + 1e-6
          (too_long[p[:length]] ||= []) << p[:id]
        else
          fits << p
        end
      end
      boards = stock_lengths.map do |open_length|
        cut_list_fill(fits, open_length, longest, kerf).each do |b|
          b[:length] = stock_lengths.find { |s| s >= b[:used] - 1e-6 }
        end
      end.min_by { |bs| [bs.inject(0.0) { |s, b| s + b[:length] }, bs.length] }
      grouped = {}
      boards.each do |b|
        length = b[:length]
        entry = grouped[[length, b[:cuts]]] ||= {
          :length => length, :count => 0, :cuts => b[:cuts], :offcut => (length - b[:used]).round(places)
        }
        entry[:count] += 1
      end
      plan = grouped.values.sort_by { |b| [-b[:length], -b[:count], b[:cuts].map { |c| -c }] }
      buy = {}
      plan.each { |b| buy[b[:length]] = (buy[b[:length]] || 0) + b[:count] }
      bought = plan.inject(0.0) { |s, b| s + b[:length] * b[:count] }
      cut = fits.inject(0.0) { |s, p| s + p[:length] }
      {
        :buy => buy.map { |l, n| { :length => l, :count => n } }.sort_by { |b| -b[:length] },
        :bought_length => bought.round(places),
        :waste => (bought - cut).round(places),
        :waste_percent => bought > 0 ? ((bought - cut) / bought * 100).round(1) : 0.0,
        :boards => plan,
        :too_long => too_long.map { |l, ids| { :length => l, :ids => ids } }
      }
    end

    # Rows grouped by section (width × thickness) and material, with the
    # length to buy, and a cutting plan when stock lengths are given.
    def cut_list_stock(rows, units, stock_lengths, kerf)
      per_inch, places = CUT_LIST_UNITS[units]
      sections = {}
      rows.each do |r|
        s = sections[[r[:width], r[:thickness], r[:material]]] ||= {
          :section => "#{cut_list_number(r[:width])} × #{cut_list_number(r[:thickness])}",
          :width => r[:width], :thickness => r[:thickness], :material => r[:material], :pieces => []
        }
        r[:ids].each { |id| s[:pieces] << { :length => r[:length], :id => id } }
      end
      sections.values.sort_by { |s| [-s[:thickness], -s[:width], s[:material].to_s] }.map do |s|
        total = s[:pieces].inject(0.0) { |sum, p| sum + p[:length] }
        entry = {
          :section => s[:section], :width => s[:width], :thickness => s[:thickness],
          :material => s[:material], :pieces => s[:pieces].length, :total_length => total.round(places),
          :linear_m => (total / per_inch * 0.0254).round(3)
        }
        entry.merge!(cut_list_plan(s[:pieces], stock_lengths, kerf, places)) if stock_lengths
        entry
      end
    end

    # Names come from the model, so a cell can't break the table or carry
    # markup: control characters flattened, then a backslash before anything
    # that would close a cell or open a tag, code span or link.
    def markdown_cell(v)
      return cut_list_number(v) if v.is_a?(Numeric)
      v.to_s.gsub(/[[:cntrl:]]+/, " ").gsub(/[\\|`\[\]<>]/) { |c| "\\#{c}" }
    end

    # Text cells are always quoted, with control characters flattened, and
    # one a spreadsheet would read as a formula gets an apostrophe in front.
    def csv_cell(v)
      return cut_list_number(v) if v.is_a?(Numeric)
      text = v.to_s.gsub(/[[:cntrl:]]+/, " ")
      text = "'#{text}" if text =~ /\A\s*[=+\-@]/
      "\"#{text.gsub('"', '""')}\""
    end

    def cut_list_buy_text(s)
      s[:buy].map { |b| "#{b[:count]} × #{cut_list_number(b[:length])}" }.join(", ")
    end

    def cut_list_markdown(r)
      u = r[:units]
      lines = []
      table = lambda do |header, body|
        lines << "| #{header.join(' | ')} |"
        lines << "|#{header.map { '---' }.join('|')}|"
        body.each { |cells| lines << "| #{cells.map { |c| markdown_cell(c) }.join(' | ')} |" }
        lines << ""
      end
      part_cells = lambda do |row|
        [row[:quantity], row[:name].empty? ? "(unnamed)" : row[:name], row[:length], row[:width], row[:thickness], row[:material]]
      end
      part_header = ["Qty", "Part", "Length (#{u})", "Width (#{u})", "Thickness (#{u})", "Material"]

      lines << "## Parts" << ""
      table.call(part_header, r[:rows].map { |row| part_cells.call(row) })
      unless r[:not_solid].empty?
        lines << "## Not solid" << "" << "Not closed solids, so left out of the parts and the stock." << ""
        table.call(part_header, r[:not_solid].map { |row| part_cells.call(row) })
      end
      lines << "Loose faces outside any part: #{r[:loose_faces]}." << "" if r[:loose_faces] > 0

      planned = r.key?(:stock_lengths)
      lines << "## Stock" << ""
      lines << "Stock lengths #{r[:stock_lengths].map { |v| cut_list_number(v) }.join(', ')} #{u}, kerf #{cut_list_number(r[:kerf])} #{u}." << "" if planned
      header = ["Section (#{u})", "Material", "Pieces", "Total (#{u})", "Linear m"]
      header += ["Buy", "Waste (#{u})", "Waste %"] if planned
      table.call(header, r[:stock].map do |s|
        cells = [s[:section], s[:material], s[:pieces], s[:total_length], s[:linear_m]]
        cells += [cut_list_buy_text(s), s[:waste], s[:waste_percent]] if planned
        cells
      end)
      if planned
        lines << "## Cutting plan" << ""
        r[:stock].each do |s|
          name = [s[:section], s[:material]].compact.join(" ")
          s[:boards].each do |b|
            cuts = b[:cuts].map { |c| cut_list_number(c) }.join(", ")
            lines << "- #{markdown_cell(name)}: #{b[:count]} × #{cut_list_number(b[:length])}: #{cuts} (offcut #{cut_list_number(b[:offcut])})"
          end
          s[:too_long].each do |t|
            lines << "- #{markdown_cell(name)}: #{t[:ids].length} × #{cut_list_number(t[:length])} is longer than any stock length"
          end
        end
        lines << ""
      end
      lines.join("\n")
    end

    # Blocks separated by a blank line: parts, stock, and the cutting plan.
    def cut_list_csv(r)
      u = r[:units]
      planned = r.key?(:stock_lengths)
      blocks = []
      parts = [["quantity", "name", "length_#{u}", "width_#{u}", "thickness_#{u}", "material", "solid"]]
      r[:rows].each { |row| parts << [row[:quantity], row[:name], row[:length], row[:width], row[:thickness], row[:material], "yes"] }
      r[:not_solid].each { |row| parts << [row[:quantity], row[:name], row[:length], row[:width], row[:thickness], row[:material], "no"] }
      blocks << parts
      header = ["section_#{u}", "material", "pieces", "total_#{u}", "linear_m"]
      header += ["buy", "waste_#{u}", "waste_percent"] if planned
      stock = [header]
      r[:stock].each do |s|
        cells = [s[:section], s[:material], s[:pieces], s[:total_length], s[:linear_m]]
        cells += [cut_list_buy_text(s), s[:waste], s[:waste_percent]] if planned
        stock << cells
      end
      blocks << stock
      if planned
        plan = [["section_#{u}", "material", "stock_#{u}", "count", "cuts_#{u}", "offcut_#{u}"]]
        r[:stock].each do |s|
          s[:boards].each do |b|
            plan << [s[:section], s[:material], b[:length], b[:count], b[:cuts].map { |c| cut_list_number(c) }.join(" "), b[:offcut]]
          end
          s[:too_long].each { |t| plan << [s[:section], s[:material], "too long", t[:ids].length, cut_list_number(t[:length]), ""] }
        end
        blocks << plan
      end
      blocks.map { |rows| rows.map { |cells| cells.map { |c| csv_cell(c) }.join(",") }.join("\n") }.join("\n\n") + "\n"
    end

    # cut_list({ "container_id": 123, "units": "mm", "axes": "part", "format": "markdown",
    #            "stock_lengths": [2400, 3000], "kerf": 3 })
    def cut_list(params)
      params ||= {}
      reject_unknown_params!(params, %w[container_id units axes format stock_lengths kerf], "cut_list")
      model = Sketchup.active_model
      raise "No active model" unless model

      units = (params["units"] || "mm").to_s.downcase
      raise "cut_list: units must be one of #{CUT_LIST_UNITS.keys.join(', ')}" unless CUT_LIST_UNITS.key?(units)
      axes = (params["axes"] || "part").to_s.downcase
      raise "cut_list: axes must be part or world" unless %w[part world].include?(axes)
      format = (params["format"] || "json").to_s.downcase
      raise "cut_list: format must be one of #{CUT_LIST_FORMATS.join(', ')}" unless CUT_LIST_FORMATS.include?(format)
      stock_lengths, kerf = cut_list_stock_params(params)

      entities, transform = cut_list_scope(model, params["container_id"])
      found = survey(entities, transform)
      solid, not_solid = found[:parts].partition { |p| solid_part?(p) }
      rows = cut_list_rows(solid, axes, units)
      result = {
        units: units, axes: axes, part_count: solid.length,
        rows: rows, not_solid: cut_list_rows(not_solid, axes, units),
        stock: cut_list_stock(rows, units, stock_lengths, kerf), loose_faces: found[:loose_faces]
      }
      if stock_lengths
        result[:stock_lengths] = stock_lengths
        result[:kerf] = kerf
      end
      unless format == "json"
        text = format == "csv" ? cut_list_csv(result) : cut_list_markdown(result)
        result = { units: units, axes: axes, format: format, part_count: solid.length, text: text }
      end
      { success: true, result: result }
    end

    # Drop what definitions.load brought in, and nothing else. DefinitionList
    # #remove doesn't exist on 2017 and purge_unused takes every unused
    # definition, so the user's unused ones are held by a temporary instance
    # meanwhile (docs/sketchup-make-2017.md).
    def remove_loaded(model, kept_definitions, kept_materials, kept_layers)
      defs = model.definitions
      added = defs.reject { |d| kept_definitions.include?(d.entityID) }
      unless added.empty?
        holders = defs.select do |d|
          kept_definitions.include?(d.entityID) && d.count_instances == 0 && !d.group? && !d.image?
        end.map { |d| model.entities.add_instance(d, Geom::Transformation.new) }
        # One purge can leave definitions that were used only inside another
        # it removed.
        begin
          loop do
            before = defs.length
            defs.purge_unused
            break if defs.length == before
          end
        ensure
          holders.each { |h| h.erase! if h.valid? }
        end
      end

      materials = model.materials.reject { |m| kept_materials.include?(m.name) }
      materials.each { |m| model.materials.remove(m) }
      layers = model.layers.reject { |l| kept_layers.include?(l.name) }
      layers.each { |l| model.layers.remove(l) } if model.layers.respond_to?(:remove)

      left = added.select { |d| d.valid? }
      {
        definitions_removed: added.length - left.length,
        materials_removed: materials.length,
        layers_removed: model.layers.respond_to?(:remove) ? layers.length : 0,
        left_in_model: left.map { |d| d.name }
      }
    end

    def bounds_mm(bb)
      return nil if bb.empty?
      { min: bb.min.to_a.map { |v| (v.to_f * 25.4).round(1) },
        max: bb.max.to_a.map { |v| (v.to_f * 25.4).round(1) } }
    end

    # A .skp opens with two UTF-16LE strings, each after FF FE FF and a
    # length byte -- "SketchUp Model", then the version, "{17.2.2555}" --
    # and then the model's GUID, its only copy in the file.
    def give_skp_new_guid(path)
      magic = "\xFF\xFE\xFF\x0E".b + "SketchUp Model".encode("UTF-16LE").b
      head = File.binread(path, 256) || ""
      at = magic.bytesize
      unless head.start_with?(magic) && head.byteslice(at, 3) == "\xFF\xFE\xFF".b &&
             head.getbyte(at + 3) && head.getbyte(at + 3) < 0xFF
        raise "compare_skp: #{path} doesn't start like a SketchUp file, so its copy can't be given a GUID of its own"
      end
      at += 4 + 2 * head.getbyte(at + 3)
      raise "compare_skp: #{path} is cut short" if head.bytesize < at + 16
      guid = Random.new.bytes(16)
      guid.setbyte(7, (guid.getbyte(7) & 0x0F) | 0x40) # version 4, stored little-endian
      guid.setbyte(8, (guid.getbyte(8) & 0x3F) | 0x80)
      File.open(path, "r+b") do |f|
        f.seek(at)
        f.write(guid)
      end
    end

    # compare_skp({ "path": "C:/builds/bench.skp", "container_id": 123 })
    def compare_skp(params)
      params ||= {}
      reject_unknown_params!(params, %w[path container_id], "compare_skp")
      model = Sketchup.active_model
      raise "No active model" unless model

      path = params["path"].to_s
      raise "compare_skp: path is required" if path.empty?
      path = File.expand_path(path)
      raise "compare_skp: no file at #{path}" unless File.file?(path)
      raise "compare_skp: #{path} is not a .skp file" unless File.extname(path).downcase == ".skp"

      entities, transform = cut_list_scope(model, params["container_id"])
      here = survey(entities, transform)
      here_rows = cut_list_rows(here[:parts], "part", "mm")

      kept_definitions = model.definitions.map { |d| d.entityID }
      kept_materials = model.materials.map { |m| m.name }
      kept_layers = model.layers.map { |l| l.name }
      there = nil
      there_rows = nil
      cleanup = nil
      # SketchUp won't load the open model's own file into itself, which is
      # just what's wanted straight after model.save, so load a copy with a
      # GUID of its own: it refuses by GUID, so a byte copy is refused too.
      # Same basename, so the definition is named as the file would make it.
      # identical? rather than a string compare: case, 8.3 names, links.
      copy_dir = nil
      source = path
      if !model.path.to_s.empty? && File.identical?(path, model.path)
        copy_dir = Dir.mktmpdir("sketchup_mcp_compare")
        source = File.join(copy_dir, File.basename(path))
      end
      # Inside batch or a transaction it joins theirs. Its cleanup removes
      # what it loaded either way, so a failure needn't abort it.
      own = begin_operation(model, "MCP compare_skp")
      begin
        if copy_dir
          FileUtils.cp(path, source)
          give_skp_new_guid(source)
        end
        loaded = model.definitions.load(source)
        raise "compare_skp: SketchUp could not read #{path}. A file saved by a SketchUp newer than 2017 must be saved back to 2017 format first." unless loaded
        # load hands back a definition already in the model rather than reading
        # the file again, and that one may no longer match what is on disk.
        if kept_definitions.include?(loaded.entityID)
          raise "compare_skp: #{path} is already in this model as definition " \
                "\"#{loaded.name}\", so SketchUp won't read it again and the " \
                "file's current contents can't be compared. Purge or rename that " \
                "definition first."
        end
        # A loaded definition named like one already here arrives as "Leg#1".
        # Report it under the file's own name, or every component would differ.
        kept_names = model.definitions.select { |d| kept_definitions.include?(d.entityID) }.map { |d| d.name }
        renamed = {}
        model.definitions.each do |d|
          next if kept_definitions.include?(d.entityID)
          base = d.name[/\A(.+)#\d+\z/, 1]
          renamed[d.entityID] = base if base && kept_names.include?(base)
        end
        # Measured before cleanup, which deletes what they were read from.
        there = survey(loaded.entities, Geom::Transformation.new)
        there_rows = cut_list_rows(there[:parts], "part", "mm", renamed)
      ensure
        begin
          cleanup = remove_loaded(model, kept_definitions, kept_materials, kept_layers)
        ensure
          begin
            model.commit_operation if own
          ensure
            FileUtils.rm_rf(copy_dir) if copy_dir
          end
        end
      end

      counts = {}
      [:groups, :instances, :faces].each do |k|
        counts[k] = { model: here[k], file: there[k] } if here[k] != there[k]
      end
      here_bounds = bounds_mm(here[:bounds])
      there_bounds = bounds_mm(there[:bounds])

      key = lambda { |r| [r[:name], r[:length], r[:width], r[:thickness], r[:material]] }
      theirs = {}
      there_rows.each { |r| theirs[key.call(r)] = r }
      ours = {}
      here_rows.each { |r| ours[key.call(r)] = r }
      only_in_model = here_rows.reject { |r| theirs.key?(key.call(r)) }
      only_in_file = there_rows.reject { |r| ours.key?(key.call(r)) }.map { |r| r.reject { |k, _v| k == :ids } }
      quantity_differs = here_rows.select do |r|
        theirs.key?(key.call(r)) && theirs[key.call(r)][:quantity] != r[:quantity]
      end.map do |r|
        { label: r[:label], model_quantity: r[:quantity],
          file_quantity: theirs[key.call(r)][:quantity], ids: r[:ids] }
      end

      match = counts.empty? && here_bounds == there_bounds && only_in_model.empty? &&
              only_in_file.empty? && quantity_differs.empty?
      {
        success: true,
        result: {
          match: match,
          path: path,
          part_count: { model: here[:parts].length, file: there[:parts].length },
          count_differences: counts,
          bounds_mm: { model: here_bounds, file: there_bounds, same: here_bounds == there_bounds },
          parts: { only_in_model: only_in_model, only_in_file: only_in_file,
                   quantity_differs: quantity_differs },
          cleanup: cleanup
        }
      }
    end

    # new_model({ "unsaved": "save" | "discard" })
    #
    # Sketchup.file_new asks "Save changes?" whenever the model is modified,
    # and a save made inside an open operation leaves it modified again once
    # that operation commits or aborts, which is how a model eval_ruby had just
    # saved still prompted (#140). Model#close(true) never asks: on Windows it
    # discards what isn't saved and starts File > New from the default
    # template, keeping the same Model object. Verified on 17.2.2555 (#141).
    def new_model(params)
      params ||= {}
      reject_unknown_params!(params, %w[unsaved], "new_model")
      model = Sketchup.active_model
      raise "No active model" unless model
      unsaved = params["unsaved"]
      unless unsaved.nil? || %w[save discard].include?(unsaved)
        raise "new_model: unsaved must be \"save\" or \"discard\", not #{unsaved.inspect}"
      end
      # On macOS close shuts the window instead, which hasn't been tried.
      unless Sketchup.platform == :platform_win
        raise "new_model is only verified on Windows, where closing the model " \
              "starts a new one. Ask the user to start a new model."
      end
      if @outer_operation
        raise "new_model can't run inside a batch, transaction or script: the " \
              "open operation would be thrown away with the model."
      end

      previous = model.path.to_s
      saved = false
      if model.modified?
        case unsaved
        when nil
          raise "new_model: the model has unsaved changes. Pass unsaved: \"save\" " \
                "to save them first, or \"discard\" to drop them. Nothing was done."
        when "save"
          if previous.empty?
            raise "new_model: the model has never been saved, so there is no file " \
                  "to save it to. Ask the user where, or pass unsaved: \"discard\". " \
                  "Nothing was done."
          end
          raise "new_model: saving #{previous} failed. Nothing else was done." unless model.save
          saved = true
        end
      end
      discarded = model.modified?
      model.close(true)
      fresh = Sketchup.active_model
      {
        success: true,
        result: {
          previous_path: previous.empty? ? nil : previous,
          saved: saved,
          discarded: discarded,
          template: (Sketchup.template rescue nil),
          entities: fresh ? fresh.entities.length : nil
        }
      }
    end

    # stop_timers({})
    def stop_timers(params)
      reject_unknown_params!(params || {}, [], "stop_timers")
      ids = CodeTimers.ids.keys
      ids.each { |id| UI.stop_timer(id) }
      { success: true, result: { stopped: ids } }
    end

    # transaction({ "action": "start"|"commit"|"abort", "name": "...", "disable_ui": true })
    # Gives the client explicit control over undo boundaries when not using
    # the auto-wrap in eval_ruby / batch.
    def transaction(params)
      params ||= {}
      model = Sketchup.active_model
      raise "No active model" unless model
      action = (params["action"] || "start").downcase
      if @outer_operation == :batch
        raise "transaction can't run inside a batch: the batch holds the " \
              "operation and ends it itself."
      end
      case action
      when "start", "begin"
        # Starting one would commit the operation already open.
        if @outer_operation
          raise "A transaction is already open. Commit or abort it first; " \
                "SketchUp doesn't nest operations."
        end
        model.start_operation(params["name"] || "MCP transaction", params["disable_ui"] != false)
        @outer_operation = true
        @outer_aborted = nil
        { success: true, result: { action: "started" } }
      when "commit", "end"
        if @outer_aborted
          tool, @outer_aborted = @outer_aborted, nil
          raise "Nothing to commit: #{tool} failed and aborted the transaction, " \
                "so everything since it started was undone."
        end
        @outer_operation = false
        model.commit_operation
        { success: true, result: { action: "committed" } }
      when "abort", "rollback", "cancel"
        if @outer_aborted
          tool, @outer_aborted = @outer_aborted, nil
          return { success: true, result: { action: "aborted", note: "#{tool} had already aborted it" } }
        end
        @outer_operation = false
        model.abort_operation
        { success: true, result: { action: "aborted" } }
      else
        raise "Unknown transaction action: #{action}"
      end
    end

    # ──────────────────────────────────────────────────────────────────

    def eval_ruby(params)
      code = params["code"].to_s
      timeout_s = (params["timeout"] || @eval_timeout).to_i
      wrap_undo = params["wrap_undo"] != false  # default true

      # Sketchup.undo exists, but calling it from here does not do what people
      # expect: eval_ruby wraps submitted code in start_operation/commit_operation
      # by default, so an undo issued mid-operation has nothing to act on and
      # returns without changing the model. Reported as "succeeded and changed
      # nothing", which is the worst outcome when someone is recovering from a
      # bad edit. Redirect to the tools that own undo.
      if wrap_undo && code =~ /\bSketchup\s*\.\s*undo\b/
        raise "Sketchup.undo does nothing here: eval_ruby runs inside an open " \
              "operation, so there is nothing for it to undo. Use the undo_last " \
              "tool instead, or transaction(action: \"abort\") to roll back an " \
              "operation you opened yourself. Pass wrap_undo: false if you " \
              "genuinely need to drive undo from inside eval_ruby."
      end
      refuse_modal!(code, "eval_ruby")
      undo_name = params["undo_name"] || "MCP eval_ruby"

      debug "Evaluating Ruby code (#{code.bytesize} bytes, timeout=#{timeout_s}s, wrap_undo=#{wrap_undo})"

      begin
        raw_result, printed = evaluate(code, "(mcp eval_ruby)", "eval_ruby", undo_name, timeout_s, wrap_undo)
      rescue CodeFailed => failed
        e = failed.error
        # Joined, handle_tool_call says the outer operation went.
        undone = failed.undone ? " That undid everything the script had done." : ""
        if e.is_a?(Timeout::Error)
          warn "eval_ruby timed out after #{timeout_s}s"
          raise "Ruby evaluation timed out after #{timeout_s}s (hint: pass {\"timeout\": N} to increase).#{undone}"
        end
        error "eval_ruby error: #{e.class}: #{e.message}"
        debug((e.backtrace || []).first(10).join("\n"))

        # Keep the class and the line number. Flattening everything to
        # "divided by 0" leaves no way to locate the fault in a 40-line script
        # except by bisecting it. Frames from the submitted code are tagged
        # "(mcp eval_ruby)" by module_eval, so they can be picked out from the
        # extension's own frames.
        user_frames = (e.backtrace || []).select { |f| f.include?("(mcp eval_ruby)") }
        location = user_frames.first ? " at #{user_frames.first.sub('(mcp eval_ruby):', 'line ')}" : ""
        raise "#{e.class}: #{e.message}#{location}#{undone}"
      end

      debug "Code evaluation completed"

      # Structured result. JSON.generate refuses a bare scalar at the top
      # level, so String, boolean and numeric results -- Sketchup.version,
      # Sketchup.is_pro?, entity counts -- all came back as value: nil even
      # though they serialise perfectly well. Wrapping in an array proves
      # serialisability without that restriction.
      value_ok = begin
        JSON.generate([raw_result])
        true
      rescue StandardError
        false
      end

      # The value itself, not a pre-encoded string: the response is
      # serialised as a whole, so callers get a typed result rather than JSON
      # they have to parse a second time. inspect only stands in for a value
      # that can't be serialised, and stdout only appears when something was
      # printed; both used to ride along on every call, repeating the value.
      data = { value: value_ok ? raw_result : nil, class: raw_result.class.name }
      data[:stdout] = printed[0, 10_000] unless printed.empty?
      unless value_ok
        data[:inspect] = (raw_result.inspect[0, 10_000] rescue raw_result.to_s[0, 10_000])
      end
      { success: true, result: data }
    end

    # Calls that open a modal dialog. Reached from a tool call, one blocks the
    # server until a person dismisses it: Sketchup.file_new on a just-saved
    # model still asked "Save changes?" (#140). Moved into UI.start_timer to
    # dodge that, SketchUp fired the one-shot timer again while its dialog was
    # up, and the prompt came back after every Cancel.
    MODAL_CALLS = /\b(?:Sketchup\s*\.\s*(?:file_new|open_file)|
                      UI\s*\.\s*(?:messagebox|inputbox|savepanel|openpanel|select_directory))\b/x

    def refuse_modal!(code, tool)
      # A script saved as Latin-1 isn't valid UTF-8, and matching would raise.
      call = code.scrub[MODAL_CALLS]
      return unless call
      raise "#{tool} refused: #{call.gsub(/\s+/, '')} opens a modal dialog, which " \
            "blocks this server until someone at SketchUp dismisses it, and " \
            "from a UI.start_timer block SketchUp raises it again after every " \
            "dismissal. Nothing was run. For a fresh empty model use the " \
            "new_model tool; opening other documents is the user's job: ask " \
            "them. Return a message in the result instead of showing one."
    end

    # Timers started by the code eval_ruby and run_script run, and by those
    # timers' own blocks, kept by id so stop_timers can stop just these.
    # SketchUp fires a one-shot timer again while its block is still running
    # under a modal dialog, about 50 deep on 17.2.2555 (#141), so a one-shot
    # one stops itself as it fires. Prepended to UI, it changes nothing for
    # anyone else's timers, the server's poll timer included.
    module CodeTimers
      @ids ||= {}
      @depth ||= 0

      class << self
        attr_reader :ids

        def tracking
          @depth += 1
          yield
        ensure
          @depth -= 1
        end

        def tracking?
          @depth > 0
        end
      end

      def start_timer(interval, repeat = false, &block)
        return super unless block && CodeTimers.tracking?
        id = nil
        id = super(interval, repeat) do |*a|
          UI.stop_timer(id) if id && !repeat
          CodeTimers.tracking { block.call(*a) }
        end
        CodeTimers.ids[id] = repeat
        id
      end

      def stop_timer(id)
        CodeTimers.ids.delete(id)
        super
      end
    end
    UI.singleton_class.send(:prepend, CodeTimers)

    # What evaluate raises: the code's own error, what it printed first, and
    # whether the operation was undone. undone is true when it was evaluate's
    # own, whether a Build call or evaluate aborted it; joined to an outer one,
    # handle_tool_call says that went. rolled_back is false only when the
    # script rescued a Build failure and carried on outside the operation.
    class CodeFailed < StandardError
      attr_reader :error, :printed, :undone, :rolled_back
      def initialize(error, printed, undone, rolled_back)
        super(error.message)
        @error, @printed, @undone, @rolled_back = error, printed, undone, rolled_back
      end
    end

    # Runs code for eval_ruby and run_script, in a module of its own and with
    # what it prints captured, under timeout_s. With wrap_undo it runs inside
    # one operation that SU_MCP::Build calls join; prepare runs first, inside
    # the same operation. Returns [value, printed], or raises CodeFailed once
    # the operation is undone. filename is what the code's frames say.
    def evaluate(code, filename, tool, undo_name, timeout_s, wrap_undo, prepare = nil)
      # Evaluate inside a throwaway module so each call gets its own constant
      # namespace. Previously this used TOPLEVEL_BINDING.dup, and constants
      # leaked between calls -- "warning: already initialized constant E".
      #
      # module_eval is what does the work, not the binding: constant
      # assignment follows lexical scope, so eval(code, some_binding) still
      # defines constants on Object no matter which binding is passed.
      # Top-level constants (Sketchup, Geom, Math) still resolve normally.
      eval_scope = Module.new
      # Without this, `def helper; end` defines an instance method on the
      # module and calling helper(...) raises NoMethodError, because self is
      # the module itself. extend self puts the module in its own singleton
      # ancestry, so methods defined here are callable here. Constants stay
      # isolated -- verified both properties.
      eval_scope.extend(eval_scope)
      raw_result = nil

      # Capture anything the code prints. puts inside eval_ruby went to
      # SketchUp's Ruby Console and never came back over MCP, so the obvious
      # debugging reflex printed into a void.
      captured = StringIO.new
      runner = lambda do
        previous_stdout = $stdout
        begin
          $stdout = captured
          Build.with_server(self) do
            prepare.call if prepare
            raw_result = CodeTimers.tracking { eval_scope.module_eval(code, filename, 1) }
          end
        ensure
          $stdout = previous_stdout
        end
      end

      own = nil
      rescued_failure = false
      begin
        Timeout::timeout(timeout_s, Timeout::Error) do
          if wrap_undo && Sketchup.active_model
            model = Sketchup.active_model
            aborted = nil
            committed = false
            begin
              own = begin_operation(model, undo_name)
              # Held open as an outer operation, so SU_MCP::Build calls in the
              # script join it: a tool starting its own would commit this one,
              # and the script would stop being one undo step.
              if own
                stale, @outer_aborted = @outer_aborted, nil
                @outer_operation = tool.to_sym
              end
              begin
                runner.call
              ensure
                aborted = @outer_aborted
                if own
                  @outer_operation = false
                  @outer_aborted = stale
                end
              end
              # Only reached when the script rescued the failure and carried on.
              if aborted
                rescued_failure = true
                raise "#{aborted} failed and aborted the script's operation, so what " \
                      "the script did before it was undone; what it did after " \
                      "rescuing that error is outside the operation."
              end
              model.commit_operation if own
              committed = true
            ensure
              # Joined, it can't tell what the code changed, so the outer
              # operation goes. A Build call that failed has already ended it.
              fail_operation(model, own, tool) unless committed || aborted
            end
          else
            runner.call
          end
        end
      # A syntax error, a failed require and runaway recursion aren't
      # StandardErrors, and escaped every rescue up to the timer: no reply,
      # and the run's record lost the error.
      rescue StandardError, ScriptError, SystemStackError => e
        rolled_back = wrap_undo && !Sketchup.active_model.nil? && !rescued_failure
        raise CodeFailed.new(e, captured.string, own == true && rolled_back, rolled_back)
      end
      [raw_result, captured.string]
    end

    DEFAULT_RUN_TIMEOUT = 120  # seconds, per run_script call
    RUN_AFTER           = 30   # seconds for the summary after a run
    RUN_AFTER_CHECKS    = 300  # ... and for the checks in then
    RUN_SCRIPT_THEN     = %w[cut_list check_model]
    RUNS_KEPT           = 20   # runs whose result result_of can still fetch

    # run_script({ "path": "C:/builds/sofa.rb", "clear": true, "then": ["cut_list"] })
    # run_script({ "result_of": "<run_id>" })
    #
    # A build script loaded with eval_ruby's `load path` had to wrap itself in
    # its own abort_operation, reported errors at the wrapper's line, and lost
    # its result when it outran the client's read timeout. This runs the file
    # as eval_ruby runs code, as one operation that a failure undoes, with
    # frames naming the script's own file and line. Each run is kept by its
    # run_id, so a client that gave up waiting can still fetch the result.
    def run_script(params)
      params ||= {}
      reject_unknown_params!(params, %w[path clear timeout_s then run_id result_of], "run_script")
      @runs ||= {}

      if params["result_of"]
        id = params["result_of"].to_s
        run = @runs[id]
        raise "run_script: no run #{id} has started since the extension's server did" unless run
        return { success: true, result: run }
      end

      model = Sketchup.active_model
      raise "No active model" unless model
      path = params["path"].to_s
      raise "run_script: path is required" if path.empty?
      path = File.expand_path(path)
      raise "run_script: no file at #{path}" unless File.file?(path)
      timeout_s = (params["timeout_s"] || DEFAULT_RUN_TIMEOUT).to_f
      raise "run_script: timeout_s must be more than 0" unless timeout_s > 0
      chained = Array(params["then"]).map { |t| t.to_s }
      unknown = chained - RUN_SCRIPT_THEN
      unless unknown.empty?
        raise "run_script: then accepts #{RUN_SCRIPT_THEN.join(', ')}, not #{unknown.join(', ')}"
      end
      clear = params["clear"] == true
      if clear && (model.active_path rescue nil)
        raise "run_script: clear can't erase the model while a group or component is " \
              "open for editing. Close it in SketchUp first."
      end

      @run_count = (@run_count || 0) + 1
      run_id = (params["run_id"] || "run-#{@run_count}").to_s
      code = File.open(path, "r:bom|utf-8") { |f| f.read }
      refuse_modal!(code, "run_script")

      run = { run_id: run_id, path: path, status: "running" }
      @runs.delete(run_id)
      @runs[run_id] = run
      @runs.delete(@runs.keys.first) while @runs.length > RUNS_KEPT

      started = Time.now
      begin
        prepare = clear ? lambda { clear_model(model) } : nil
        _value, printed = evaluate(code, path, "run_script", "Run #{File.basename(path)}",
                                   timeout_s, true, prepare)
        # Kept from here on, whatever the summary and checks do.
        run.merge!(status: "succeeded", elapsed_s: (Time.now - started).round(3), cleared: clear)
        run[:stdout] = printed[0, 10_000] unless printed.empty?
        begin
          run.merge!(run_summary(model))
        rescue StandardError => e
          run[:summary_error] = e.message
        end
        unless chained.empty?
          run[:then] = {}
          chained.each do |tool|
            run[:then][tool] = begin
              send(tool, {})[:result]
            rescue StandardError => e
              { error: e.message }
            end
          end
        end
        { success: true, result: run }
      rescue CodeFailed => failed
        e = failed.error
        frames = (e.backtrace || []).select { |f| f.start_with?("#{path}:") }.first(5)
        # A syntax error is raised before the script runs, so its line is only
        # in the message.
        if frames.empty? && e.is_a?(SyntaxError)
          line = e.message[/^#{Regexp.escape(path)}:\d+/]
          frames = [line] if line
        end
        timed_out = e.is_a?(Timeout::Error)
        what = timed_out ? "Timed out after #{timeout_s}s" : "#{e.class}: #{e.message}"
        # A syntax error's message already says where.
        where = frames.first && !e.is_a?(SyntaxError) ? " at #{frames.first}" : ""
        said = "#{what}#{where}"
        said += "." unless said.end_with?(".")
        kept = failed.rolled_back ? " Nothing the script did was kept." : ""
        run.merge!(status: "failed", elapsed_s: (Time.now - started).round(3),
                   error: { class: e.class.name, message: e.message, frames: frames,
                            timed_out: timed_out, rolled_back: failed.rolled_back })
        run[:stdout] = failed.printed[0, 10_000] unless failed.printed.empty?
        error "run_script #{run_id} failed: #{what}#{where}"
        raise "#{said}#{kept} Run #{run_id}."
      ensure
        # Anything evaluate didn't turn into CodeFailed, the request's own
        # time limit among them.
        if run[:status] == "running"
          run[:status] = "failed"
          run[:error] = { message: "interrupted before it finished" }
        end
      end
    end

    # The request's time limit for a run: the script's own, and time after it
    # for the summary and checks, which run once the build is kept.
    def run_time_limit(args)
      script = args["timeout_s"] || DEFAULT_RUN_TIMEOUT
      return nil unless script.is_a?(Numeric)
      script + (args["then"].is_a?(Array) && !args["then"].empty? ? RUN_AFTER_CHECKS : RUN_AFTER)
    end

    # run_script's clear: everything in the model, then the definitions that
    # only it used. One purge can leave definitions used only inside another
    # it removed.
    def clear_model(model)
      model.entities.clear!
      defs = model.definitions
      loop do
        before = defs.length
        defs.purge_unused
        break if defs.length == before
      end
    end

    # What a run left: top-level entities, the parts and which of them aren't
    # solid, and the overall bounds of the faces.
    def run_summary(model)
      s = survey(model.entities, Geom::Transformation.new)
      non_solid = s[:parts].reject { |p| solid_part?(p) }
      {
        entities: model.entities.length,
        parts: s[:parts].length,
        non_solid: non_solid.length,
        non_solid_parts: non_solid.first(20).map { |p| { id: p[:entity].entityID, name: part_name(p[:entity]) } },
        bounds_mm: bounds_mm(s[:bounds])
      }
    end
  end

  def self.server; @server; end

  # The tools' geometry code, callable from a build script loaded with
  # eval_ruby. A script re-implementing boxes, bores and joints re-implemented
  # their traps too -- push/pull direction among them -- and had no joinery at
  # all. Each method wraps the tool of the same purpose, so its checks,
  # refusals and rollback are exactly the tool's.
  #
  # Lengths are world centimetres, or millimetres with units: "mm". Parts are
  # entities or entity IDs; each method returns the entities it made or cut.
  # A failure raises with the tool's message.
  #
  # Inside eval_ruby the calls join its operation, so a script stays one undo
  # step, and a failed call undoes the whole script rather than leaving it
  # half built.
  #
  #   b = SU_MCP::Build
  #   rail = b.part("Rail", [0, 0, 40], [60, 4, 8], material: "oak")
  #   leg  = b.part("Leg", [0, 0, 0], [4, 4, 48])
  #   b.bore(rail, [30, 2, 48], [0, 0, 1], 0.8, 3)
  #   b.mortise_tenon(leg, rail)
  module Build
    UNITS = { "cm" => 1.0, "mm" => 0.1 }

    class << self
      # The server whose operation the calls join: the one running the script,
      # or the extension's own from the Ruby Console.
      def server
        @server || SU_MCP.server
      end

      def with_server(server)
        previous, @server = @server, server
        yield
      ensure
        @server = previous
      end

      # A box, or a cylinder, sphere, cone or frustum with type:, whose
      # bounding box starts at position. A frustum needs top_diameter.
      # component: true makes it a shared definition named name, for instance
      # to place again.
      def part(name, position, size, type: "cube", top_diameter: nil, material: nil, component: nil,
               units: "cm")
        s = scale(units)
        part = entity(call(:create_component,
                           "type" => type, "name" => name, "component" => component,
                           "position" => lengths(position, s), "dimensions" => lengths(size, s),
                           "top_diameter" => length(top_diameter, s))[:id])
        call(:set_material, "id" => part.entityID, "material" => material) if material
        part
      end

      # A round hole bored into the face of part that centre lies on, normal
      # being that face's normal. Its direction doesn't matter: the cut always
      # goes into the solid. through: true instead of a depth bores right
      # through.
      def bore(part, centre, normal, diameter, depth = nil, through: nil, segments: nil, units: "cm",
               all_instances: nil, make_unique: nil)
        s = scale(units)
        normal = normal.to_a if normal.is_a?(Geom::Vector3d)
        entity(call(:cut_hole, "id" => id_of(part), "centre" => lengths(centre, s), "normal" => normal,
                    "diameter" => length(diameter, s), "depth" => length(depth, s), "through" => through,
                    "segments" => segments, "all_instances" => all_instances,
                    "make_unique" => make_unique)[:result][:id])
      end

      # A flat profile on a face of part, pushed into it.
      def pocket(part, points, depth, units: "cm", all_instances: nil, make_unique: nil)
        s = scale(units)
        points = points.map { |p| lengths(p, s) } if points.is_a?(Array)
        cut(part, points, length(depth, s), all_instances, make_unique)
      end

      def mortise_tenon(mortise, tenon, width: nil, height: nil, across: nil, units: "cm",
                        all_instances: nil, make_unique: nil)
        s = scale(units)
        joint(:create_mortise_tenon, "mortise_id" => id_of(mortise), "tenon_id" => id_of(tenon),
              "width" => length(width, s), "height" => length(height, s), "across" => across,
              "all_instances" => all_instances, "make_unique" => make_unique)
      end

      def dovetail(tail, pin, tails: nil, angle: nil, across: nil, all_instances: nil, make_unique: nil)
        joint(:create_dovetail, "tail_id" => id_of(tail), "pin_id" => id_of(pin),
              "tails" => tails, "angle" => angle, "across" => across,
              "all_instances" => all_instances, "make_unique" => make_unique)
      end

      def finger_joint(board1, board2, fingers: nil, across: nil, all_instances: nil, make_unique: nil)
        joint(:create_finger_joint, "board1_id" => id_of(board1), "board2_id" => id_of(board2),
              "fingers" => fingers, "across" => across,
              "all_instances" => all_instances, "make_unique" => make_unique)
      end

      # Another instance of a component definition, given as the definition
      # or its name. rotation is degrees about x, y and z; mirror an axis.
      def instance(definition, position, rotation: nil, mirror: nil, name: nil, units: "cm")
        key = definition.respond_to?(:guid) ? definition.guid : definition
        entity(call(:place_instance,
                    "definition" => key, "position" => lengths(position, scale(units)),
                    "rotation" => rotation, "mirror" => mirror, "name" => name)[:id])
      end

      private

      def call(tool, params)
        result = server.send(tool, params.reject { |_k, v| v.nil? })
        raise(result[:error] || "#{tool} failed") unless result[:success]
        result
      end

      def cut(part, points, depth, all_instances, make_unique)
        entity(call(:cut_pocket, "id" => id_of(part), "points" => points, "depth" => depth,
                    "all_instances" => all_instances, "make_unique" => make_unique)[:result][:id])
      end

      def joint(tool, params)
        result = call(tool, params)
        result[:result][:boards].map { |board| entity(board[:id]) }
      end

      def entity(id)
        Sketchup.active_model.find_entity_by_id(id)
      end

      def id_of(part)
        part.respond_to?(:entityID) ? part.entityID : part
      end

      def scale(units)
        UNITS.fetch(units.to_s.downcase) do
          raise ArgumentError, "units must be \"cm\" or \"mm\", got #{units.inspect}"
        end
      end

      # Left as they are when not numbers, so the tool's own check reports them.
      def length(value, s)
        value.is_a?(Numeric) ? value * s : value
      end

      def lengths(values, s)
        values.is_a?(Array) ? values.map { |v| length(v, s) } : values
      end
    end
  end

  unless file_loaded?(__FILE__)
    @server = Server.new
    
    menu = UI.menu("Plugins").add_submenu("MCP Server")
    menu.add_item("Start Server") { @server.start }
    menu.add_item("Stop Server") { @server.stop }
    
    file_loaded(__FILE__)
  end
end 