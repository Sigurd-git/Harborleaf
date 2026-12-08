package imageadvice

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode"
)

// Each provider invocation runs in its own private directory. Text pages use
// the same restricted invocation and output checks as image requests.
type request struct {
	system, schema, prompt, model string
	previews                      [][]byte
}

func askProvider(ctx context.Context, provider, tool string, r request) ([]byte, error) {
	if (provider != "claude" && provider != "codex") || !filepath.IsAbs(tool) || strings.IndexFunc(r.model, unicode.IsControl) >= 0 || strings.HasPrefix(r.model, "-") {
		return nil, errInvalid
	}
	dir, err := os.MkdirTemp("", "harborleaf-advice-")
	if err != nil {
		return nil, errReply
	}
	defer os.RemoveAll(dir)
	ctx, cancel := context.WithTimeout(ctx, 120*time.Second)
	defer cancel()
	if provider == "claude" {
		return claude(ctx, tool, dir, r)
	}
	return codex(ctx, tool, dir, r)
}

func claude(ctx context.Context, tool, dir string, r request) ([]byte, error) {
	blocks := []any{map[string]string{"type": "text", "text": r.prompt}}
	for _, preview := range r.previews {
		blocks = append(blocks, map[string]any{"type": "image", "source": map[string]string{
			"type": "base64", "media_type": "image/png", "data": base64.StdEncoding.EncodeToString(preview),
		}})
	}
	message, err := json.Marshal(map[string]any{"type": "user", "message": map[string]any{"role": "user", "content": blocks}})
	if err != nil {
		return nil, errInvalid
	}
	model := r.model
	if model == "" {
		model = "sonnet"
	}
	args := []string{"-p", "--bare", "--verbose", "--input-format", "stream-json", "--output-format", "stream-json", "--tools", "", "--safe-mode",
		"--strict-mcp-config", "--disable-slash-commands", "--no-session-persistence", "--model", model,
		"--system-prompt", r.system, "--json-schema", r.schema}
	events, err := run(ctx, tool, dir, args, append(message, '\n'))
	if err != nil {
		return nil, err
	}
	var reply json.RawMessage
	for line := range bytes.Lines(events) {
		var event struct {
			Type       string                                          `json:"type"`
			Subtype    string                                          `json:"subtype"`
			IsError    bool                                            `json:"is_error"`
			Structured json.RawMessage                                 `json:"structured_output"`
			Result     string                                          `json:"result"`
			Message    struct{ Content []struct{ Type, Name string } } `json:"message"`
		}
		if err := json.Unmarshal(line, &event); err != nil || event.Type == "" {
			return nil, errReply
		}
		if event.Type == "assistant" {
			for _, block := range event.Message.Content {
				// Claude implements --json-schema with its own StructuredOutput
				// response block. Every actual action invalidates this reply.
				switch block.Type {
				case "thinking", "redacted_thinking", "text":
				case "tool_use":
					if block.Name != "StructuredOutput" {
						return nil, errReply
					}
				default:
					return nil, errReply
				}
			}
		}
		if event.Type == "result" {
			if reply != nil || event.IsError || event.Subtype != "success" {
				return nil, errReply
			}
			reply = event.Structured
			if len(reply) == 0 {
				reply = []byte(event.Result)
			}
		}
	}
	if len(reply) == 0 {
		return nil, errReply
	}
	return reply, nil
}

func codex(ctx context.Context, tool, dir string, r request) ([]byte, error) {
	args := []string{"exec", "--ignore-user-config", "--ignore-rules", "--skip-git-repo-check", "--ephemeral",
		"--sandbox", "read-only", "--color", "never", "--json", "-c", `web_search="disabled"`}
	args = append(args, "-c", `cli_auth_credentials_store="file"`, "-c", `model_provider="openai"`)
	for _, feature := range []string{"shell_tool", "unified_exec", "unified_exec_tty", "code_mode_host", "apps", "plugins", "remote_plugin",
		"multi_agent", "multi_agent_v2", "memories", "image_generation", "browser_use", "browser_use_external", "computer_use",
		"in_app_browser", "sleep_tool", "view_image", "tool_suggest", "skill_search", "goals", "hooks"} {
		args = append(args, "-c", "features."+feature+"=false")
	}
	if r.model != "" {
		args = append(args, "-m", r.model)
	}
	for index, data := range r.previews {
		name := []string{"server.png", "local.png"}[index]
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, data, 0600); err != nil {
			return nil, errReply
		}
		args = append(args, "--image", path)
	}
	schemaFile := filepath.Join(dir, "schema.json")
	resultFile := filepath.Join(dir, "reply.json")
	if err := os.WriteFile(schemaFile, []byte(r.schema), 0600); err != nil {
		return nil, errReply
	}
	args = append(args, "--output-schema", schemaFile, "-o", resultFile, "-C", dir, "-")
	events, err := run(ctx, tool, dir, args, []byte(r.system+"\n\n"+r.prompt))
	if err != nil {
		return nil, err
	}
	completed := false
	for line := range bytes.Lines(events) {
		var event struct {
			Type string `json:"type"`
			Item *struct {
				Type string `json:"type"`
			} `json:"item"`
		}
		if err := json.Unmarshal(line, &event); err != nil || event.Type == "" {
			return nil, errReply
		}
		switch event.Type {
		case "turn.completed":
			completed = true
		case "turn.failed", "error":
			return nil, errReply
		}
		if event.Item != nil {
			switch event.Item.Type {
			case "agent_message", "reasoning", "error":
			default:
				return nil, errReply
			}
		}
	}
	if !completed {
		return nil, errReply
	}
	file, err := os.Open(resultFile)
	if err != nil {
		return nil, errReply
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, (128<<10)+1))
	if err != nil {
		return nil, errReply
	}
	return data, nil
}
