#!/usr/bin/env ruby
# frozen_string_literal: true
#
# Minimal MCP server simulating a tiny CRM: users and their financial accounts.
# Data is held in process memory (no database) -- restarts wipe everything that
# wasn't in the seed below.
#
# Launch identically to math_server.rb:
#
#   * Stdio:           bundle exec ruby accounts_server.rb
#   * Streamable HTTP: bundle exec puma config.ru -p 9292
#                      (point config.ru's require_relative at this file)
#
# Manual stdio smoke test:
#
#   {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"manual","version":"0"}}}
#   {"jsonrpc":"2.0","id":2,"method":"tools/list"}
#   {"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"get_user","arguments":{"user_id":1}}}
#   {"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"list_user_accounts","arguments":{"user_id":1}}}
#   {"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"create_user","arguments":{"first":"Ada","last":"Lovelace","ssn":"111-22-3333"}}}

require "mcp"
require "monitor"

# ── Storage ───────────────────────────────────────────────────────────────────
#
# Two plain hashes keyed by integer id, wrapped in a Monitor so the streamable-
# HTTP transport (which runs under Puma's threaded worker pool) can't race on
# id allocation or uniqueness checks. Monitor (rather than Mutex) so a single
# tool can take the lock around several steps -- check-then-insert -- without
# deadlocking if a nested helper also synchronizes.
DB = Monitor.new
USERS = {
  1 => { user_id: 1, first: "Alice",   last: "Anderson", ssn: "111-11-1111" },
  2 => { user_id: 2, first: "Bob",     last: "Brown",    ssn: "222-22-2222" },
  3 => { user_id: 3, first: "Carol",   last: "Chen",     ssn: "333-33-3333" }
}
ACCOUNTS = {
  101 => { account_id: 101, user_id: 1, account_name: "Checking",  value: 4_250.10 },
  102 => { account_id: 102, user_id: 1, account_name: "Savings",   value: 18_900.00 },
  103 => { account_id: 103, user_id: 1, account_name: "Brokerage", value: 67_500.42 },

  201 => { account_id: 201, user_id: 2, account_name: "Checking",  value: 980.55 },
  202 => { account_id: 202, user_id: 2, account_name: "Savings",   value: 12_300.00 },
  203 => { account_id: 203, user_id: 2, account_name: "Roth IRA",  value: 41_220.00 },
  204 => { account_id: 204, user_id: 2, account_name: "401(k)",    value: 152_780.33 },

  301 => { account_id: 301, user_id: 3, account_name: "Checking",      value: 6_120.00 },
  302 => { account_id: 302, user_id: 3, account_name: "Savings",       value: 22_450.75 },
  303 => { account_id: 303, user_id: 3, account_name: "Brokerage",     value: 88_910.10 },
  304 => { account_id: 304, user_id: 3, account_name: "529 College",   value: 14_300.00 },
  305 => { account_id: 305, user_id: 3, account_name: "Crypto Wallet", value: 3_775.20 }
}

# Id allocation: take max+1 under the lock. Tiny and obvious -- if this ever
# grew real, we'd swap in a generator or DB sequence.
def next_user_id
  DB.synchronize { (USERS.keys.max || 0) + 1 }
end

def next_account_id
  DB.synchronize { (ACCOUNTS.keys.max || 100) + 1 }
end

# ── Tools ─────────────────────────────────────────────────────────────────────

class GetUserTool < MCP::Tool
  tool_name "get_user"
  title "Get user"
  description "Look up a user by user_id. Returns first, last, and ssn."
  input_schema(
    properties: { user_id: { type: "integer", description: "User id" } },
    required: ["user_id"]
  )
  output_schema(
    properties: {
      user_id: { type: "integer" },
      first:   { type: "string" },
      last:    { type: "string" },
      ssn:     { type: "string" }
    },
    required: ["user_id", "first", "last", "ssn"]
  )
  annotations(read_only_hint: true, idempotent_hint: true, destructive_hint: false)

  def self.call(user_id:, server_context:)
    user = DB.synchronize { USERS[user_id] }
    unless user
      return MCP::Tool::Response.new(
        [{ type: "text", text: "No user with user_id=#{user_id}." }],
        error: true
      )
    end

    MCP::Tool::Response.new(
      [{ type: "text", text: "User #{user[:user_id]}: #{user[:first]} #{user[:last]} (ssn=#{user[:ssn]})" }],
      structured_content: user
    )
  end
end

class ListUserAccountsTool < MCP::Tool
  tool_name "list_user_accounts"
  title "List a user's accounts"
  description "Enumerate every account belonging to the given user_id."
  input_schema(
    properties: { user_id: { type: "integer", description: "User id" } },
    required: ["user_id"]
  )
  output_schema(
    properties: {
      accounts: {
        type: "array",
        items: {
          type: "object",
          properties: {
            account_id:   { type: "integer" },
            user_id:      { type: "integer" },
            account_name: { type: "string" },
            value:        { type: "number" }
          },
          required: ["account_id", "user_id", "account_name", "value"]
        }
      }
    },
    required: ["accounts"]
  )
  annotations(read_only_hint: true, idempotent_hint: true, destructive_hint: false)

  def self.call(user_id:, server_context:)
    # Validate the user exists so an empty list means "user has no accounts"
    # rather than "user doesn't exist" -- distinct conditions, distinct answers.
    accounts = DB.synchronize do
      return missing_user(user_id) unless USERS.key?(user_id)

      ACCOUNTS.values.select { |a| a[:user_id] == user_id }
    end

    summary = accounts.map { |a| "  ##{a[:account_id]} #{a[:account_name]}: $#{format('%.2f', a[:value])}" }.join("\n")
    text = accounts.empty? ? "User #{user_id} has no accounts." : "Accounts for user #{user_id}:\n#{summary}"

    MCP::Tool::Response.new(
      [{ type: "text", text: text }],
      structured_content: { accounts: accounts }
    )
  end

  def self.missing_user(user_id)
    MCP::Tool::Response.new(
      [{ type: "text", text: "No user with user_id=#{user_id}." }],
      error: true
    )
  end
end

class GetAccountTool < MCP::Tool
  tool_name "get_account"
  title "Get account"
  description "Look up a single account by account_id."
  input_schema(
    properties: { account_id: { type: "integer", description: "Account id" } },
    required: ["account_id"]
  )
  output_schema(
    properties: {
      account_id:   { type: "integer" },
      user_id:      { type: "integer" },
      account_name: { type: "string" },
      value:        { type: "number" }
    },
    required: ["account_id", "user_id", "account_name", "value"]
  )
  annotations(read_only_hint: true, idempotent_hint: true, destructive_hint: false)

  def self.call(account_id:, server_context:)
    account = DB.synchronize { ACCOUNTS[account_id] }
    unless account
      return MCP::Tool::Response.new(
        [{ type: "text", text: "No account with account_id=#{account_id}." }],
        error: true
      )
    end

    MCP::Tool::Response.new(
      [{ type: "text",
        text: "Account #{account[:account_id]} (user #{account[:user_id]}): " \
              "#{account[:account_name]} = $#{format('%.2f', account[:value])}" }],
      structured_content: account
    )
  end
end

class CreateUserTool < MCP::Tool
  tool_name "create_user"
  title "Create user"
  description "Create a new user. Fails if ssn is already in use."
  input_schema(
    properties: {
      first: { type: "string", description: "First name" },
      last:  { type: "string", description: "Last name" },
      ssn:   { type: "string", description: "Social security number" }
    },
    required: ["first", "last", "ssn"]
  )
  output_schema(
    properties: {
      user_id: { type: "integer" },
      first:   { type: "string" },
      last:    { type: "string" },
      ssn:     { type: "string" }
    },
    required: ["user_id", "first", "last", "ssn"]
  )
  # Not idempotent: each successful call mints a fresh user_id even with
  # identical args (right up until the ssn-uniqueness check fires).
  annotations(read_only_hint: false, idempotent_hint: false, destructive_hint: false)

  def self.call(first:, last:, ssn:, server_context:)
    user = DB.synchronize do
      # Check-then-insert must be atomic, otherwise two concurrent calls with
      # the same ssn could both pass the check and both insert.
      if USERS.values.any? { |u| u[:ssn] == ssn }
        return MCP::Tool::Response.new(
          [{ type: "text", text: "SSN #{ssn} is already in use." }],
          error: true
        )
      end

      record = { user_id: next_user_id, first: first, last: last, ssn: ssn }
      USERS[record[:user_id]] = record
      record
    end

    MCP::Tool::Response.new(
      [{ type: "text", text: "Created user #{user[:user_id]}: #{user[:first]} #{user[:last]} (ssn=#{user[:ssn]})" }],
      structured_content: user
    )
  end
end

class CreateAccountTool < MCP::Tool
  tool_name "create_account"
  title "Create account"
  description "Create a new account for an existing user. Fails if user_id is unknown."
  input_schema(
    properties: {
      user_id:      { type: "integer", description: "Owning user id" },
      account_name: { type: "string",  description: "Display name (e.g. 'Checking')" },
      value:        { type: "number",  description: "Initial balance" }
    },
    required: ["user_id", "account_name", "value"]
  )
  output_schema(
    properties: {
      account_id:   { type: "integer" },
      user_id:      { type: "integer" },
      account_name: { type: "string" },
      value:        { type: "number" }
    },
    required: ["account_id", "user_id", "account_name", "value"]
  )
  annotations(read_only_hint: false, idempotent_hint: false, destructive_hint: false)

  def self.call(user_id:, account_name:, value:, server_context:)
    account = DB.synchronize do
      unless USERS.key?(user_id)
        return MCP::Tool::Response.new(
          [{ type: "text", text: "No user with user_id=#{user_id}; cannot create account." }],
          error: true
        )
      end

      record = { account_id: next_account_id, user_id: user_id, account_name: account_name, value: value }
      ACCOUNTS[record[:account_id]] = record
      record
    end

    MCP::Tool::Response.new(
      [{ type: "text",
        text: "Created account #{account[:account_id]} for user #{account[:user_id]}: " \
              "#{account[:account_name]} = $#{format('%.2f', account[:value])}" }],
      structured_content: account
    )
  end
end

# ── Server ────────────────────────────────────────────────────────────────────

SERVER = MCP::Server.new(
  name: "accounts_server",
  title: "Accounts MCP Server",
  version: "0.1.0",
  instructions: "Tiny in-memory CRM: users and their financial accounts. " \
                "Read with get_user / list_user_accounts / get_account; " \
                "write with create_user / create_account.",
  tools: [GetUserTool, ListUserAccountsTool, GetAccountTool, CreateUserTool, CreateAccountTool]
)

if __FILE__ == $PROGRAM_NAME
  MCP::Server::Transports::StdioTransport.new(SERVER).open
end
