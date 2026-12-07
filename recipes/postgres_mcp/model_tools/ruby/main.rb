# Ellie's Postgres Cookbook
# Letting a language model use the tools of the pgEdge Postgres MCP Server,
# using Net::HTTP.
#
# These examples are for pgEdge Postgres MCP Server 1.1.0.
#
# Copyright (c) 2026, pgEdge, Inc.
# This code is released under the PostgreSQL License.

# --8<-- [start:imports]
require "json"
require "net/http"
require "uri"
# --8<-- [end:imports]

# --8<-- [start:config]
# Returns the value of an environment variable, or a fallback if the
# variable is unset or empty.
def env_or(name, fallback)
  value = ENV[name]
  value.nil? || value.empty? ? fallback : value
end

MCP_URL = env_or("MCP_URL", "http://localhost:8080").sub(%r{/+\z}, "")
MCP_TOKEN = env_or("MCP_TOKEN", "")

# Any service with an OpenAI-compatible Chat Completions API will do. The
# default is the one that a local Ollama server provides.
LLM_BASE_URL = env_or("LLM_BASE_URL", "http://localhost:11434/v1").sub(%r{/+\z}, "")
LLM_MODEL = env_or("LLM_MODEL", "qwen2.5:1.5b")
LLM_API_KEY = env_or("LLM_API_KEY", "")

MCP_TIMEOUT_SECONDS = 30
# A small model on a CPU can take minutes to answer.
LLM_TIMEOUT_SECONDS = 300

# The only tools that the model is offered, and so the only ones that the
# program runs for it. Every tool description costs prompt tokens, and a
# small model chooses better from a short list.
ALLOWED_TOOLS = %w[count_rows query_database].freeze

# The most requests to send to the model before giving up, so that a model
# that keeps calling tools cannot run the program for ever.
MAX_ROUNDS = 5

# A cap on the length of each reply, for the same reason.
MAX_TOKENS = 1024

QUESTION = "How many products in the cookbook_mcp.products table are in stock?"

# Raised when the MCP Server rejects a request or replies oddly.
class McpError < StandardError; end

# Raised when the model's service rejects a request or replies oddly.
class LlmError < StandardError; end

# Opens a connection to the host and port of a URL, with the same timeout
# for connecting and for reading.
def connect(url, timeout)
  uri = URI(url)
  Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
                                      open_timeout: timeout, read_timeout: timeout)
end

# Posts a JSON body to a URL over an open connection.
def post_json(http, url, body, headers = {})
  request = Net::HTTP::Post.new(URI(url))
  request["Content-Type"] = "application/json"
  headers.each { |name, value| request[name] = value }
  request.body = JSON.generate(body)
  http.request(request)
end

# Parses a reply as a JSON object, or returns nil if it is not one.
def parse_object(text)
  body = JSON.parse(text.to_s)
  body.is_a?(Hash) ? body : nil
rescue JSON::ParserError
  nil
end

# Sends a JSON-RPC request to the MCP Server and returns its result. The
# server answers a JSON-RPC error with HTTP status 200, so the method
# checks the reply for an error member as well as the HTTP status.
def rpc(http, method, params)
  response = post_json(http, "#{MCP_URL}/mcp/v1",
                       { jsonrpc: "2.0", id: 1, method: method, params: params },
                       { "Authorization" => "Bearer #{MCP_TOKEN}" })
  unless response.code == "200"
    raise McpError, "#{method} failed with HTTP #{response.code}: #{response.body.to_s[0, 200]}"
  end

  reply = parse_object(response.body)
  unless reply && (reply.key?("result") || reply.key?("error"))
    raise McpError, "#{method} failed: unexpected response: #{response.body.to_s[0, 200]}"
  end
  raise McpError, "#{method} failed: #{reply["error"]["message"]}" if reply.key?("error")

  reply["result"]
end
# --8<-- [end:config]

# --8<-- [start:list_tools]
# Fetches the server's tools with tools/list, keeps the allowed ones, and
# describes each in the form that the Chat Completions API expects. An MCP
# tool and an OpenAI function tool carry the same three things under
# different names: the MCP inputSchema is a JSON Schema, which is what the
# parameters member holds.
def list_tools(mcp)
  tools = rpc(mcp, "tools/list", {}).fetch("tools")
  offered = tools.select { |tool| ALLOWED_TOOLS.include?(tool["name"]) }.map do |tool|
    { type: "function",
      function: { name: tool["name"],
                  description: tool["description"] || "",
                  parameters: tool.fetch("inputSchema") } }
  end
  raise McpError, "The server does not offer all of #{ALLOWED_TOOLS.join(", ")}" if offered.length != ALLOWED_TOOLS.length

  offered
end
# --8<-- [end:list_tools]

# --8<-- [start:call_tool]
# Runs a tool that the model asked for, and returns the text to send back
# to it. A mistake by the model, such as a tool that it was not offered,
# arguments that are not a JSON object, or SQL that fails, goes back to the
# model as the result, so that it can try again. Only a failure to reach
# the server ends the program.
def call_tool(mcp, name, arguments)
  return "Error: there is no tool named #{name}" unless ALLOWED_TOOLS.include?(name)

  arguments = "{}" if arguments.nil? || arguments.empty?
  args = parse_object(arguments)
  return "Error: the arguments must be a JSON object, not #{arguments}" if args.nil?

  result = rpc(mcp, "tools/call", { name: name, arguments: args })
  text = result.fetch("content").select { |item| item["type"] == "text" }
               .map { |item| item["text"].to_s }.join("\n")
  return "Error: #{text}" if result["isError"]

  text
end
# --8<-- [end:call_tool]

# --8<-- [start:chat]
# Sends the conversation and the tools to the model, and returns the
# message that it replies with.
def chat(llm, messages, tools)
  headers = {}
  headers["Authorization"] = "Bearer #{LLM_API_KEY}" unless LLM_API_KEY.empty?
  response = post_json(llm, "#{LLM_BASE_URL}/chat/completions",
                       { model: LLM_MODEL, messages: messages, tools: tools,
                         max_tokens: MAX_TOKENS },
                       headers)
  unless response.code == "200"
    raise LlmError, "The model request failed with HTTP #{response.code}: #{response.body.to_s[0, 200]}"
  end

  reply = parse_object(response.body)
  message = reply&.dig("choices", 0, "message")
  raise LlmError, "unexpected response: #{response.body.to_s[0, 200]}" unless message.is_a?(Hash)

  message
end
# --8<-- [end:chat]

# --8<-- [start:ask]
# Asks the question, runs each tool that the model calls, and returns the
# model's answer once it replies without calling one.
def ask(mcp, llm, tools, question)
  messages = [{ role: "user", content: question }]
  MAX_ROUNDS.times do
    message = chat(llm, messages, tools)
    # The model's own message goes back into the conversation, tool calls
    # and all, so that each result follows the call it answers.
    messages << message

    calls = message["tool_calls"] || []
    if calls.empty?
      answer = message["content"].to_s.strip
      raise LlmError, "The model gave no answer" if answer.empty?

      return answer
    end

    calls.each do |call|
      name = call.fetch("function").fetch("name")
      puts "Tool call: #{name}"
      result = call_tool(mcp, name, call["function"]["arguments"])
      messages << { role: "tool", tool_call_id: call.fetch("id"), content: result }
    end
  end
  raise LlmError, "The model did not answer within #{MAX_ROUNDS} rounds"
end
# --8<-- [end:ask]

# --8<-- [start:main]
if MCP_TOKEN.empty?
  warn "MCP_TOKEN must be set"
  exit 1
end

begin
  # The MCP Server and the model are usually on different hosts, so each
  # has a connection of its own.
  mcp = connect(MCP_URL, MCP_TIMEOUT_SECONDS)
  begin
    tools = list_tools(mcp)
    llm = connect(LLM_BASE_URL, LLM_TIMEOUT_SECONDS)
    begin
      answer = ask(mcp, llm, tools, QUESTION)
    ensure
      llm.finish
    end
  ensure
    mcp.finish
  end
  puts "Answer: #{answer}"
# SystemCallError covers a refused connection, Timeout::Error covers the
# connection and read timeouts, and SocketError covers an unknown host.
# KeyError, NoMethodError and TypeError cover a reply that lacks the
# members the program reads, or holds one of the wrong type.
rescue McpError, LlmError, SystemCallError, Timeout::Error, SocketError, IOError,
       KeyError, NoMethodError, TypeError => e
  warn "Error: #{e.message}"
  exit 1
end
# --8<-- [end:main]
