/*
 * Ellie's Postgres Cookbook
 * Letting a language model use the tools of the pgEdge Postgres MCP Server,
 * using the built-in fetch.
 *
 * These examples are for pgEdge Postgres MCP Server 1.1.0.
 *
 * Copyright (c) 2026, pgEdge, Inc.
 * This code is released under the PostgreSQL License.
 */

// --8<-- [start:imports]
// Node.js provides fetch and AbortSignal as globals, so this program
// imports nothing.
// --8<-- [end:imports]

// --8<-- [start:config]
// The || operator, unlike ??, also treats an empty variable as unset.
const mcpUrl = (process.env.MCP_URL || "http://localhost:8080").replace(/\/+$/, "");
const mcpToken = process.env.MCP_TOKEN || "";

// Any service with an OpenAI-compatible Chat Completions API will do. The
// default is the one that a local Ollama server provides.
const llmBaseUrl = (process.env.LLM_BASE_URL || "http://localhost:11434/v1").replace(/\/+$/, "");
const llmModel = process.env.LLM_MODEL || "qwen2.5:1.5b";
const llmApiKey = process.env.LLM_API_KEY || "";

const mcpTimeoutMs = 30_000;
// A small model on a CPU can take minutes to answer.
const llmTimeoutMs = 300_000;

// The only tools that the model is offered, and so the only ones that the
// program runs for it. Every tool description costs prompt tokens, and a
// small model chooses better from a short list.
const allowedTools = ["count_rows", "query_database"];

// The most requests to send to the model before giving up, so that a model
// that keeps calling tools cannot run the program for ever.
const maxRounds = 5;

// A cap on the length of each reply, for the same reason.
const maxTokens = 1024;

const question = "How many products in the cookbook_mcp.products table are in stock?";

// Sends a JSON-RPC request to the MCP Server and returns its result. The
// server answers a JSON-RPC error with HTTP status 200, so the function
// checks the reply for an error member as well as the HTTP status.
async function rpc(method: string, params: object): Promise<any> {
  const response = await fetch(`${mcpUrl}/mcp/v1`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${mcpToken}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
    signal: AbortSignal.timeout(mcpTimeoutMs),
  });
  const text = await response.text();
  if (response.status !== 200) {
    throw new Error(`${method} failed with HTTP ${response.status}: ${text.slice(0, 200)}`);
  }
  let reply: any;
  try {
    reply = JSON.parse(text);
  } catch {
    reply = undefined;
  }
  if (typeof reply !== "object" || reply === null || !("result" in reply || "error" in reply)) {
    throw new Error(`${method} failed: unexpected response: ${text.slice(0, 200)}`);
  }
  if ("error" in reply) {
    throw new Error(`${method} failed: ${reply.error?.message}`);
  }
  return reply.result;
}
// --8<-- [end:config]

// --8<-- [start:list_tools]
// Fetches the server's tools with tools/list, keeps the allowed ones, and
// describes each in the form that the Chat Completions API expects. An MCP
// tool and an OpenAI function tool carry the same three things under
// different names: the MCP inputSchema is a JSON Schema, which is what the
// parameters member holds.
async function listTools(): Promise<object[]> {
  const result = await rpc("tools/list", {});
  if (!Array.isArray(result?.tools)) {
    throw new Error("tools/list failed: the result has no list of tools");
  }
  const offered = result.tools
    .filter((tool: any) => allowedTools.includes(tool.name))
    .map((tool: any) => ({
      type: "function",
      function: {
        name: tool.name,
        description: tool.description || "",
        parameters: tool.inputSchema,
      },
    }));
  if (offered.length !== allowedTools.length) {
    throw new Error(`The server does not offer all of ${allowedTools.join(", ")}`);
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
async function callTool(name: string, args: string): Promise<string> {
  if (!allowedTools.includes(name)) {
    return `Error: there is no tool named ${name}`;
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(args || "{}");
  } catch {
    parsed = undefined;
  }
  // JSON.parse also accepts an array or a bare value, which a tool
  // cannot take as its arguments.
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
    return `Error: the arguments must be a JSON object, not ${args}`;
  }

  const result = await rpc("tools/call", { name, arguments: parsed });
  if (!Array.isArray(result?.content)) {
    throw new Error(`tools/call failed: the result has no content`);
  }
  const text = result.content
    .filter((item: any) => item.type === "text")
    .map((item: any) => item.text ?? "")
    .join("\n");
  return result.isError ? `Error: ${text}` : text;
}
// --8<-- [end:call_tool]

// --8<-- [start:chat]
// Sends the conversation and the tools to the model, and returns the
// message that it replies with.
async function chat(messages: object[], tools: object[]): Promise<any> {
  const headers: Record<string, string> = { "Content-Type": "application/json" };
  if (llmApiKey) {
    headers.Authorization = `Bearer ${llmApiKey}`;
  }
  const response = await fetch(`${llmBaseUrl}/chat/completions`, {
    method: "POST",
    headers,
    body: JSON.stringify({ model: llmModel, messages, tools, max_tokens: maxTokens }),
    signal: AbortSignal.timeout(llmTimeoutMs),
  });
  const text = await response.text();
  if (response.status !== 200) {
    throw new Error(`The model request failed with HTTP ${response.status}: ${text.slice(0, 200)}`);
  }
  const message = JSON.parse(text)?.choices?.[0]?.message;
  if (typeof message !== "object" || message === null) {
    throw new Error(`The model replied oddly: ${text.slice(0, 200)}`);
  }
  return message;
}
// --8<-- [end:chat]

// --8<-- [start:ask]
// Asks the question, runs each tool that the model calls, and returns the
// model's answer once it replies without calling one.
async function ask(tools: object[], prompt: string): Promise<string> {
  const messages: object[] = [{ role: "user", content: prompt }];
  for (let round = 0; round < maxRounds; round++) {
    const message = await chat(messages, tools);
    // The model's own message goes back into the conversation, tool calls
    // and all, so that each result follows the call it answers.
    messages.push(message);

    const calls: any[] = message.tool_calls || [];
    if (calls.length === 0) {
      const answer = (message.content || "").trim();
      if (!answer) {
        throw new Error("The model gave no answer");
      }
      return answer;
    }

    for (const call of calls) {
      const name = call.function.name;
      console.log(`Tool call: ${name}`);
      const result = await callTool(name, call.function.arguments);
      messages.push({ role: "tool", tool_call_id: call.id, content: result });
    }
  }
  throw new Error(`The model did not answer within ${maxRounds} rounds`);
}
// --8<-- [end:ask]

// --8<-- [start:main]
// Returns a readable description of an error. fetch reports a connection
// failure as a TypeError with the cause (often an AggregateError, whose
// own message is empty) attached.
function describe(err: unknown): string {
  if (err instanceof AggregateError) {
    return err.errors.map(describe).join("; ");
  }
  if (err instanceof Error) {
    return err.cause ? `${err.message}: ${describe(err.cause)}` : err.message;
  }
  return String(err);
}

async function main(): Promise<number> {
  if (!mcpToken) {
    console.error("MCP_TOKEN must be set");
    return 1;
  }
  try {
    const tools = await listTools();
    const answer = await ask(tools, question);
    console.log(`Answer: ${answer}`);
    return 0;
  } catch (err) {
    console.error(`Error: ${describe(err)}`);
    return 1;
  }
}

process.exitCode = await main();
// --8<-- [end:main]
