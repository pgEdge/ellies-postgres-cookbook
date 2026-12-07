# Letting a Model Call the Tools

This recipe gives a language model the tools of a pgEdge Postgres MCP Server,
and lets the model decide which to call to answer a question about the data.
The program fetches the server's tools with `tools/list`, describes two of them
to the model in the form that the OpenAI-compatible Chat Completions API
expects, runs each tool that the model asks for with `tools/call`, and sends
the result back, until the model replies with an answer. The program speaks
only the Model Context Protocol to the server, so it works with any MCP Server
that offers the same tools. Each step shows the code in every supported
language; selecting a language tab switches every tab on the site to that
language.

These examples are for pgEdge Postgres MCP Server 1.1.0.

The program prints output like the following, although the model chooses the
tools and words the answer, so both can differ from one run to the next:

```text
Tool call: count_rows
Answer: There are 4 products in stock.
```

## Understanding the Tool Loop

The model never runs anything itself. Each request to the model carries the
conversation so far and a description of each tool that it may call: a name, a
description in plain English, and a JSON Schema for the arguments. The model
replies either with text, which is its answer, or with one or more tool calls,
each of which names a tool and gives the arguments as a string of JSON. The
program runs each call against the MCP Server, adds the model's message and one
`tool` message for each result to the conversation, and asks again.

An MCP tool already carries the three things that the model needs, under
different names: the `inputSchema` of an MCP tool is the JSON Schema that goes
in the `parameters` member of a Chat Completions tool. The program offers the
model only the `count_rows` and `query_database` tools, and refuses to run any
other, because every tool description adds to the size of each request, and a
small model chooses better from a short list.

A model can make mistakes: it can ask for a tool that it was not offered, send
arguments that are not a JSON object, or write SQL that fails. The program
sends each of these back to the model as the tool's result, starting with
`Error:`, so that the model can try again, and ends only when the server or the
model's service cannot be reached. It also stops after five requests to the
model, and caps the length of each reply, so that a model that keeps calling
tools cannot run for ever.

## Preparing the Ingredients

The examples need a running pgEdge Postgres MCP Server in HTTP mode with
authentication turned on, and an API token that it accepts. The
`scripts/start_postgres_mcp.sh` script in the
[cookbook repository](https://github.com/pgEdge/ellies-postgres-cookbook)
starts a test server in Docker. The script creates a `cookbook_mcp` schema in
the cookbook test PostgreSQL server (which `scripts/start_test_server.sh`
starts) holding a `products` table of made-up products. It then generates a
token, starts the server, and prints the `MCP_URL` and `MCP_TOKEN` values that
the examples read from the environment.

The examples also need a service with an OpenAI-compatible Chat Completions API
and a model that supports tool calling. By default they use a local
[Ollama](https://ollama.com/) server and the `qwen2.5:1.5b` model, which you
can install with the following command:

```bash
ollama pull qwen2.5:1.5b
```

The server speaks the Model Context Protocol (MCP), which is built on JSON-RPC
2.0. A client sends each request as a `POST` to `/mcp/v1` with the token in an
`Authorization: Bearer` header, and the server replies with a JSON object that
holds either a `result` or an `error`. The server replies with HTTP 200 to a
JSON-RPC error as well as to a success, so each program checks the reply for an
`error` member as well as the HTTP status. No program prints the token or the
model service's API key.

The following table lists the HTTP client that each example uses, for both the
MCP Server and the model's service:

| Language   | HTTP client                                                                                  |
|------------|----------------------------------------------------------------------------------------------|
| Python     | [httpx](https://www.python-httpx.org/)                                                       |
| TypeScript | The `fetch` function that Node.js provides                                                   |
| Java       | The `java.net.http` package, with [Jackson](https://github.com/FasterXML/jackson) for JSON   |
| C#         | The `HttpClient` class and `System.Text.Json`, which .NET provides                           |
| Go         | The `net/http` package                                                                       |
| Rust       | [reqwest](https://docs.rs/reqwest/), with [serde_json](https://docs.rs/serde_json/) for JSON |
| Ruby       | `Net::HTTP` and `json` from the standard library                                             |
| curl       | [curl](https://curl.se/) and [jq](https://jqlang.org/)                                       |

The following tabs show the dependency declaration from each example project;
the TypeScript project needs only the compiler and the Node.js type
definitions, the Java project adds Jackson, the Rust project adds reqwest and
serde_json, and the C#, Go and Ruby projects need nothing beyond their standard
libraries:

<!-- deps -->
=== "Python"

    ```text
    --8<-- "recipes/postgres_mcp/model_tools/python/requirements.txt:deps"
    ```

=== "TypeScript"

    ```json
    --8<-- "recipes/postgres_mcp/model_tools/typescript/package.json"
    ```

=== "Java"

    ```xml
    --8<-- "recipes/postgres_mcp/model_tools/java/pom.xml:deps"
    ```

=== "C#"

    ```xml
    --8<-- "recipes/postgres_mcp/model_tools/csharp/ModelTools.csproj:deps"
    ```

=== "Go"

    ```text
    --8<-- "recipes/postgres_mcp/model_tools/go/go.mod:deps"
    ```

=== "Rust"

    ```toml
    --8<-- "recipes/postgres_mcp/model_tools/rust/Cargo.toml:deps"
    ```

=== "Ruby"

    ```ruby
    --8<-- "recipes/postgres_mcp/model_tools/ruby/Gemfile:deps"
    ```

## Importing the Libraries

Each program begins by importing the HTTP client, along with any standard
library modules that it uses. The TypeScript program imports nothing, because
Node.js provides `fetch` as a global, and the curl script checks that `curl`
and `jq` are installed. The following tabs show the imports for each language:

<!-- imports -->
=== "Python"

    ```python
    --8<-- "recipes/postgres_mcp/model_tools/python/main.py:imports"
    ```

=== "TypeScript"

    ```typescript
    --8<-- "recipes/postgres_mcp/model_tools/typescript/main.ts:imports"
    ```

=== "Java"

    ```java
    --8<-- "recipes/postgres_mcp/model_tools/java/src/main/java/Main.java:imports"
    ```

=== "C#"

    ```csharp
    --8<-- "recipes/postgres_mcp/model_tools/csharp/Program.cs:imports"
    ```

=== "Go"

    ```go
    --8<-- "recipes/postgres_mcp/model_tools/go/main.go:imports"
    ```

=== "Rust"

    ```rust
    --8<-- "recipes/postgres_mcp/model_tools/rust/src/main.rs:imports"
    ```

=== "Ruby"

    ```ruby
    --8<-- "recipes/postgres_mcp/model_tools/ruby/main.rb:imports"
    ```

=== "curl"

    ```bash
    --8<-- "recipes/postgres_mcp/model_tools/curl/main.sh:imports"
    ```

## Configuring the Program

The examples read their settings from the following environment variables,
and treat an empty value as unset:

| Variable       | Default                     | Description                                          |
|----------------|-----------------------------|------------------------------------------------------|
| `MCP_URL`      | `http://localhost:8080`     | The base URL of the MCP Server.                      |
| `MCP_TOKEN`    | None; it must be set        | An API token for the server.                         |
| `LLM_BASE_URL` | `http://localhost:11434/v1` | The base URL of the Chat Completions API.            |
| `LLM_MODEL`    | `qwen2.5:1.5b`              | The model, which must support tool calling.          |
| `LLM_API_KEY`  | None                        | An API key for the model's service, if it needs one. |

Each program allows 30 seconds for a reply from the MCP Server, and 300 seconds
for one from the model, because a small model running on a CPU can take minutes
to answer. The program sends `LLM_API_KEY` as a bearer token only when it is
set, since a local Ollama server needs none.

Any service with an OpenAI-compatible Chat Completions API and tool calling
will do. For OpenAI, set `LLM_BASE_URL` to `https://api.openai.com/v1` and
`LLM_API_KEY` to an OpenAI API key. Anthropic offers an
[OpenAI SDK compatibility layer](https://platform.claude.com/docs/en/cli-sdks-libraries/libraries/openai-sdk)
at `https://api.anthropic.com/v1`, which takes an Anthropic API key and a model
such as `claude-opus-5-5`; Anthropic describes it as intended for testing and
comparing models rather than for production, which should use the Claude API
itself. The programs send no `temperature`, because recent Claude models reject
a value below 1 through that layer, and they leave the choice of tool to the
model, which is the only choice that every Claude model accepts there.

The helper that calls the MCP Server sends a JSON-RPC request and returns its
`result`, and fails if the server replies with an error. The following tabs
show how each program reads its settings, and how it calls the server:

<!-- config -->
=== "Python"

    ```python
    --8<-- "recipes/postgres_mcp/model_tools/python/main.py:config"
    ```

=== "TypeScript"

    ```typescript
    --8<-- "recipes/postgres_mcp/model_tools/typescript/main.ts:config"
    ```

=== "Java"

    ```java
    --8<-- "recipes/postgres_mcp/model_tools/java/src/main/java/Main.java:config"
    ```

=== "C#"

    ```csharp
    --8<-- "recipes/postgres_mcp/model_tools/csharp/Program.cs:config"
    ```

=== "Go"

    ```go
    --8<-- "recipes/postgres_mcp/model_tools/go/main.go:config"
    ```

=== "Rust"

    ```rust
    --8<-- "recipes/postgres_mcp/model_tools/rust/src/main.rs:config"
    ```

=== "Ruby"

    ```ruby
    --8<-- "recipes/postgres_mcp/model_tools/ruby/main.rb:config"
    ```

=== "curl"

    ```bash
    --8<-- "recipes/postgres_mcp/model_tools/curl/main.sh:config"
    ```

## Describing the Tools to the Model

The program calls `tools/list`, keeps the tools that it offers to the model,
and copies the name, description and input schema of each into a Chat
Completions tool of type `function`. It fails if the server does not offer
both tools, rather than ask the model a question that it cannot answer. The
following tabs show how each program lists the tools:

<!-- list_tools -->
=== "Python"

    ```python
    --8<-- "recipes/postgres_mcp/model_tools/python/main.py:list_tools"
    ```

=== "TypeScript"

    ```typescript
    --8<-- "recipes/postgres_mcp/model_tools/typescript/main.ts:list_tools"
    ```

=== "Java"

    ```java
    --8<-- "recipes/postgres_mcp/model_tools/java/src/main/java/Main.java:list_tools"
    ```

=== "C#"

    ```csharp
    --8<-- "recipes/postgres_mcp/model_tools/csharp/Program.cs:list_tools"
    ```

=== "Go"

    ```go
    --8<-- "recipes/postgres_mcp/model_tools/go/main.go:list_tools"
    ```

=== "Rust"

    ```rust
    --8<-- "recipes/postgres_mcp/model_tools/rust/src/main.rs:list_tools"
    ```

=== "Ruby"

    ```ruby
    --8<-- "recipes/postgres_mcp/model_tools/ruby/main.rb:list_tools"
    ```

=== "curl"

    ```bash
    --8<-- "recipes/postgres_mcp/model_tools/curl/main.sh:list_tools"
    ```

## Running a Tool

The model gives a tool's arguments as a string of JSON, which the program
parses and checks before it calls `tools/call`. A tool that fails still
returns a result rather than a JSON-RPC error, with `isError` set to `true` and
the error message as its text; the program sends that message back to the
model, which can then correct its SQL or its arguments. The following tabs
show how each program runs a tool that the model asks for:

<!-- call_tool -->
=== "Python"

    ```python
    --8<-- "recipes/postgres_mcp/model_tools/python/main.py:call_tool"
    ```

=== "TypeScript"

    ```typescript
    --8<-- "recipes/postgres_mcp/model_tools/typescript/main.ts:call_tool"
    ```

=== "Java"

    ```java
    --8<-- "recipes/postgres_mcp/model_tools/java/src/main/java/Main.java:call_tool"
    ```

=== "C#"

    ```csharp
    --8<-- "recipes/postgres_mcp/model_tools/csharp/Program.cs:call_tool"
    ```

=== "Go"

    ```go
    --8<-- "recipes/postgres_mcp/model_tools/go/main.go:call_tool"
    ```

=== "Rust"

    ```rust
    --8<-- "recipes/postgres_mcp/model_tools/rust/src/main.rs:call_tool"
    ```

=== "Ruby"

    ```ruby
    --8<-- "recipes/postgres_mcp/model_tools/ruby/main.rb:call_tool"
    ```

=== "curl"

    ```bash
    --8<-- "recipes/postgres_mcp/model_tools/curl/main.sh:call_tool"
    ```

## Asking the Model

Each request to the model sends the model name, the conversation, the tools,
and `max_tokens`, which caps the length of the reply. The program reads the
first choice's `message`, which holds either the answer in `content` or the
calls in `tool_calls`. The following tabs show the request:

<!-- chat -->
=== "Python"

    ```python
    --8<-- "recipes/postgres_mcp/model_tools/python/main.py:chat"
    ```

=== "TypeScript"

    ```typescript
    --8<-- "recipes/postgres_mcp/model_tools/typescript/main.ts:chat"
    ```

=== "Java"

    ```java
    --8<-- "recipes/postgres_mcp/model_tools/java/src/main/java/Main.java:chat"
    ```

=== "C#"

    ```csharp
    --8<-- "recipes/postgres_mcp/model_tools/csharp/Program.cs:chat"
    ```

=== "Go"

    ```go
    --8<-- "recipes/postgres_mcp/model_tools/go/main.go:chat"
    ```

=== "Rust"

    ```rust
    --8<-- "recipes/postgres_mcp/model_tools/rust/src/main.rs:chat"
    ```

=== "Ruby"

    ```ruby
    --8<-- "recipes/postgres_mcp/model_tools/ruby/main.rb:chat"
    ```

=== "curl"

    ```bash
    --8<-- "recipes/postgres_mcp/model_tools/curl/main.sh:chat"
    ```

## Running the Loop

The conversation starts with the question as a `user` message. After each
reply, the program adds the model's own message to the conversation, tool calls
and all, and then one `tool` message for each call, which carries the call's
`id` in `tool_call_id` so that the model can match each result to the call
that it answers. When a reply has no tool calls, its text is the answer. The
following tabs show the loop:

<!-- ask -->
=== "Python"

    ```python
    --8<-- "recipes/postgres_mcp/model_tools/python/main.py:ask"
    ```

=== "TypeScript"

    ```typescript
    --8<-- "recipes/postgres_mcp/model_tools/typescript/main.ts:ask"
    ```

=== "Java"

    ```java
    --8<-- "recipes/postgres_mcp/model_tools/java/src/main/java/Main.java:ask"
    ```

=== "C#"

    ```csharp
    --8<-- "recipes/postgres_mcp/model_tools/csharp/Program.cs:ask"
    ```

=== "Go"

    ```go
    --8<-- "recipes/postgres_mcp/model_tools/go/main.go:ask"
    ```

=== "Rust"

    ```rust
    --8<-- "recipes/postgres_mcp/model_tools/rust/src/main.rs:ask"
    ```

=== "Ruby"

    ```ruby
    --8<-- "recipes/postgres_mcp/model_tools/ruby/main.rb:ask"
    ```

=== "curl"

    ```bash
    --8<-- "recipes/postgres_mcp/model_tools/curl/main.sh:ask"
    ```

## Handling Errors

The main part of each program checks that a token is set, lists the tools,
asks the question, prints the answer, reports any failure on `stderr`, and
exits with a non-zero status. The following tabs show the main part of each
program:

<!-- main -->
=== "Python"

    ```python
    --8<-- "recipes/postgres_mcp/model_tools/python/main.py:main"
    ```

=== "TypeScript"

    ```typescript
    --8<-- "recipes/postgres_mcp/model_tools/typescript/main.ts:main"
    ```

=== "Java"

    ```java
    --8<-- "recipes/postgres_mcp/model_tools/java/src/main/java/Main.java:main"
    ```

=== "C#"

    ```csharp
    --8<-- "recipes/postgres_mcp/model_tools/csharp/Program.cs:main"
    ```

=== "Go"

    ```go
    --8<-- "recipes/postgres_mcp/model_tools/go/main.go:main"
    ```

=== "Rust"

    ```rust
    --8<-- "recipes/postgres_mcp/model_tools/rust/src/main.rs:main"
    ```

=== "Ruby"

    ```ruby
    --8<-- "recipes/postgres_mcp/model_tools/ruby/main.rb:main"
    ```

=== "curl"

    ```bash
    --8<-- "recipes/postgres_mcp/model_tools/curl/main.sh:main"
    ```

## Running the Example

The complete project for each language is available in the
[cookbook repository](https://github.com/pgEdge/ellies-postgres-cookbook/tree/main/recipes/postgres_mcp/model_tools).
Set `MCP_URL` and `MCP_TOKEN` to the values that
`scripts/start_postgres_mcp.sh` prints, or to those of your own server, set the
`LLM_` variables if you are not using a local Ollama server, and then run the
command for your language from the corresponding project directory. The
following tabs show the commands that build and run each example:

=== "Python"

    ```bash
    python3 -m venv .venv
    .venv/bin/pip install -r requirements.txt
    .venv/bin/python main.py
    ```

=== "TypeScript"

    ```bash
    npm install
    npm run build
    npm start
    ```

=== "Java"

    ```bash
    mvn compile exec:java
    ```

=== "C#"

    ```bash
    dotnet run
    ```

=== "Go"

    ```bash
    go run .
    ```

=== "Rust"

    ```bash
    cargo run
    ```

=== "Ruby"

    ```bash
    bundle install
    bundle exec ruby main.rb
    ```

=== "curl"

    ```bash
    bash main.sh
    ```

## Viewing the Complete Program

The following tabs show the complete program for each language:

<!-- full -->
=== "Python"

    ```python
    --8<-- "recipes/postgres_mcp/model_tools/python/main.py"
    ```

=== "TypeScript"

    ```typescript
    --8<-- "recipes/postgres_mcp/model_tools/typescript/main.ts"
    ```

=== "Java"

    ```java
    --8<-- "recipes/postgres_mcp/model_tools/java/src/main/java/Main.java"
    ```

=== "C#"

    ```csharp
    --8<-- "recipes/postgres_mcp/model_tools/csharp/Program.cs"
    ```

=== "Go"

    ```go
    --8<-- "recipes/postgres_mcp/model_tools/go/main.go"
    ```

=== "Rust"

    ```rust
    --8<-- "recipes/postgres_mcp/model_tools/rust/src/main.rs"
    ```

=== "Ruby"

    ```ruby
    --8<-- "recipes/postgres_mcp/model_tools/ruby/main.rb"
    ```

=== "curl"

    ```bash
    --8<-- "recipes/postgres_mcp/model_tools/curl/main.sh"
    ```

## Next Steps

The following resources provide more information about the topics in this
recipe:

- The [Exploring a Schema](explore_schema.md) recipe calls `count_rows` and
  the other schema tools directly.
- The [Running Read-Only Queries](read_only.md) recipe calls `query_database`
  directly, and shows that the server refuses to write.
- The [Letting a Model Query the Database](../go_llm_lib/tool_query.md) recipe
  runs the same kind of loop with the pgEdge Go LLM Library and a tool that the
  program defines itself.
- The
  [pgEdge Postgres MCP Server documentation](https://docs.pgedge.com/pgedge-postgres-mcp-server/)
  describes every tool, resource and setting.
- The [Contributing a Recipe](../contributing.md) page explains how to add a
  recipe or a language to the cookbook.
