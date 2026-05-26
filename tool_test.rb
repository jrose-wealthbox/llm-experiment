#!/usr/bin/env ruby
# Usage:
#   Terminal 1:  bundle exec puma config.ru -p 9292
#   Terminal 2:  bundle exec ruby tool_test.rb
#
# Demonstrates the three MCP capability families against math_server:
#   1. Tools     — AddTool (in-process) plus multiply/divide (over MCP)
#   2. Resources — math://pi, math://e, math://tau, math://phi
#   3. Prompts   — solve_step_by_step, explain_constant

require "ruby_llm"
require "ruby_llm/mcp"

# ── Config ────────────────────────────────────────────────────────────────────

MODEL = "qwen3.5:9b-mlx"   # change to whatever you've pulled

RubyLLM.configure do |config|
  config.ollama_api_base = "http://localhost:11434/v1"
end

# ── In-process tool (kept from earlier) ───────────────────────────────────────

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

# ── Connect to the MCP server ─────────────────────────────────────────────────

MCP_URL = "http://localhost:9292/mcp"

mcp_client = RubyLLM::MCP.client(
  name: "math_server",
  transport_type: :streamable,
  config: { url: MCP_URL }
)

begin
  puts "Connected to math_server. Server exposes:"
  puts "  tools:     #{mcp_client.tools.map(&:name).join(", ")}"
  puts "  resources: #{mcp_client.resources.map(&:name).join(", ")}"
  puts "  prompts:   #{mcp_client.prompts.map(&:name).join(", ")}"
  puts

  # ── Demo 1: tools ───────────────────────────────────────────────────────────
  puts "═══════ Demo 1: tools (add, multiply, divide) ═══════"
  tools_chat = RubyLLM.chat(model: MODEL, provider: :ollama, assume_model_exists: true)
  tools_chat.with_tool(AddTool.new)
  tools_chat.with_tools(*mcp_client.tools)

  [
    ->(a, b) { "What is #{a} + #{b}?" },
    ->(a, b) { "What is #{a} * #{b}?" },
    ->(a, b) { "What is #{a} divided by #{b}?" }
  ].each_with_index do |q, i|
    a, b = rand(1..1000), rand(1..1000)
    prompt = q.call(a, b)
    puts "--- Turn #{i} ---"
    puts "Asking: #{prompt}\n\n"
    puts "Model response: #{tools_chat.ask(prompt).content}\n\n"
  end

  # ── Demo 2: resources ───────────────────────────────────────────────────────
  puts "═══════ Demo 2: resources ═══════"

  # 2a. Direct read -- no LLM involved. Just walks math://pi over the wire and
  # returns the body. Useful when the caller knows exactly which URI it wants.
  pi = mcp_client.resource("pi")
  puts "Direct read of #{pi.uri} => #{pi.content}\n\n"

  # 2b. Attach a resource to a chat as context, then let the LLM use it.
  # ruby_llm-mcp injects the resource's body into the chat's context up front
  # (not as a callable tool), so the model just "knows" the value.
  resource_chat = RubyLLM.chat(model: MODEL, provider: :ollama, assume_model_exists: true)
  resource_chat.with_resource(mcp_client.resource("phi"))
  q = "What value of phi (the golden ratio) was provided to you, and what is phi rounded to 3 decimal places?"
  puts "Asking (with math://phi attached): #{q}\n\n"
  puts "Model response: #{resource_chat.ask(q).content}\n\n"

  # ── Demo 3: prompts ─────────────────────────────────────────────────────────
  puts "═══════ Demo 3: prompts ═══════"

  # 3a. solve_step_by_step: the prompt's template instructs the model to use
  # the multiply/divide tools. We attach the MCP tools so it actually can --
  # watch your puma log for the tool calls when this turn runs.
  solve_chat = RubyLLM.chat(model: MODEL, provider: :ollama, assume_model_exists: true)
  solve_chat.with_tools(*mcp_client.tools)
  puts "Using prompt: solve_step_by_step(expression: '47 * 33')\n\n"
  puts "Model response: #{solve_chat.ask_prompt(
    mcp_client.prompt("solve_step_by_step"),
    arguments: { expression: "47 * 33" }
  ).content}\n\n"

  # 3b. explain_constant: the prompt's template tells the model to read the
  # math://<name> resource. Since ruby_llm-mcp surfaces resources as static
  # context (not callable), we pre-attach the relevant one so the value is
  # available when the template runs.
  explain_chat = RubyLLM.chat(model: MODEL, provider: :ollama, assume_model_exists: true)
  explain_chat.with_resource(mcp_client.resource("tau"))
  puts "Using prompt: explain_constant(name: 'tau')  [resource math://tau attached]\n\n"
  puts "Model response: #{explain_chat.ask_prompt(
    mcp_client.prompt("explain_constant"),
    arguments: { name: "tau" }
  ).content}\n\n"
ensure
  mcp_client.stop
end
