#!/usr/bin/env ruby
# frozen_string_literal: true
#
# Minimal MCP server exposing two arithmetic tools: multiply and divide.
#
# This file defines the tools and the MCP::Server instance. The transport
# (i.e. how the bytes get in and out) is chosen by whoever launches it:
#
#   * Run directly  -> stdio transport (parent process drives via pipes):
#       bundle exec ruby math_server.rb
#
#   * Via config.ru -> Streamable HTTP transport (long-running web server):
#       bundle exec puma config.ru -p 9292
#
# To smoke-test the stdio mode by hand, paste these lines into the running
# process (one per line, each terminated by Enter):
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

# ── Resources: mathematical constants ─────────────────────────────────────────
#
# Each constant is exposed as a static text/plain resource at math://<name>.
# The body is just the numeric value; the human-readable "what is this" lives
# in the resource's `description` metadata. Splitting metadata from content
# this way lets clients list+describe resources cheaply without reading them.

CONSTANTS = {
  "pi"  => { value: Math::PI.to_s,                 description: "Ratio of a circle's circumference to its diameter" },
  "e"   => { value: Math::E.to_s,                  description: "Base of the natural logarithm" },
  "tau" => { value: (2 * Math::PI).to_s,           description: "Full turn in radians (2 * pi)" },
  "phi" => { value: ((1 + Math.sqrt(5)) / 2).to_s, description: "The golden ratio" }
}.freeze

# Custom math:// URI scheme: nothing in MCP requires file:// or http:// --
# the read handler dispatches on whatever scheme it understands.
CONSTANT_RESOURCES = CONSTANTS.map do |name, info|
  MCP::Resource.new(
    uri: "math://#{name}",
    name: name,
    title: name,
    description: info[:description],
    mime_type: "text/plain"
  )
end

# ── Prompts ───────────────────────────────────────────────────────────────────
#
# Prompts are reusable conversation starters with named arguments. The client
# fetches one via prompts/get, the server interpolates the arguments into a
# message template, and the resulting messages seed a new chat. These two
# prompts are designed to nudge the LLM toward using the tools/resources
# defined above.

class SolveStepByStepPrompt < MCP::Prompt
  prompt_name "solve_step_by_step"
  title "Solve step by step"
  description "Walk through an arithmetic problem one step at a time, using the multiply/divide tools where useful."
  arguments [
    MCP::Prompt::Argument.new(
      name: "expression",
      description: "Arithmetic expression to solve (e.g. '47 * 33 + 9')",
      required: true
    )
  ]

  def self.template(args, server_context:)
    expression = args[:expression] || args["expression"]
    MCP::Prompt::Result.new(
      description: "Step-by-step solution for: #{expression}",
      messages: [
        MCP::Prompt::Message.new(
          role: "user",
          content: MCP::Content::Text.new(
            "Solve the following expression step by step. Use the multiply and " \
            "divide tools when appropriate, and show your reasoning at each step.\n\n#{expression}"
          )
        )
      ]
    )
  end
end

class ExplainConstantPrompt < MCP::Prompt
  prompt_name "explain_constant"
  title "Explain a mathematical constant"
  description "Ask the model to explain a constant (pi, e, tau, phi) for a beginner."
  arguments [
    MCP::Prompt::Argument.new(
      name: "name",
      description: "Constant name: pi, e, tau, or phi",
      required: true
    )
  ]

  def self.template(args, server_context:)
    name = args[:name] || args["name"]
    MCP::Prompt::Result.new(
      description: "Beginner explanation of #{name}",
      messages: [
        MCP::Prompt::Message.new(
          role: "user",
          content: MCP::Content::Text.new(
            "Explain the mathematical constant '#{name}' to a complete beginner. " \
            "First read the math://#{name} resource to get its exact value, then " \
            "cover: what it represents, where it shows up in the real world, and one fun fact."
          )
        )
      ]
    )
  end
end

# ── Server ────────────────────────────────────────────────────────────────────

SERVER = MCP::Server.new(
  name: "math_server",
  title: "Math MCP Server",
  version: "0.2.0",
  instructions: "Multiply and divide tools, mathematical constants as resources, and a couple of math prompt templates.",
  tools: [MultiplyTool, DivideTool],
  resources: CONSTANT_RESOURCES,
  prompts: [SolveStepByStepPrompt, ExplainConstantPrompt]
)

# resources/read is dispatched to this block. We only know how to handle
# math:// URIs; anything else returns an explicit "unknown" message rather
# than 404'ing so the client gets a clean tool-like error.
SERVER.resources_read_handler do |params|
  uri = params[:uri].to_s
  match = uri.match(%r{\Amath://(\w+)\z})
  info = match && CONSTANTS[match[1]]

  if info
    [{ uri: uri, mimeType: "text/plain", text: info[:value] }]
  else
    [{ uri: uri, mimeType: "text/plain", text: "Unknown resource: #{uri}" }]
  end
end

# Only start the stdio transport when this file is executed as a script.
# config.ru `require_relative`s this file just to pick up SERVER and the tool
# classes — without this guard, that would block on stdin and the HTTP server
# would never finish booting.
if __FILE__ == $PROGRAM_NAME
  MCP::Server::Transports::StdioTransport.new(SERVER).open
end
