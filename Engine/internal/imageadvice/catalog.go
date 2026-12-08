package imageadvice

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
	"unicode"
)

type CatalogModel struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	Description string `json:"description,omitempty"`
	IsDefault   bool   `json:"isDefault,omitempty"`
}

type ModelCatalog struct {
	Models []CatalogModel `json:"models"`
	Source string         `json:"source"`
}

var errCatalog = errors.New("could not read the CLI model catalog")

const catalogOutputLimit = 16 << 20

// Catalog uses the same executable, launch environment and account as conflict
// advice. It starts no conversation and sends no prompt or file contents.
func Catalog(ctx context.Context, provider, tool string) (*ModelCatalog, error) {
	if !filepath.IsAbs(tool) || (provider != "claude" && provider != "codex") {
		return nil, errInvalid
	}
	dir, err := os.MkdirTemp("", "harborleaf-models-")
	if err != nil {
		return nil, errCatalog
	}
	defer os.RemoveAll(dir)
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	var models []CatalogModel
	if provider == "claude" {
		args := []string{"-p", "--bare", "--verbose", "--input-format", "stream-json", "--output-format", "stream-json",
			"--tools", "", "--safe-mode", "--strict-mcp-config", "--disable-slash-commands", "--no-session-persistence"}
		request := []byte("{\"type\":\"control_request\",\"request_id\":\"catalog\",\"request\":{\"subtype\":\"initialize\"}}\n")
		var events []byte
		events, err = run(ctx, tool, dir, args, request)
		if err == nil {
			models, err = claudeModels(events)
		}
	} else {
		primary, stop := context.WithTimeout(ctx, 9*time.Second)
		models, err = codexModels(primary, tool, dir)
		stop()
		if err != nil && ctx.Err() == nil && os.Getenv("HARBORLEAF_AI_ISOLATED") != "1" {
			// Some installations can read the CLI catalog even when the
			// app-server cannot acquire its local database lock.
			var data []byte
			data, err = runWithLimit(ctx, tool, dir, []string{"debug", "models"}, nil, catalogOutputLimit)
			if err == nil {
				models, err = codexDebugModels(data)
			}
		}
	}
	if err != nil {
		return nil, errCatalog
	}
	if os.Getenv("HARBORLEAF_AI_ISOLATED") == "1" && (provider == "claude" || os.Getenv("HARBORLEAF_CODEX_ACCOUNT_MODE") == "api") {
		models, err = readVerifiedCatalog(ctx, provider, models)
		if err != nil {
			return nil, errCatalog
		}
	}
	return &ModelCatalog{Models: models, Source: "cli"}, nil
}

func validCatalogID(id string) bool {
	return id != "" && !strings.HasPrefix(id, "-") && strings.IndexFunc(id, func(r rune) bool {
		return unicode.IsSpace(r) || unicode.IsControl(r)
	}) < 0
}

func catalogLabel(s string) string {
	return strings.Join(strings.FieldsFunc(s, func(r rune) bool { return unicode.IsSpace(r) || unicode.IsControl(r) }), " ")
}

func catalogModel(id, label, description string, isDefault bool) CatalogModel {
	name := catalogLabel(label)
	if name == "" {
		name = id
	}
	return CatalogModel{ID: id, Name: name, Description: catalogLabel(description), IsDefault: isDefault}
}

func codexDebugModels(data []byte) ([]CatalogModel, error) {
	var result struct {
		Models []struct {
			Slug, Description, Visibility string
			DisplayName                   string `json:"display_name"`
		}
	}
	if json.Unmarshal(data, &result) != nil || result.Models == nil {
		return nil, errCatalog
	}
	models := []CatalogModel{}
	seen := map[string]bool{}
	for _, m := range result.Models {
		if m.Visibility != "list" || !validCatalogID(m.Slug) || seen[m.Slug] {
			continue
		}
		// The debug catalog reports visibility, but does not identify a default.
		models = append(models, catalogModel(m.Slug, m.DisplayName, m.Description, false))
		seen[m.Slug] = true
	}
	return models, nil
}

func claudeModels(events []byte) ([]CatalogModel, error) {
	decoder := json.NewDecoder(bytes.NewReader(events))
	for {
		var event struct {
			Type     string
			Response struct {
				RequestID string `json:"request_id"`
				Subtype   string
				Response  struct {
					Models []struct{ Value, ResolvedModel, DisplayName, Description string }
				}
			}
		}
		if err := decoder.Decode(&event); err != nil {
			return nil, errCatalog
		}
		if event.Type != "control_response" || event.Response.RequestID != "catalog" {
			continue
		}
		if event.Response.Subtype != "success" || event.Response.Response.Models == nil {
			return nil, errCatalog
		}
		models := []CatalogModel{}
		seen := make(map[string]int)
		defaultID := ""
		for _, m := range event.Response.Response.Models {
			id := m.ResolvedModel
			if id == "" {
				id = m.Value // Older CLI versions report selectable aliases only.
			}
			if !validCatalogID(id) || id == "default" {
				continue
			}
			if m.Value == "default" {
				defaultID = id
			}
			model := catalogModel(id, m.DisplayName, m.Description, false)
			if i, ok := seen[id]; ok {
				// Prefer the named family over a duplicate "Default" menu entry.
				if m.Value != "default" && id == defaultID {
					models[i] = model
				}
				continue
			}
			seen[id] = len(models)
			models = append(models, model)
		}
		if i, ok := seen[defaultID]; ok {
			models[i].IsDefault = true
		}
		return models, nil
	}
}

type catalogRPC struct {
	input  *json.Encoder
	output *json.Decoder
}

// Calls share the app-server's stdio connection so pagination can use the
// cursor returned by the previous reply. Ignore asynchronous notifications.
func (rpc catalogRPC) call(id int, method string, params any) (json.RawMessage, error) {
	if err := rpc.input.Encode(map[string]any{"id": id, "method": method, "params": params}); err != nil {
		return nil, errCatalog
	}
	for {
		var msg struct {
			ID     json.RawMessage
			Method string
			Result json.RawMessage
			Error  *struct{}
		}
		if err := rpc.output.Decode(&msg); err != nil {
			return nil, errCatalog
		}
		if msg.Method != "" || string(msg.ID) != strconv.Itoa(id) {
			continue
		}
		if msg.Error != nil || len(msg.Result) == 0 || string(msg.Result) == "null" {
			return nil, errCatalog
		}
		return msg.Result, nil
	}
}

func codexModels(ctx context.Context, tool, dir string) ([]CatalogModel, error) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	args := []string{"app-server"}
	if os.Getenv("HARBORLEAF_AI_ISOLATED") == "1" {
		args = append(args, "-c", `cli_auth_credentials_store="file"`, "-c", `model_provider="openai"`)
	}
	cmd, err := providerCommand(ctx, tool, args)
	if err != nil {
		return nil, errCatalog
	}
	cmd.Dir, cmd.Env, cmd.WaitDelay = dir, providerEnvironment(), 2*time.Second
	input, err := cmd.StdinPipe()
	if err != nil {
		return nil, errCatalog
	}
	defer input.Close()
	output, err := cmd.StdoutPipe()
	if err != nil {
		return nil, errCatalog
	}
	defer output.Close()
	if err = cmd.Start(); err != nil {
		return nil, errCatalog
	}
	defer func() {
		input.Close()
		cancel()
		_ = cmd.Wait()
	}()
	rpc := catalogRPC{json.NewEncoder(input), json.NewDecoder(io.LimitReader(output, catalogOutputLimit))}
	return listCodexModels(rpc)
}

func listCodexModels(rpc catalogRPC) ([]CatalogModel, error) {
	if _, err := rpc.call(1, "initialize", map[string]any{"clientInfo": map[string]string{"name": "harborleaf", "version": "1"}}); err != nil {
		return nil, err
	}
	if err := rpc.input.Encode(map[string]string{"method": "initialized"}); err != nil {
		return nil, errCatalog
	}
	models := []CatalogModel{}
	seenModels, seenCursors := map[string]bool{}, map[string]bool{}
	params := map[string]any{"limit": 100, "includeHidden": false}
	for id := 2; ; id++ {
		data, err := rpc.call(id, "model/list", params)
		if err != nil {
			return nil, err
		}
		var page struct {
			Data []struct {
				ID, Model, DisplayName, Description string
				IsDefault, Hidden                   bool
			}
			NextCursor string
		}
		if json.Unmarshal(data, &page) != nil || page.Data == nil {
			return nil, errCatalog
		}
		for _, m := range page.Data {
			key := m.Model // The identifier that codex exec --model accepts.
			if key == "" {
				key = m.ID
			}
			if m.Hidden || !validCatalogID(key) || seenModels[key] {
				continue
			}
			models = append(models, catalogModel(key, m.DisplayName, m.Description, m.IsDefault))
			seenModels[key] = true
		}
		if page.NextCursor == "" {
			return models, nil
		}
		if seenCursors[page.NextCursor] {
			return nil, errCatalog
		}
		seenCursors[page.NextCursor] = true
		params["cursor"] = page.NextCursor
	}
}
