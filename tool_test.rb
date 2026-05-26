#!/usr/bin/env ruby
# Usage:
#   Terminal 1:  bundle exec puma config.ru -p 9292
#   Terminal 2:  bundle exec ruby tool_test.rb
#
# Demonstrates two ways of exposing tools to a RubyLLM chat:
#   1. AddTool         — in-process Ruby class (the original approach)
#   2. multiply/divide — external MCP server, reached over HTTP (math_server.rb)
#
# Gemfile:
#   gem "ruby_llm"
#   gem "ruby_llm-mcp"
#   gem "mcp"

require "ruby_llm"
require "ruby_llm/mcp"

# ── Config ────────────────────────────────────────────────────────────────────

MODEL = "qwen3.5:9b-mlx"   # change to whatever you've pulled

RubyLLM.configure do |config|
  config.ollama_api_base = "http://localhost:11434/v1"
end

# ── In-process tool ───────────────────────────────────────────────────────────

class AddTool < RubyLLM::Tool
  description "Adds two integers and returns the result"

  param :a, type: :integer, desc: "First number"
  param :b, type: :integer, desc: "Second number"

  def execute(a:, b:)
    result = a + b
    puts "  [tool] add(#{a}, #{b}) => #{result}"
    result
  end
end

# ── MCP-backed tools (multiply, divide) ───────────────────────────────────────
#
# This script connects to an *already-running* MCP server over HTTP, rather
# than spawning one as a child process. Start the server first, in a separate
# terminal:
#
#   bundle exec puma config.ru -p 9292
#
# The `tools` returned by the client look identical to in-process
# RubyLLM::Tool instances from `chat.with_tools`' perspective — the transport
# is invisible at the chat layer.

MCP_URL = "http://localhost:9292/mcp"

mcp_client = RubyLLM::MCP.client(
  name: "math_server",
  transport_type: :streamable,
  config: { url: MCP_URL }
)

begin
  puts "MCP tools discovered from math_server: #{mcp_client.tools.map(&:name).join(", ")}\n\n"

  # ── Run ─────────────────────────────────────────────────────────────────────

  chat = RubyLLM.chat(model: MODEL, provider: :ollama, assume_model_exists: true)
  chat.with_tool(AddTool.new)
  chat.with_tools(*mcp_client.tools)

  # Each turn targets a different tool so the model has to pick correctly.
  questions = [
    ->(a, b) { "What is #{a} + #{b}?" },
    ->(a, b) { "What is #{a} * #{b}?" },
    ->(a, b) { "What is #{a} divided by #{b}?" }
  ]

  questions.each_with_index do |q, turn_number|
    puts "--- Turn #{turn_number} ---"
    number1 = rand(1..1000)
    number2 = rand(1..1000)
    prompt = q.call(number1, number2)

    puts "Asking: #{prompt}\n\n"
    response = chat.ask(prompt)

    puts "\nModel response: #{response.content}\n\n\n"
  end
ensure
  # Terminates the math_server.rb subprocess. Without this, an early exit
  # (exception, Ctrl-C) could orphan the child until the OS reaps it.
  mcp_client.stop
end
