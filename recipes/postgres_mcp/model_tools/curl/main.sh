#!/usr/bin/env bash
#
# Ellie's Postgres Cookbook
# Letting a language model use the tools of the pgEdge Postgres MCP Server,
# using curl and jq.
#
# These examples are for pgEdge Postgres MCP Server 1.1.0.
#
# Copyright (c) 2026, pgEdge, Inc.
# This code is released under the PostgreSQL License.

# --8<-- [start:imports]
# Stop at the first failed command or unset variable, and treat a failure
# anywhere in a pipeline as a failure of the whole pipeline.
set -euo pipefail

# The script needs curl to make the requests and jq to build the requests
# and read the replies.
for tool in curl jq; do
    command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 1; }
done
# --8<-- [end:imports]

# --8<-- [start:config]
# Read the settings from the environment. The :- and :? forms, unlike - and
# ?, treat an empty variable as unset.
MCP_URL="${MCP_URL:-http://localhost:8080}"
MCP_URL="${MCP_URL%/}"
: "${MCP_TOKEN:?MCP_TOKEN must be set}"

# Any service with an OpenAI-compatible Chat Completions API will do. The
# default is the one that a local Ollama server provides.
LLM_BASE_URL="${LLM_BASE_URL:-http://localhost:11434/v1}"
LLM_BASE_URL="${LLM_BASE_URL%/}"
LLM_MODEL="${LLM_MODEL:-qwen2.5:1.5b}"
LLM_API_KEY="${LLM_API_KEY:-}"

MCP_TIMEOUT_SECONDS=30
# A small model on a CPU can take minutes to answer.
LLM_TIMEOUT_SECONDS=300

# The only tools that the model is offered, and so the only ones that the
# script runs for it. Every tool description costs prompt tokens, and a
# small model chooses better from a short list.
ALLOWED_TOOLS='["count_rows", "query_database"]'

# The most requests to send to the model before giving up, so that a model
# that keeps calling tools cannot run the script for ever.
MAX_ROUNDS=5

# A cap on the length of each reply, for the same reason.
MAX_TOKENS=1024

QUESTION="How many products in the cookbook_mcp.products table are in stock?"

# Posts a JSON body and prints the reply, with the HTTP status on a line of
# its own at the end: post URL TIMEOUT BODY [HEADER_LINE]. A header, such
# as one that carries a token, goes to curl in a file that bash supplies
# through a pipe, so that it never appears in the arguments of the curl
# process, which other users can read in the process list.
post() {
    local url="$1" timeout="$2" body="$3" header="${4:-}"
    curl --silent --show-error \
        --connect-timeout 10 --max-time "$timeout" \
        --header @<(if [[ -n "$header" ]]; then printf '%s\n' "$header"; fi) \
        --header 'Content-Type: application/json' \
        --write-out '\n%{http_code}' --data-binary "$body" "$url"
}

# Sends a JSON-RPC request to the MCP Server and prints its result:
# rpc METHOD PARAMS_JSON. The server answers a JSON-RPC error with HTTP
# status 200, so the function checks the reply for an error member as well
# as the HTTP status.
rpc() {
    local method="$1" request reply status body
    request=$(jq -nc --arg method "$method" --argjson params "$2" \
        '{jsonrpc: "2.0", id: 1, method: $method, params: $params}')
    reply=$(post "$MCP_URL/mcp/v1" "$MCP_TIMEOUT_SECONDS" "$request" \
        "Authorization: Bearer $MCP_TOKEN") || return 1
    status="${reply##*$'\n'}"
    body="${reply%$'\n'*}"
    if [[ "$status" != 200 ]]; then
        echo "$method failed with HTTP $status: ${body:0:200}" >&2
        return 1
    fi
    if ! jq -e 'type == "object" and (has("result") or has("error"))' \
            >/dev/null 2>&1 <<<"$body"; then
        echo "$method failed: unexpected response: ${body:0:200}" >&2
        return 1
    fi
    if jq -e 'has("error")' >/dev/null <<<"$body"; then
        echo "$method failed: $(jq -r '.error.message' <<<"$body")" >&2
        return 1
    fi
    jq -c '.result' <<<"$body"
}
# --8<-- [end:config]

# --8<-- [start:list_tools]
# Fetches the server's tools with tools/list, keeps the allowed ones, and
# prints them as a JSON array in the form that the Chat Completions API
# expects. An MCP tool and an OpenAI function tool carry the same three
# things under different names: the MCP inputSchema is a JSON Schema,
# which is what the parameters member holds.
list_tools() {
    local result offered
    result=$(rpc tools/list '{}') || return 1
    offered=$(jq -c --argjson allowed "$ALLOWED_TOOLS" '
        [.tools[] | select(.name as $n | $allowed | index($n))
         | {type: "function",
            function: {name, description: (.description // ""),
                       parameters: .inputSchema}}]' <<<"$result") || return 1
    if [[ $(jq length <<<"$offered") != $(jq length <<<"$ALLOWED_TOOLS") ]]; then
        echo "The server does not offer all of $ALLOWED_TOOLS" >&2
        return 1
    fi
    printf '%s\n' "$offered"
}
# --8<-- [end:list_tools]

# --8<-- [start:call_tool]
# Runs a tool that the model asked for, and prints the text to send back to
# it: call_tool NAME ARGUMENTS. A mistake by the model, such as a tool that
# it was not offered, arguments that are not a JSON object, or SQL that
# fails, goes back to the model as the result, so that it can try again.
# Only a failure to reach the server ends the script.
call_tool() {
    local name="$1" arguments="${2:-}" args params result text
    if ! jq -e --arg name "$name" 'index($name)' >/dev/null <<<"$ALLOWED_TOOLS"; then
        echo "Error: there is no tool named $name"
        return 0
    fi
    # The -s option reads every value in the string into one array, so
    # that a string holding two objects, or none, is caught too.
    if ! args=$(jq -sc 'if length == 1 and (.[0] | type) == "object"
                         then .[0] else error("not an object") end' \
            2>/dev/null <<<"${arguments:-"{}"}"); then
        echo "Error: the arguments must be a JSON object, not $arguments"
        return 0
    fi

    params=$(jq -nc --arg name "$name" --argjson arguments "$args" \
        '{name: $name, arguments: $arguments}')
    result=$(rpc tools/call "$params") || return 1
    text=$(jq -r '[.content[] | select(.type == "text") | .text // ""]
                  | join("\n")' <<<"$result") || return 1
    if jq -e '.isError == true' >/dev/null <<<"$result"; then
        echo "Error: $text"
    else
        printf '%s\n' "$text"
    fi
}
# --8<-- [end:call_tool]

# --8<-- [start:chat]
# Sends the conversation and the tools to the model, and prints the message
# that it replies with: chat MESSAGES_JSON TOOLS_JSON.
chat() {
    local request header="" reply status body
    request=$(jq -nc --arg model "$LLM_MODEL" --argjson messages "$1" \
        --argjson tools "$2" --argjson max_tokens "$MAX_TOKENS" \
        '{model: $model, messages: $messages, tools: $tools,
          max_tokens: $max_tokens}')
    if [[ -n "$LLM_API_KEY" ]]; then
        header="Authorization: Bearer $LLM_API_KEY"
    fi
    reply=$(post "$LLM_BASE_URL/chat/completions" "$LLM_TIMEOUT_SECONDS" \
        "$request" "$header") || return 1
    status="${reply##*$'\n'}"
    body="${reply%$'\n'*}"
    if [[ "$status" != 200 ]]; then
        echo "The model request failed with HTTP $status: ${body:0:200}" >&2
        return 1
    fi
    if ! jq -ec '.choices[0].message | objects' 2>/dev/null <<<"$body"; then
        echo "The model replied oddly: ${body:0:200}" >&2
        return 1
    fi
}
# --8<-- [end:chat]

# --8<-- [start:ask]
# Asks the question, runs each tool that the model calls, and sets ANSWER
# to the model's answer once it replies without calling one. The answer
# goes in a variable rather than to standard output, because the tool call
# lines that the function prints must reach the terminal as they happen.
ask() {
    local tools="$1" messages message ncalls i id name arguments result round
    messages=$(jq -nc --arg q "$2" '[{role: "user", content: $q}]')
    for ((round = 0; round < MAX_ROUNDS; round++)); do
        message=$(chat "$messages" "$tools") || return 1
        # The model's own message goes back into the conversation, tool
        # calls and all, so that each result follows the call it answers.
        messages=$(jq -c --argjson m "$message" '. + [$m]' <<<"$messages")

        ncalls=$(jq '.tool_calls // [] | length' <<<"$message") || return 1
        if [[ "$ncalls" == 0 ]]; then
            ANSWER=$(jq -r '.content // "" | gsub("^\\s+|\\s+$"; "")' \
                <<<"$message") || return 1
            if [[ -z "$ANSWER" ]]; then
                echo "The model gave no answer" >&2
                return 1
            fi
            return 0
        fi

        for ((i = 0; i < ncalls; i++)); do
            id=$(jq -er ".tool_calls[$i].id" <<<"$message") || return 1
            name=$(jq -er ".tool_calls[$i].function.name" <<<"$message") \
                || return 1
            arguments=$(jq -r ".tool_calls[$i].function.arguments // \"\"" \
                <<<"$message") || return 1
            echo "Tool call: $name"
            result=$(call_tool "$name" "$arguments") || return 1
            messages=$(jq -c --arg id "$id" --arg content "$result" \
                '. + [{role: "tool", tool_call_id: $id, content: $content}]' \
                <<<"$messages")
        done
    done
    echo "The model did not answer within $MAX_ROUNDS rounds" >&2
    return 1
}
# --8<-- [end:ask]

# --8<-- [start:main]
main() {
    local tools
    tools=$(list_tools) || exit 1
    ask "$tools" "$QUESTION" || exit 1
    echo "Answer: $ANSWER"
}

main
# --8<-- [end:main]
