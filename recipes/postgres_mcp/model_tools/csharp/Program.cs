/*
 * Ellie's Postgres Cookbook
 * Letting a language model use the tools of the pgEdge Postgres MCP Server,
 * using HttpClient and System.Text.Json.
 *
 * These examples are for pgEdge Postgres MCP Server 1.1.0.
 *
 * Copyright (c) 2026, pgEdge, Inc.
 * This code is released under the PostgreSQL License.
 */

// --8<-- [start:imports]
using System.Net;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
// --8<-- [end:imports]

// --8<-- [start:config]
// Returns the value of an environment variable, or a fallback if the
// variable is unset or empty.
static string EnvOr(string name, string fallback) =>
    Environment.GetEnvironmentVariable(name) is { Length: > 0 } value
        ? value
        : fallback;

static string McpUrl() => EnvOr("MCP_URL", "http://localhost:8080").TrimEnd('/');
static string McpToken() => EnvOr("MCP_TOKEN", "");

// Any service with an OpenAI-compatible Chat Completions API will do. The
// default is the one that a local Ollama server provides.
static string LlmBaseUrl() => EnvOr("LLM_BASE_URL", "http://localhost:11434/v1").TrimEnd('/');
static string LlmModel() => EnvOr("LLM_MODEL", "qwen2.5:1.5b");
static string LlmApiKey() => EnvOr("LLM_API_KEY", "");

const int McpTimeoutSeconds = 30;
// A small model on a CPU can take minutes to answer.
const int LlmTimeoutSeconds = 300;

// The only tools that the model is offered, and so the only ones that the
// program runs for it. Every tool description costs prompt tokens, and a
// small model chooses better from a short list.
string[] allowedTools = ["count_rows", "query_database"];

// The most requests to send to the model before giving up, so that a model
// that keeps calling tools cannot run the program for ever.
const int MaxRounds = 5;

// A cap on the length of each reply, for the same reason.
const int MaxTokens = 1024;

const string Question = "How many products in the cookbook_mcp.products table are in stock?";

// Returns at most the first 200 characters of a reply.
static string Shorten(string text) =>
    text.Length > 200 ? text[..200] : text;

// Parses a reply as a JSON object, or returns null if it is not one.
static JsonObject? ParseObject(string text)
{
    try
    {
        return JsonNode.Parse(text) as JsonObject;
    }
    catch (JsonException)
    {
        return null;
    }
}

// Posts a JSON body and returns the HTTP status and the reply's text. The
// two services need different timeouts, so each request carries its own
// cancellation token rather than relying on the client's Timeout.
static async Task<(HttpStatusCode, string)> PostAsync(
    HttpClient client, string url, string? token, JsonNode body, int timeoutSeconds)
{
    using var request = new HttpRequestMessage(HttpMethod.Post, url)
    {
        Content = new StringContent(body.ToJsonString(), Encoding.UTF8, "application/json"),
    };
    if (token is { Length: > 0 })
    {
        request.Headers.Add("Authorization", $"Bearer {token}");
    }
    using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(timeoutSeconds));
    using var response = await client.SendAsync(request, timeout.Token);
    var text = await response.Content.ReadAsStringAsync(timeout.Token);
    return (response.StatusCode, text);
}

// Sends a JSON-RPC request to the MCP Server and returns its result. The
// server answers a JSON-RPC error with HTTP status 200, so the function
// checks the reply for an error member as well as the HTTP status.
static async Task<JsonObject> RpcAsync(HttpClient client, string method, JsonObject parameters)
{
    var message = new JsonObject
    {
        ["jsonrpc"] = "2.0",
        ["id"] = 1,
        ["method"] = method,
        ["params"] = parameters,
    };
    var (status, body) = await PostAsync(
        client, McpUrl() + "/mcp/v1", McpToken(), message, McpTimeoutSeconds);
    if (status != HttpStatusCode.OK)
    {
        throw new McpException($"{method} failed with HTTP {(int)status}: {Shorten(body)}");
    }
    var reply = ParseObject(body);
    if (reply is null || !(reply.ContainsKey("result") || reply.ContainsKey("error")))
    {
        throw new McpException($"{method} failed: unexpected response: {Shorten(body)}");
    }
    if (reply.ContainsKey("error"))
    {
        throw new McpException($"{method} failed: {reply["error"]?["message"]}");
    }
    return reply["result"] as JsonObject
        ?? throw new McpException($"{method} failed: unexpected response: {Shorten(body)}");
}
// --8<-- [end:config]

// --8<-- [start:list_tools]
// Fetches the server's tools with tools/list, keeps the allowed ones, and
// describes each in the form that the Chat Completions API expects. An MCP
// tool and an OpenAI function tool carry the same three things under
// different names: the MCP inputSchema is a JSON Schema, which is what the
// parameters member holds.
static async Task<JsonArray> ListToolsAsync(HttpClient client, string[] allowed)
{
    var result = await RpcAsync(client, "tools/list", new JsonObject());
    var tools = result["tools"] as JsonArray
        ?? throw new McpException("tools/list failed: the reply had no tools");
    var offered = new JsonArray();
    foreach (var tool in tools)
    {
        var name = (string?)tool?["name"];
        if (name is null || !allowed.Contains(name))
        {
            continue;
        }
        offered.Add(new JsonObject
        {
            ["type"] = "function",
            ["function"] = new JsonObject
            {
                ["name"] = name,
                ["description"] = (string?)tool!["description"] ?? "",
                // DeepClone copies the schema, because a JsonNode can
                // belong to only one parent.
                ["parameters"] = tool["inputSchema"]?.DeepClone()
                    ?? throw new McpException($"{name} has no inputSchema"),
            },
        });
    }
    if (offered.Count != allowed.Length)
    {
        throw new McpException(
            $"The server does not offer all of {string.Join(", ", allowed)}");
    }
    return offered;
}
// --8<-- [end:list_tools]

// --8<-- [start:call_tool]
// Runs a tool that the model asked for, and returns the text to send back
// to it. A mistake by the model, such as a tool that it was not offered,
// arguments that are not a JSON object, or SQL that fails, goes back to the
// model as the result, so that it can try again. Only a failure to reach
// the server ends the program.
static async Task<string> CallToolAsync(
    HttpClient client, string[] allowed, string name, string? arguments)
{
    if (!allowed.Contains(name))
    {
        return $"Error: there is no tool named {name}";
    }
    var args = ParseObject(string.IsNullOrEmpty(arguments) ? "{}" : arguments);
    if (args is null)
    {
        return $"Error: the arguments must be a JSON object, not {arguments}";
    }

    var result = await RpcAsync(client, "tools/call", new JsonObject
    {
        ["name"] = name,
        ["arguments"] = args,
    });
    var content = result["content"] as JsonArray
        ?? throw new McpException($"{name} failed: the reply had no content");
    var text = string.Join("\n", content
        .Where(item => (string?)item?["type"] == "text")
        .Select(item => (string?)item?["text"] ?? ""));
    if (result["isError"] is JsonValue isError &&
        isError.TryGetValue(out bool failed) && failed)
    {
        return $"Error: {text}";
    }
    return text;
}
// --8<-- [end:call_tool]

// --8<-- [start:chat]
// Sends the conversation and the tools to the model, and returns the
// message that it replies with.
static async Task<JsonObject> ChatAsync(HttpClient client, JsonArray messages, JsonArray tools)
{
    var request = new JsonObject
    {
        ["model"] = LlmModel(),
        // DeepClone copies the lists, because a JsonNode can belong to
        // only one parent, and the caller keeps adding to messages.
        ["messages"] = messages.DeepClone(),
        ["tools"] = tools.DeepClone(),
        ["max_tokens"] = MaxTokens,
    };
    var (status, body) = await PostAsync(
        client, LlmBaseUrl() + "/chat/completions", LlmApiKey(), request,
        LlmTimeoutSeconds);
    if (status != HttpStatusCode.OK)
    {
        throw new LlmException(
            $"The model request failed with HTTP {(int)status}: {Shorten(body)}");
    }
    // DeepClone detaches the message from the parsed reply, so that the
    // caller can add it to the conversation.
    return (ParseObject(body)?["choices"]?[0]?["message"] as JsonObject)?.DeepClone()
            as JsonObject
        ?? throw new LlmException($"The model's reply had no message: {Shorten(body)}");
}
// --8<-- [end:chat]

// --8<-- [start:ask]
// Asks the question, runs each tool that the model calls, and returns the
// model's answer once it replies without calling one.
static async Task<string> AskAsync(
    HttpClient client, string[] allowed, JsonArray tools, string question)
{
    var messages = new JsonArray
    {
        new JsonObject { ["role"] = "user", ["content"] = question },
    };
    for (var round = 0; round < MaxRounds; round++)
    {
        var message = await ChatAsync(client, messages, tools);
        // The model's own message goes back into the conversation, tool
        // calls and all, so that each result follows the call it answers.
        messages.Add(message);

        if (message["tool_calls"] is not JsonArray { Count: > 0 } calls)
        {
            var answer = ((string?)message["content"] ?? "").Trim();
            if (answer.Length == 0)
            {
                throw new LlmException("The model gave no answer");
            }
            return answer;
        }

        foreach (var call in calls)
        {
            var name = (string?)call?["function"]?["name"]
                ?? throw new LlmException("The model called a tool with no name");
            Console.WriteLine($"Tool call: {name}");
            var result = await CallToolAsync(
                client, allowed, name, (string?)call!["function"]!["arguments"]);
            messages.Add(new JsonObject
            {
                ["role"] = "tool",
                ["tool_call_id"] = (string?)call["id"],
                ["content"] = result,
            });
        }
    }
    throw new LlmException($"The model did not answer within {MaxRounds} rounds");
}
// --8<-- [end:ask]

// --8<-- [start:main]
if (McpToken().Length == 0)
{
    Console.Error.WriteLine("MCP_TOKEN must be set");
    return 1;
}
try
{
    // Each request sets its own timeout, so the client's is turned off.
    using var client = new HttpClient { Timeout = Timeout.InfiniteTimeSpan };
    var tools = await ListToolsAsync(client, allowedTools);
    var answer = await AskAsync(client, allowedTools, tools, Question);
    Console.WriteLine($"Answer: {answer}");
}
// HttpRequestException covers failures to reach a server, such as a
// refused connection, and OperationCanceledException covers a timeout.
// InvalidOperationException and FormatException cover a reply that holds
// a member of the wrong type, which a cast from JsonNode reports.
catch (Exception e) when (
    e is HttpRequestException or OperationCanceledException or McpException
        or LlmException or InvalidOperationException or FormatException)
{
    Console.Error.WriteLine($"Error: {e.Message}");
    return 1;
}
return 0;

// C# requires type declarations to follow the top-level statements, so
// the exceptions that the program throws for an error reply are declared
// here, at the end.
class McpException(string message) : Exception(message);

class LlmException(string message) : Exception(message);
// --8<-- [end:main]
