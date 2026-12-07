"""
Ellie's Postgres Cookbook
Letting a language model use the tools of the pgEdge Postgres MCP Server,
using httpx.

These examples are for pgEdge Postgres MCP Server 1.1.0.

Copyright (c) 2026, pgEdge, Inc.
This code is released under the PostgreSQL License.
"""

# --8<-- [start:imports]
import json
import os
import sys

import httpx
# --8<-- [end:imports]


# --8<-- [start:config]
# The or operator treats an empty variable as unset.
MCP_URL = (os.environ.get("MCP_URL") or "http://localhost:8080").rstrip("/")
MCP_TOKEN = os.environ.get("MCP_TOKEN") or ""

# Any service with an OpenAI-compatible Chat Completions API will do. The
# default is the one that a local Ollama server provides.
LLM_BASE_URL = (os.environ.get("LLM_BASE_URL")
                or "http://localhost:11434/v1").rstrip("/")
LLM_MODEL = os.environ.get("LLM_MODEL") or "qwen2.5:1.5b"
LLM_API_KEY = os.environ.get("LLM_API_KEY") or ""

MCP_TIMEOUT_SECONDS = 30
# A small model on a CPU can take minutes to answer.
LLM_TIMEOUT_SECONDS = 300

# The only tools that the model is offered, and so the only ones that the
# program runs for it. Every tool description costs prompt tokens, and a
# small model chooses better from a short list.
ALLOWED_TOOLS = ["count_rows", "query_database"]

# The most requests to send to the model before giving up, so that a model
# that keeps calling tools cannot run the program for ever.
MAX_ROUNDS = 5

# A cap on the length of each reply, for the same reason.
MAX_TOKENS = 1024

QUESTION = "How many products in the cookbook_mcp.products table are in stock?"


class McpError(Exception):
    """Raised when the MCP Server rejects a request or replies oddly."""


class LlmError(Exception):
    """Raised when the model's service rejects a request or replies oddly."""


def rpc(client: httpx.Client, method: str, params: dict) -> dict:
    """Sends a JSON-RPC request to the MCP Server and returns its result.

    The server answers a JSON-RPC error with HTTP status 200, so the
    function checks the reply for an error member as well as the HTTP
    status.
    """
    response = client.post(
        f"{MCP_URL}/mcp/v1",
        headers={"Authorization": f"Bearer {MCP_TOKEN}"},
        json={"jsonrpc": "2.0", "id": 1, "method": method, "params": params},
        timeout=MCP_TIMEOUT_SECONDS,
    )
    if response.status_code != 200:
        raise McpError(f"{method} failed with HTTP {response.status_code}: "
                       f"{response.text[:200]}")
    try:
        reply = response.json()
    except ValueError:
        reply = None
    if not isinstance(reply, dict) or not ("result" in reply or "error" in reply):
        raise McpError(f"{method} failed: unexpected response: "
                       f"{response.text[:200]}")
    if "error" in reply:
        raise McpError(f"{method} failed: {reply['error'].get('message')}")
    return reply["result"]
# --8<-- [end:config]


# --8<-- [start:list_tools]
def list_tools(client: httpx.Client) -> list[dict]:
    """Fetches the server's tools with tools/list, keeps the allowed ones,
    and describes each in the form that the Chat Completions API expects.

    An MCP tool and an OpenAI function tool carry the same three things
    under different names: the MCP inputSchema is a JSON Schema, which is
    what the parameters member holds.
    """
    tools = rpc(client, "tools/list", {})["tools"]
    offered = [
        {"type": "function",
         "function": {"name": tool["name"],
                      "description": tool.get("description") or "",
                      "parameters": tool["inputSchema"]}}
        for tool in tools if tool["name"] in ALLOWED_TOOLS
    ]
    if len(offered) != len(ALLOWED_TOOLS):
        raise McpError(f"The server does not offer all of {ALLOWED_TOOLS}")
    return offered
# --8<-- [end:list_tools]


# --8<-- [start:call_tool]
def call_tool(client: httpx.Client, name: str, arguments: str) -> str:
    """Runs a tool that the model asked for, and returns the text to send
    back to it.

    A mistake by the model, such as a tool that it was not offered,
    arguments that are not a JSON object, or SQL that fails, goes back to
    the model as the result, so that it can try again. Only a failure to
    reach the server ends the program.
    """
    if name not in ALLOWED_TOOLS:
        return f"Error: there is no tool named {name}"
    try:
        args = json.loads(arguments or "{}")
    except ValueError:
        args = None
    if not isinstance(args, dict):
        return f"Error: the arguments must be a JSON object, not {arguments}"

    result = rpc(client, "tools/call", {"name": name, "arguments": args})
    text = "\n".join(item.get("text", "") for item in result["content"]
                     if item.get("type") == "text")
    if result.get("isError"):
        return f"Error: {text}"
    return text
# --8<-- [end:call_tool]


# --8<-- [start:chat]
def chat(client: httpx.Client, messages: list[dict],
         tools: list[dict]) -> dict:
    """Sends the conversation and the tools to the model, and returns the
    message that it replies with."""
    headers = {}
    if LLM_API_KEY:
        headers["Authorization"] = f"Bearer {LLM_API_KEY}"
    response = client.post(
        f"{LLM_BASE_URL}/chat/completions",
        headers=headers,
        json={"model": LLM_MODEL, "messages": messages, "tools": tools,
              "max_tokens": MAX_TOKENS},
        timeout=LLM_TIMEOUT_SECONDS,
    )
    if response.status_code != 200:
        raise LlmError(f"The model request failed with HTTP "
                       f"{response.status_code}: {response.text[:200]}")
    return response.json()["choices"][0]["message"]
# --8<-- [end:chat]


# --8<-- [start:ask]
def ask(client: httpx.Client, tools: list[dict], question: str) -> str:
    """Asks the question, runs each tool that the model calls, and returns
    the model's answer once it replies without calling one."""
    messages = [{"role": "user", "content": question}]
    for _ in range(MAX_ROUNDS):
        message = chat(client, messages, tools)
        # The model's own message goes back into the conversation, tool
        # calls and all, so that each result follows the call it answers.
        messages.append(message)

        calls = message.get("tool_calls") or []
        if not calls:
            answer = (message.get("content") or "").strip()
            if not answer:
                raise LlmError("The model gave no answer")
            return answer

        for call in calls:
            name = call["function"]["name"]
            print(f"Tool call: {name}")
            result = call_tool(client, name, call["function"]["arguments"])
            messages.append({"role": "tool", "tool_call_id": call["id"],
                             "content": result})
    raise LlmError(f"The model did not answer within {MAX_ROUNDS} rounds")
# --8<-- [end:ask]


# --8<-- [start:main]
def main() -> int:
    if not MCP_TOKEN:
        print("MCP_TOKEN must be set", file=sys.stderr)
        return 1
    try:
        with httpx.Client() as client:
            tools = list_tools(client)
            answer = ask(client, tools, QUESTION)
            print(f"Answer: {answer}")
    # httpx.HTTPError is the base class for failures to reach a server,
    # such as a refused connection or a timeout. KeyError, IndexError,
    # TypeError, AttributeError and ValueError cover a reply that lacks the
    # members the program reads, or holds one of the wrong type or form.
    except (httpx.HTTPError, McpError, LlmError, KeyError, IndexError,
            TypeError, AttributeError, ValueError) as e:
        print(f"Error: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
# --8<-- [end:main]
