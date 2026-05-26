# frozen_string_literal: true
#
# Rack launcher for math_server over MCP's Streamable HTTP transport.
#
# Run with:
#   bundle exec puma config.ru -p 9292
#
# The MCP endpoint is available at http://localhost:9292/mcp, and every
# JSON-RPC frame (in both directions) is echoed to stdout by MCPLogger below.
# Remove `use MCPLogger` from the map block to silence that.

require "json"
require_relative "math_server"

# Rack middleware: print every MCP request/response to stdout with the JSON
# pretty-printed. Strictly an educational/debugging aid -- it buffers the
# entire response body so it can log it, which defeats streaming behavior
# for any tool that might want to push progress chunks. Fine for this server
# because none of its responses are streamed in practice.
class MCPLogger
  def initialize(app)
    @app = app
  end

  def call(env)
    log_request(env)
    status, headers, body = @app.call(env)

    # Drain the body into memory so we can log it, then hand the buffered
    # version to the caller. We still close the original -- Rack's contract
    # says the body owns resources (sockets, files) that we must release.
    chunks = []
    body.each { |c| chunks << c }
    body.close if body.respond_to?(:close)

    log_response(status, chunks)
    [status, headers, chunks]
  end

  private

  def log_request(env)
    # Rack's `map` strips the matched prefix into SCRIPT_NAME and leaves
    # PATH_INFO as the remainder, so we join them to log the full request
    # URI (e.g. "/mcp" rather than "").
    puts ">>> #{env["REQUEST_METHOD"]} #{env["SCRIPT_NAME"]}#{env["PATH_INFO"]}"
    raw = env["rack.input"].read
    # Downstream reads the input too -- rewind so the transport sees a
    # fresh stream positioned at byte 0.
    env["rack.input"].rewind
    puts indent(pretty(raw)) unless raw.empty?
  end

  def log_response(status, chunks)
    puts "<<< #{status}"
    combined = chunks.join
    # SSE responses look like "data: {json}\n\n". Pull each JSON payload
    # out for pretty-printing while preserving the visible "data: " framing
    # so the on-wire shape stays obvious.
    payloads = combined.scan(/^data: (.+)$/).flatten
    if payloads.empty?
      puts indent(pretty(combined)) unless combined.empty?
    else
      payloads.each { |p| puts indent("data: #{pretty(p)}") }
    end
    puts
  end

  def pretty(json_string)
    JSON.pretty_generate(JSON.parse(json_string))
  rescue JSON::ParserError
    json_string
  end

  def indent(text)
    text.lines.map { |l| "    #{l.chomp}" }.join("\n")
  end
end

map "/mcp" do
  use MCPLogger
  run MCP::Server::Transports::StreamableHTTPTransport.new(SERVER, stateless: true)
end
