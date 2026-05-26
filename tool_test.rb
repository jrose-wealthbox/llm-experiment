#!/usr/bin/env ruby
# Usage: bundle exec ruby tool_test.rb
#
# Gemfile:
#   source "https://rubygems.org"
#   gem "ruby_llm"

require "ruby_llm"

# ── Config ────────────────────────────────────────────────────────────────────

MODEL = "qwen3.5:9b-mlx"   # change to whatever you've pulled

RubyLLM.configure do |config|
  config.ollama_api_base = "http://localhost:11434/v1"
end

# ── Tool definition ───────────────────────────────────────────────────────────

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

# ── Run ───────────────────────────────────────────────────────────────────────

chat = RubyLLM.chat(model: MODEL, provider: :ollama, assume_model_exists: true)
chat.with_tool(AddTool.new)

3.times do |turn_number|
  puts "--- Turn #{turn_number} ---"
  number1 = rand(1..1000)
  number2 = rand(1..1000)

  puts "Asking: what is #{number1} + #{number2}?\n\n"
  response = chat.ask("What is #{number1} + #{number2}?")

  puts "\nModel response: #{response.content}\n\n\n"
end