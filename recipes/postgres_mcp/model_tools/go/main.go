// Ellie's Postgres Cookbook
// Letting a language model use the tools of the pgEdge Postgres MCP Server,
// using net/http.
//
// These examples are for pgEdge Postgres MCP Server 1.1.0.
//
// Copyright (c) 2026, pgEdge, Inc.
// This code is released under the PostgreSQL License.

package main

// --8<-- [start:imports]
import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"slices"
	"strings"
	"time"
)

// --8<-- [end:imports]

// --8<-- [start:config]
// envOr returns the value of an environment variable, or a fallback if
// the variable is unset or empty.
func envOr(name, fallback string) string {
	if value := os.Getenv(name); value != "" {
		return value
	}
	return fallback
}

var (
	mcpURL   = strings.TrimRight(envOr("MCP_URL", "http://localhost:8080"), "/")
	mcpToken = os.Getenv("MCP_TOKEN")

	// Any service with an OpenAI-compatible Chat Completions API will do.
	// The default is the one that a local Ollama server provides.
	llmBaseURL = strings.TrimRight(envOr("LLM_BASE_URL", "http://localhost:11434/v1"), "/")
	llmModel   = envOr("LLM_MODEL", "qwen2.5:1.5b")
	llmAPIKey  = os.Getenv("LLM_API_KEY")
)

const (
	mcpTimeout = 30 * time.Second
	// A small model on a CPU can take minutes to answer.
	llmTimeout = 300 * time.Second

	// The most requests to send to the model before giving up, so that a
	// model that keeps calling tools cannot run the program for ever.
	maxRounds = 5

	// A cap on the length of each reply, for the same reason.
	maxTokens = 1024

	question = "How many products in the cookbook_mcp.products table are in stock?"
)

// The only tools that the model is offered, and so the only ones that the
// program runs for it. Every tool description costs prompt tokens, and a
// small model chooses better from a short list.
var allowedTools = []string{"count_rows", "query_database"}

// shorten returns at most the first 200 bytes of a reply.
func shorten(body []byte) string {
	if len(body) > 200 {
		body = body[:200]
	}
	return string(body)
}

// post sends a JSON body to a URL, with a bearer token if there is one,
// and returns the status and body of the reply.
func post(url, token string, timeout time.Duration, message any) (int, []byte, error) {
	payload, err := json.Marshal(message)
	if err != nil {
		return 0, nil, err
	}
	request, err := http.NewRequest(http.MethodPost, url, bytes.NewReader(payload))
	if err != nil {
		return 0, nil, err
	}
	if token != "" {
		request.Header.Set("Authorization", "Bearer "+token)
	}
	request.Header.Set("Content-Type", "application/json")

	client := &http.Client{Timeout: timeout}
	response, err := client.Do(request)
	if err != nil {
		return 0, nil, err
	}
	defer response.Body.Close()
	body, err := io.ReadAll(response.Body)
	return response.StatusCode, body, err
}

// rpc sends a JSON-RPC request to the MCP Server and returns its result.
// The server answers a JSON-RPC error with HTTP status 200, so the
// function checks the reply for an error member as well as the HTTP
// status.
func rpc(method string, params any) (json.RawMessage, error) {
	status, body, err := post(mcpURL+"/mcp/v1", mcpToken, mcpTimeout, map[string]any{
		"jsonrpc": "2.0", "id": 1, "method": method, "params": params,
	})
	if err != nil {
		return nil, err
	}
	if status != http.StatusOK {
		return nil, fmt.Errorf("%s failed with HTTP %d: %s", method, status, shorten(body))
	}
	var reply struct {
		Result json.RawMessage `json:"result"`
		Error  *struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := json.Unmarshal(body, &reply); err != nil || (reply.Result == nil && reply.Error == nil) {
		return nil, fmt.Errorf("%s failed: unexpected response: %s", method, shorten(body))
	}
	if reply.Error != nil {
		return nil, fmt.Errorf("%s failed: %s", method, reply.Error.Message)
	}
	return reply.Result, nil
}

// --8<-- [end:config]

// --8<-- [start:list_tools]
// listTools fetches the server's tools with tools/list, keeps the allowed
// ones, and describes each in the form that the Chat Completions API
// expects. An MCP tool and an OpenAI function tool carry the same three
// things under different names: the MCP inputSchema is a JSON Schema,
// which is what the parameters member holds.
func listTools() ([]map[string]any, error) {
	result, err := rpc("tools/list", map[string]any{})
	if err != nil {
		return nil, err
	}
	var list struct {
		Tools []struct {
			Name        string          `json:"name"`
			Description string          `json:"description"`
			InputSchema json.RawMessage `json:"inputSchema"`
		} `json:"tools"`
	}
	if err := json.Unmarshal(result, &list); err != nil {
		return nil, fmt.Errorf("tools/list failed: unexpected result: %s", shorten(result))
	}
	var offered []map[string]any
	for _, tool := range list.Tools {
		if !slices.Contains(allowedTools, tool.Name) {
			continue
		}
		offered = append(offered, map[string]any{
			"type": "function",
			"function": map[string]any{
				"name":        tool.Name,
				"description": tool.Description,
				"parameters":  tool.InputSchema,
			},
		})
	}
	if len(offered) != len(allowedTools) {
		return nil, fmt.Errorf("the server does not offer all of %v", allowedTools)
	}
	return offered, nil
}

// --8<-- [end:list_tools]

// --8<-- [start:call_tool]
// callTool runs a tool that the model asked for, and returns the text to
// send back to it. A mistake by the model, such as a tool that it was not
// offered, arguments that are not a JSON object, or SQL that fails, goes
// back to the model as the result, so that it can try again. Only a
// failure to reach the server ends the program.
func callTool(name, arguments string) (string, error) {
	if !slices.Contains(allowedTools, name) {
		return "Error: there is no tool named " + name, nil
	}
	if arguments == "" {
		arguments = "{}"
	}
	// Unmarshalling into a map fails for anything but a JSON object, such
	// as a string, a list or text that is not JSON at all.
	var args map[string]any
	if err := json.Unmarshal([]byte(arguments), &args); err != nil || args == nil {
		return "Error: the arguments must be a JSON object, not " + arguments, nil
	}

	result, err := rpc("tools/call", map[string]any{"name": name, "arguments": args})
	if err != nil {
		return "", err
	}
	var reply struct {
		Content []struct {
			Type string `json:"type"`
			Text string `json:"text"`
		} `json:"content"`
		IsError bool `json:"isError"`
	}
	if err := json.Unmarshal(result, &reply); err != nil || reply.Content == nil {
		return "", fmt.Errorf("tools/call failed: unexpected result: %s", shorten(result))
	}
	var texts []string
	for _, item := range reply.Content {
		if item.Type == "text" {
			texts = append(texts, item.Text)
		}
	}
	text := strings.Join(texts, "\n")
	if reply.IsError {
		return "Error: " + text, nil
	}
	return text, nil
}

// --8<-- [end:call_tool]

// --8<-- [start:chat]
// toolCall is a request from the model to run a tool. The arguments
// arrive as a string of JSON, which the model writes and may get wrong.
type toolCall struct {
	ID       string `json:"id"`
	Function struct {
		Name      string `json:"name"`
		Arguments string `json:"arguments"`
	} `json:"function"`
}

// reply is the part of the model's message that the program reads.
type reply struct {
	Content   *string    `json:"content"`
	ToolCalls []toolCall `json:"tool_calls"`
}

// chat sends the conversation and the tools to the model, and returns the
// message that it replies with, both as it arrived and decoded.
func chat(messages []any, tools []map[string]any) (json.RawMessage, reply, error) {
	status, body, err := post(llmBaseURL+"/chat/completions", llmAPIKey, llmTimeout, map[string]any{
		"model": llmModel, "messages": messages, "tools": tools,
		"max_tokens": maxTokens,
	})
	if err != nil {
		return nil, reply{}, err
	}
	if status != http.StatusOK {
		return nil, reply{}, fmt.Errorf("the model request failed with HTTP %d: %s", status, shorten(body))
	}
	var completion struct {
		Choices []struct {
			Message json.RawMessage `json:"message"`
		} `json:"choices"`
	}
	if err := json.Unmarshal(body, &completion); err != nil || len(completion.Choices) == 0 {
		return nil, reply{}, fmt.Errorf("unexpected response from the model: %s", shorten(body))
	}
	raw := completion.Choices[0].Message
	var message reply
	if err := json.Unmarshal(raw, &message); err != nil {
		return nil, reply{}, fmt.Errorf("unexpected message from the model: %s", shorten(raw))
	}
	return raw, message, nil
}

// --8<-- [end:chat]

// --8<-- [start:ask]
// ask asks the question, runs each tool that the model calls, and returns
// the model's answer once it replies without calling one.
func ask(tools []map[string]any, question string) (string, error) {
	messages := []any{map[string]any{"role": "user", "content": question}}
	for range maxRounds {
		raw, message, err := chat(messages, tools)
		if err != nil {
			return "", err
		}
		// The model's own message goes back into the conversation as it
		// arrived, tool calls and all, so that each result follows the
		// call it answers.
		messages = append(messages, raw)

		if len(message.ToolCalls) == 0 {
			answer := ""
			if message.Content != nil {
				answer = strings.TrimSpace(*message.Content)
			}
			if answer == "" {
				return "", errors.New("the model gave no answer")
			}
			return answer, nil
		}

		for _, call := range message.ToolCalls {
			fmt.Printf("Tool call: %s\n", call.Function.Name)
			result, err := callTool(call.Function.Name, call.Function.Arguments)
			if err != nil {
				return "", err
			}
			messages = append(messages, map[string]any{
				"role": "tool", "tool_call_id": call.ID, "content": result,
			})
		}
	}
	return "", fmt.Errorf("the model did not answer within %d rounds", maxRounds)
}

// --8<-- [end:ask]

// --8<-- [start:main]
// run lists the tools, asks the question and prints the answer, and
// returns any error to the caller.
func run() error {
	tools, err := listTools()
	if err != nil {
		return err
	}
	answer, err := ask(tools, question)
	if err != nil {
		return err
	}
	fmt.Printf("Answer: %s\n", answer)
	return nil
}

// main reports any error returned by run() and exits with a non-zero
// status.
func main() {
	if mcpToken == "" {
		fmt.Fprintln(os.Stderr, "MCP_TOKEN must be set")
		os.Exit(1)
	}
	if err := run(); err != nil {
		fmt.Fprintf(os.Stderr, "Error: %v\n", err)
		os.Exit(1)
	}
}

// --8<-- [end:main]
