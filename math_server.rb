#!/usr/bin/env ruby
# frozen_string_literal: true
#
# Minimal MCP server exposing two arithmetic tools: multiply and divide.
#
# Run directly:
#   bundle exec ruby math_server.rb
#
# The process speaks JSON-RPC 2.0 over stdin/stdout. To smoke-test by hand,
# paste the following lines (one at a time, each terminated by Enter):
#
#   {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"manual","version":"0"}}}
#   {"jsonrpc":"2.0","id":2,"method":"tools/list"}
#   {"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"multiply","arguments":{"a":6,"b":7}}}
#   {"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"divide","arguments":{"a":10,"b":4}}}
#   {"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"divide","arguments":{"a":1,"b":0}}}

require "mcp"

# Shared input schema: both tools take two numeric operands. JSON Schema's
# "number" admits integers and floats, which matches Ruby's Numeric.
NUMERIC_PAIR_SCHEMA = {
  properties: {
    a: { type: "number", description: "First operand" },
    b: { type: "number", description: "Second operand" }
  },
  required: ["a", "b"]
}.freeze

class MultiplyTool < MCP::Tool
  tool_name "multiply"
  title "Multiply"
  description "Multiply two numbers and return the product."
  input_schema(**NUMERIC_PAIR_SCHEMA)
  output_schema(
    properties: { result: { type: "number" } },
    required: ["result"]
  )
  # read_only: no side effects. idempotent: same args, same answer.
  annotations(read_only_hint: true, idempotent_hint: true, destructive_hint: false)

  def self.call(a:, b:, server_context:)
    result = a * b
    MCP::Tool::Response.new(
      [{ type: "text", text: "#{a} * #{b} = #{result}" }],
      structured_content: { result: result }
    )
  end
end

class DivideTool < MCP::Tool
  tool_name "divide"
  title "Divide"
  description "Divide the first number by the second and return the quotient."
  input_schema(**NUMERIC_PAIR_SCHEMA)
  output_schema(
    properties: { result: { type: "number" } },
    required: ["result"]
  )
  annotations(read_only_hint: true, idempotent_hint: true, destructive_hint: false)

  def self.call(a:, b:, server_context:)
    # Signal divide-by-zero via the protocol's isError flag rather than raising:
    # the call completed cleanly, but the *operation* failed. Raising would
    # surface as a JSON-RPC error envelope, which is reserved for transport-
    # or protocol-level failures.
    if b.zero?
      return MCP::Tool::Response.new(
        [{ type: "text", text: "Cannot divide by zero." }],
        error: true
      )
    end

    # Coerce to Float so integer division doesn't truncate (e.g. 10 / 4 = 2).
    result = a.to_f / b
    MCP::Tool::Response.new(
      [{ type: "text", text: "#{a} / #{b} = #{result}" }],
      structured_content: { result: result }
    )
  end
end

server = MCP::Server.new(
  name: "math_server",
  title: "Math MCP Server",
  version: "0.1.0",
  instructions: "Provides multiply and divide tools for two numeric operands.",
  tools: [MultiplyTool, DivideTool]
)

MCP::Server::Transports::StdioTransport.new(server).open
