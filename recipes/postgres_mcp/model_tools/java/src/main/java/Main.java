/*
 * Ellie's Postgres Cookbook
 * Letting a language model use the tools of the pgEdge Postgres MCP Server,
 * using java.net.http and Jackson.
 *
 * These examples are for pgEdge Postgres MCP Server 1.1.0.
 *
 * Copyright (c) 2026, pgEdge, Inc.
 * This code is released under the PostgreSQL License.
 */

// --8<-- [start:imports]
import java.io.IOException;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.net.http.HttpTimeoutException;
import java.time.Duration;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;

import tools.jackson.core.JacksonException;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.ObjectMapper;
import tools.jackson.databind.json.JsonMapper;
import tools.jackson.databind.node.ArrayNode;
import tools.jackson.databind.node.ObjectNode;
// --8<-- [end:imports]

public class Main {

    // --8<-- [start:config]
    /** Returns the value of an environment variable, or a fallback. */
    static String envOr(String name, String fallback) {
        String value = System.getenv(name);
        return (value != null && !value.isEmpty()) ? value : fallback;
    }

    static final String MCP_URL =
            envOr("MCP_URL", "http://localhost:8080").replaceAll("/+$", "");
    static final String MCP_TOKEN = envOr("MCP_TOKEN", "");

    // Any service with an OpenAI-compatible Chat Completions API will do.
    // The default is the one that a local Ollama server provides.
    static final String LLM_BASE_URL =
            envOr("LLM_BASE_URL", "http://localhost:11434/v1").replaceAll("/+$", "");
    static final String LLM_MODEL = envOr("LLM_MODEL", "qwen2.5:1.5b");
    static final String LLM_API_KEY = envOr("LLM_API_KEY", "");

    static final Duration MCP_TIMEOUT = Duration.ofSeconds(30);
    // A small model on a CPU can take minutes to answer.
    static final Duration LLM_TIMEOUT = Duration.ofSeconds(300);

    // The only tools that the model is offered, and so the only ones that
    // the program runs for it. Every tool description costs prompt tokens,
    // and a small model chooses better from a short list.
    static final List<String> ALLOWED_TOOLS = List.of("count_rows", "query_database");

    // The most requests to send to the model before giving up, so that a
    // model that keeps calling tools cannot run the program for ever.
    static final int MAX_ROUNDS = 5;

    // A cap on the length of each reply, for the same reason.
    static final int MAX_TOKENS = 1024;

    static final String QUESTION =
            "How many products in the cookbook_mcp.products table are in stock?";

    /** Thrown when the MCP Server rejects a request or replies oddly. */
    static class McpException extends Exception {
        McpException(String message) {
            super(message);
        }
    }

    /** Thrown when the model's service rejects a request or replies oddly. */
    static class LlmException extends Exception {
        LlmException(String message) {
            super(message);
        }
    }

    // A client and a mapper are safe to share, so the program creates
    // only one of each.
    static final HttpClient CLIENT = HttpClient.newBuilder()
            .connectTimeout(MCP_TIMEOUT)
            .build();
    static final ObjectMapper MAPPER = JsonMapper.builder().build();

    /** Returns at most the first 200 characters of a reply. */
    static String shorten(String text) {
        return text.length() > 200 ? text.substring(0, 200) : text;
    }

    /**
     * Sends a request and returns the response with its whole body. The
     * request timeout stops applying once the headers arrive, so a server
     * that stalls part of the way through the body would hang send(); this
     * applies the timeout to the whole exchange instead.
     */
    static HttpResponse<String> send(HttpRequest request, Duration timeout)
            throws IOException, InterruptedException {
        CompletableFuture<HttpResponse<String>> pending =
                CLIENT.sendAsync(request, HttpResponse.BodyHandlers.ofString());
        try {
            return pending.get(timeout.toMillis(), TimeUnit.MILLISECONDS);
        } catch (TimeoutException e) {
            pending.cancel(true);
            throw new HttpTimeoutException("request timed out");
        } catch (ExecutionException e) {
            if (e.getCause() instanceof IOException cause) {
                throw cause;
            }
            throw new IOException(e.getCause());
        }
    }

    /** Parses a reply as a JSON object, or returns null if it is not one. */
    static JsonNode parseObject(String text) {
        try {
            JsonNode node = MAPPER.readTree(text);
            return node.isObject() ? node : null;
        } catch (JacksonException e) {
            return null;
        }
    }

    /**
     * Sends a JSON-RPC request to the MCP Server and returns its result.
     * The server answers a JSON-RPC error with HTTP status 200, so the
     * method checks the reply for an error member as well as the HTTP
     * status.
     */
    static JsonNode rpc(String method, Object params)
            throws IOException, InterruptedException, McpException {
        String message = MAPPER.writeValueAsString(Map.of(
                "jsonrpc", "2.0", "id", 1, "method", method, "params", params));
        HttpRequest request = HttpRequest.newBuilder(URI.create(MCP_URL + "/mcp/v1"))
                .timeout(MCP_TIMEOUT)
                .header("Authorization", "Bearer " + MCP_TOKEN)
                .header("Content-Type", "application/json")
                .POST(HttpRequest.BodyPublishers.ofString(message))
                .build();
        HttpResponse<String> response = send(request, MCP_TIMEOUT);
        if (response.statusCode() != 200) {
            throw new McpException(method + " failed with HTTP "
                    + response.statusCode() + ": " + shorten(response.body()));
        }
        JsonNode reply = parseObject(response.body());
        if (reply == null || !(reply.has("result") || reply.has("error"))) {
            throw new McpException(method + " failed: unexpected response: "
                    + shorten(response.body()));
        }
        if (reply.has("error")) {
            throw new McpException(method + " failed: "
                    + reply.path("error").path("message").asString());
        }
        return reply.path("result");
    }
    // --8<-- [end:config]

    // --8<-- [start:list_tools]
    /**
     * Fetches the server's tools with tools/list, keeps the allowed ones,
     * and describes each in the form that the Chat Completions API expects.
     * An MCP tool and an OpenAI function tool carry the same three things
     * under different names: the MCP inputSchema is a JSON Schema, which is
     * what the parameters member holds.
     */
    static ArrayNode listTools() throws IOException, InterruptedException, McpException {
        JsonNode tools = rpc("tools/list", Map.of()).path("tools");
        if (!tools.isArray()) {
            throw new McpException("tools/list returned no list of tools");
        }
        ArrayNode offered = MAPPER.createArrayNode();
        for (JsonNode tool : tools) {
            if (!ALLOWED_TOOLS.contains(tool.path("name").asString())) {
                continue;
            }
            ObjectNode function = MAPPER.createObjectNode();
            function.put("name", tool.path("name").asString());
            function.put("description", tool.path("description").asString(""));
            function.set("parameters", tool.path("inputSchema"));
            ObjectNode entry = MAPPER.createObjectNode();
            entry.put("type", "function");
            entry.set("function", function);
            offered.add(entry);
        }
        if (offered.size() != ALLOWED_TOOLS.size()) {
            throw new McpException("The server does not offer all of " + ALLOWED_TOOLS);
        }
        return offered;
    }
    // --8<-- [end:list_tools]

    // --8<-- [start:call_tool]
    /**
     * Runs a tool that the model asked for, and returns the text to send
     * back to it. A mistake by the model, such as a tool that it was not
     * offered, arguments that are not a JSON object, or SQL that fails,
     * goes back to the model as the result, so that it can try again.
     * Only a failure to reach the server ends the program.
     */
    static String callTool(String name, String arguments)
            throws IOException, InterruptedException, McpException {
        if (!ALLOWED_TOOLS.contains(name)) {
            return "Error: there is no tool named " + name;
        }
        JsonNode args = parseObject(arguments.isEmpty() ? "{}" : arguments);
        if (args == null) {
            return "Error: the arguments must be a JSON object, not " + arguments;
        }

        JsonNode result = rpc("tools/call", Map.of("name", name, "arguments", args));
        StringBuilder text = new StringBuilder();
        for (JsonNode item : result.path("content")) {
            if ("text".equals(item.path("type").asString())) {
                if (!text.isEmpty()) {
                    text.append('\n');
                }
                text.append(item.path("text").asString(""));
            }
        }
        if (result.path("isError").asBoolean(false)) {
            return "Error: " + text;
        }
        return text.toString();
    }
    // --8<-- [end:call_tool]

    // --8<-- [start:chat]
    /**
     * Sends the conversation and the tools to the model, and returns the
     * message that it replies with.
     */
    static JsonNode chat(ArrayNode messages, ArrayNode tools)
            throws IOException, InterruptedException, LlmException {
        ObjectNode body = MAPPER.createObjectNode();
        body.put("model", LLM_MODEL);
        body.set("messages", messages);
        body.set("tools", tools);
        body.put("max_tokens", MAX_TOKENS);
        HttpRequest.Builder builder = HttpRequest
                .newBuilder(URI.create(LLM_BASE_URL + "/chat/completions"))
                .timeout(LLM_TIMEOUT)
                .header("Content-Type", "application/json")
                .POST(HttpRequest.BodyPublishers.ofString(MAPPER.writeValueAsString(body)));
        if (!LLM_API_KEY.isEmpty()) {
            builder.header("Authorization", "Bearer " + LLM_API_KEY);
        }
        HttpResponse<String> response = send(builder.build(), LLM_TIMEOUT);
        if (response.statusCode() != 200) {
            throw new LlmException("The model request failed with HTTP "
                    + response.statusCode() + ": " + shorten(response.body()));
        }
        JsonNode reply = parseObject(response.body());
        JsonNode message = reply == null ? null
                : reply.path("choices").path(0).path("message");
        if (message == null || !message.isObject()) {
            throw new LlmException("The model sent an unexpected response: "
                    + shorten(response.body()));
        }
        return message;
    }
    // --8<-- [end:chat]

    // --8<-- [start:ask]
    /**
     * Asks the question, runs each tool that the model calls, and returns
     * the model's answer once it replies without calling one.
     */
    static String ask(ArrayNode tools, String question)
            throws IOException, InterruptedException, McpException, LlmException {
        ArrayNode messages = MAPPER.createArrayNode();
        messages.addObject().put("role", "user").put("content", question);
        for (int round = 0; round < MAX_ROUNDS; round++) {
            JsonNode message = chat(messages, tools);
            // The model's own message goes back into the conversation, tool
            // calls and all, so that each result follows the call it
            // answers.
            messages.add(message);

            JsonNode calls = message.path("tool_calls");
            if (!calls.isArray() || calls.isEmpty()) {
                String answer = message.path("content").asString("").strip();
                if (answer.isEmpty()) {
                    throw new LlmException("The model gave no answer");
                }
                return answer;
            }

            for (JsonNode call : calls) {
                String name = call.path("function").path("name").asString("");
                System.out.println("Tool call: " + name);
                JsonNode arguments = call.path("function").path("arguments");
                // The arguments arrive as a string of JSON, not as an
                // object, so a model can send any text at all.
                String result = callTool(name,
                        arguments.isString() ? arguments.stringValue() : arguments.toString());
                messages.addObject()
                        .put("role", "tool")
                        .put("tool_call_id", call.path("id").asString(""))
                        .put("content", result);
            }
        }
        throw new LlmException("The model did not answer within " + MAX_ROUNDS + " rounds");
    }
    // --8<-- [end:ask]

    // --8<-- [start:main]
    public static void main(String[] args) {
        if (MCP_TOKEN.isEmpty()) {
            System.err.println("MCP_TOKEN must be set");
            System.exit(1);
        }
        try {
            ArrayNode tools = listTools();
            String answer = ask(tools, QUESTION);
            System.out.println("Answer: " + answer);
        // IOException covers failures to reach a server, such as a refused
        // connection or a timeout. The message of a refused connection can
        // be empty, so print the exception itself, which includes its type.
        } catch (IOException | InterruptedException e) {
            System.err.println("Error: " + e);
            System.exit(1);
        } catch (McpException | LlmException e) {
            System.err.println("Error: " + e.getMessage());
            System.exit(1);
        }
    }
    // --8<-- [end:main]
}
