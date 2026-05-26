# LLM/MCP Experiment

Assumes you have ollama running locally.

## Install ollama, pull model

```bash
brew install ollama
ollama pull qwen3.5:9b-mlx
brew services restart ollama
```

## Launch math_server

```bash
bundle install
bundle exec puma config.ru -p 9292
```

## Run demo harness

```bash
bundle exec ruby tool_test.rb
```