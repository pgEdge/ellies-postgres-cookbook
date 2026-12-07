// Ellie's Postgres Cookbook
// Letting a language model use the tools of the pgEdge Postgres MCP Server,
// using reqwest and serde_json.
//
// These examples are for pgEdge Postgres MCP Server 1.1.0.
//
// Copyright (c) 2026, pgEdge, Inc.
// This code is released under the PostgreSQL License.

// --8<-- [start:imports]
use std::env;
use std::error::Error;
use std::process::ExitCode;
use std::time::Duration;

use reqwest::blocking::Client;
use serde_json::{json, Value};
// --8<-- [end:imports]

// --8<-- [start:config]
/// Returns the value of an environment variable, or a fallback if the
/// variable is unset or empty.
fn env_or(name: &str, fallback: &str) -> String {
    env::var(name)
        .ok()
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| fallback.to_string())
}

fn mcp_url() -> String {
    env_or("MCP_URL", "http://localhost:8080")
        .trim_end_matches('/')
        .to_string()
}

fn mcp_token() -> String {
    env_or("MCP_TOKEN", "")
}

// Any service with an OpenAI-compatible Chat Completions API will do. The
// default is the one that a local Ollama server provides.
fn llm_base_url() -> String {
    env_or("LLM_BASE_URL", "http://localhost:11434/v1")
        .trim_end_matches('/')
        .to_string()
}

fn llm_model() -> String {
    env_or("LLM_MODEL", "qwen2.5:1.5b")
}

fn llm_api_key() -> String {
    env_or("LLM_API_KEY", "")
}

const MCP_TIMEOUT: Duration = Duration::from_secs(30);
// A small model on a CPU can take minutes to answer.
const LLM_TIMEOUT: Duration = Duration::from_secs(300);

// The only tools that the model is offered, and so the only ones that the
// program runs for it. Every tool description costs prompt tokens, and a
// small model chooses better from a short list.
const ALLOWED_TOOLS: [&str; 2] = ["count_rows", "query_database"];

// The most requests to send to the model before giving up, so that a model
// that keeps calling tools cannot run the program for ever.
const MAX_ROUNDS: usize = 5;

// A cap on the length of each reply, for the same reason.
const MAX_TOKENS: u32 = 1024;

const QUESTION: &str = "How many products in the cookbook_mcp.products table are in stock?";

/// The errors that the functions below return; a string converts into one
/// with the ? operator or into().
type BoxError = Box<dyn Error>;

/// Returns at most the first 200 characters of a reply.
fn shorten(text: &str) -> String {
    text.chars().take(200).collect()
}

/// Sends a JSON-RPC request to the MCP Server and returns its result. The
/// server answers a JSON-RPC error with HTTP status 200, so the function
/// checks the reply for an error member as well as the HTTP status.
fn rpc(client: &Client, method: &str, params: Value) -> Result<Value, BoxError> {
    let message = json!({"jsonrpc": "2.0", "id": 1, "method": method, "params": params});
    let response = client
        .post(format!("{}/mcp/v1", mcp_url()))
        .bearer_auth(mcp_token())
        .json(&message)
        .timeout(MCP_TIMEOUT)
        .send()?;
    let status = response.status().as_u16();
    let body = response.text()?;
    if status != 200 {
        return Err(format!("{method} failed with HTTP {status}: {}", shorten(&body)).into());
    }
    let mut reply = match serde_json::from_str::<Value>(&body) {
        Ok(reply) if reply.get("result").is_some() || reply.get("error").is_some() => reply,
        _ => {
            return Err(format!("{method} failed: unexpected response: {}", shorten(&body)).into())
        }
    };
    if let Some(error) = reply.get("error") {
        let message = error["message"].as_str().unwrap_or("unknown error");
        return Err(format!("{method} failed: {message}").into());
    }
    Ok(reply["result"].take())
}
// --8<-- [end:config]

// --8<-- [start:list_tools]
/// Fetches the server's tools with tools/list, keeps the allowed ones, and
/// describes each in the form that the Chat Completions API expects.
///
/// An MCP tool and an OpenAI function tool carry the same three things
/// under different names: the MCP inputSchema is a JSON Schema, which is
/// what the parameters member holds.
fn list_tools(client: &Client) -> Result<Vec<Value>, BoxError> {
    let result = rpc(client, "tools/list", json!({}))?;
    let Some(tools) = result["tools"].as_array() else {
        return Err("tools/list failed: the result has no tools".into());
    };
    let offered: Vec<Value> = tools
        .iter()
        .filter(|tool| {
            tool["name"]
                .as_str()
                .is_some_and(|name| ALLOWED_TOOLS.contains(&name))
        })
        .map(|tool| {
            json!({
                "type": "function",
                "function": {
                    "name": tool["name"],
                    "description": tool["description"].as_str().unwrap_or(""),
                    "parameters": tool["inputSchema"],
                },
            })
        })
        .collect();
    if offered.len() != ALLOWED_TOOLS.len() {
        return Err(format!("The server does not offer all of {ALLOWED_TOOLS:?}").into());
    }
    Ok(offered)
}
// --8<-- [end:list_tools]

// --8<-- [start:call_tool]
/// Runs a tool that the model asked for, and returns the text to send back
/// to it.
///
/// A mistake by the model, such as a tool that it was not offered,
/// arguments that are not a JSON object, or SQL that fails, goes back to
/// the model as the result, so that it can try again. Only a failure to
/// reach the server ends the program.
fn call_tool(client: &Client, name: &str, arguments: &str) -> Result<String, BoxError> {
    if !ALLOWED_TOOLS.contains(&name) {
        return Ok(format!("Error: there is no tool named {name}"));
    }
    let arguments = if arguments.is_empty() { "{}" } else { arguments };
    let args = match serde_json::from_str::<Value>(arguments) {
        Ok(args) if args.is_object() => args,
        _ => {
            return Ok(format!(
                "Error: the arguments must be a JSON object, not {arguments}"
            ))
        }
    };

    let result = rpc(
        client,
        "tools/call",
        json!({"name": name, "arguments": args}),
    )?;
    let Some(content) = result["content"].as_array() else {
        return Err(format!("{name} failed: the result has no content").into());
    };
    let text = content
        .iter()
        .filter(|item| item["type"] == "text")
        .map(|item| item["text"].as_str().unwrap_or(""))
        .collect::<Vec<_>>()
        .join("\n");
    if result["isError"].as_bool() == Some(true) {
        return Ok(format!("Error: {text}"));
    }
    Ok(text)
}
// --8<-- [end:call_tool]

// --8<-- [start:chat]
/// Sends the conversation and the tools to the model, and returns the
/// message that it replies with.
fn chat(client: &Client, messages: &[Value], tools: &[Value]) -> Result<Value, BoxError> {
    let mut request = client
        .post(format!("{}/chat/completions", llm_base_url()))
        .json(&json!({
            "model": llm_model(),
            "messages": messages,
            "tools": tools,
            "max_tokens": MAX_TOKENS,
        }))
        .timeout(LLM_TIMEOUT);
    let key = llm_api_key();
    if !key.is_empty() {
        request = request.bearer_auth(key);
    }
    let response = request.send()?;
    let status = response.status().as_u16();
    let body = response.text()?;
    if status != 200 {
        return Err(format!(
            "The model request failed with HTTP {status}: {}",
            shorten(&body)
        )
        .into());
    }
    let mut reply: Value = serde_json::from_str(&body)?;
    let message = reply["choices"][0]["message"].take();
    if !message.is_object() {
        return Err(format!("The model sent no message: {}", shorten(&body)).into());
    }
    Ok(message)
}
// --8<-- [end:chat]

// --8<-- [start:ask]
/// Asks the question, runs each tool that the model calls, and returns the
/// model's answer once it replies without calling one.
fn ask(client: &Client, tools: &[Value], question: &str) -> Result<String, BoxError> {
    let mut messages = vec![json!({"role": "user", "content": question})];
    for _ in 0..MAX_ROUNDS {
        let message = chat(client, &messages, tools)?;
        // The model's own message goes back into the conversation, tool
        // calls and all, so that each result follows the call it answers.
        messages.push(message.clone());

        let calls = message["tool_calls"].as_array().cloned().unwrap_or_default();
        if calls.is_empty() {
            let answer = message["content"].as_str().unwrap_or("").trim();
            if answer.is_empty() {
                return Err("The model gave no answer".into());
            }
            return Ok(answer.to_string());
        }

        for call in &calls {
            let (Some(id), Some(name)) = (call["id"].as_str(), call["function"]["name"].as_str())
            else {
                return Err(format!("The model sent a malformed tool call: {call}").into());
            };
            println!("Tool call: {name}");
            let arguments = call["function"]["arguments"].as_str().unwrap_or("");
            let result = call_tool(client, name, arguments)?;
            messages.push(json!({"role": "tool", "tool_call_id": id, "content": result}));
        }
    }
    Err(format!("The model did not answer within {MAX_ROUNDS} rounds").into())
}
// --8<-- [end:ask]

// --8<-- [start:main]
/// Fetches the tools and asks the question. The ? operator returns any
/// error to the caller.
fn run() -> Result<(), BoxError> {
    let client = Client::builder().build()?;
    let tools = list_tools(&client)?;
    let answer = ask(&client, &tools, QUESTION)?;
    println!("Answer: {answer}");
    Ok(())
}

/// Reports any error returned by run() and exits with a failure status.
/// The top-level error is often generic ("error sending request"), so the
/// chain of underlying causes is printed too.
fn main() -> ExitCode {
    if mcp_token().is_empty() {
        eprintln!("MCP_TOKEN must be set");
        return ExitCode::FAILURE;
    }
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("Error: {e}");
            let mut cause = e.source();
            while let Some(c) = cause {
                eprintln!("  caused by: {c}");
                cause = c.source();
            }
            ExitCode::FAILURE
        }
    }
}
// --8<-- [end:main]
