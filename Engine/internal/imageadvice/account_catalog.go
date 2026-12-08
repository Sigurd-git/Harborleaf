package imageadvice

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"time"
)

// The CLI can list built-in Claude aliases even without credentials. Only show
// the concrete IDs the user's API account returns. Keep familiar CLI labels and
// order where they match; a newly released Claude model accepts its full API ID.
func accountCatalog(ctx context.Context, vendor, key string, models []CatalogModel, client *http.Client) ([]CatalogModel, error) {
	if key == "" {
		return nil, errCatalog
	}
	endpoint := "https://api.anthropic.com/v1/models"
	if vendor == "codex" {
		endpoint = "https://api.openai.com/v1/models"
	}
	confirmed, titles, cursors := []string{}, map[string]string{}, map[string]bool{}
	for cursor := ""; ; {
		uri, _ := url.Parse(endpoint)
		if vendor == "claude" {
			query := uri.Query()
			query.Set("limit", "100")
			if cursor != "" {
				query.Set("after_id", cursor)
			}
			uri.RawQuery = query.Encode()
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, uri.String(), nil)
		if err != nil {
			return nil, errCatalog
		}
		if vendor == "claude" {
			req.Header.Set("x-api-key", key)
			req.Header.Set("anthropic-version", "2023-06-01")
		} else {
			req.Header.Set("Authorization", "Bearer "+key)
		}
		resp, err := client.Do(req)
		if err != nil {
			return nil, errCatalog
		}
		var page struct {
			Data []struct {
				ID          string
				DisplayName string `json:"display_name"`
			}
			HasMore bool   `json:"has_more"`
			LastID  string `json:"last_id"`
		}
		err = json.NewDecoder(io.LimitReader(resp.Body, 8<<20)).Decode(&page)
		resp.Body.Close()
		if resp.StatusCode != 200 || err != nil || page.Data == nil {
			return nil, errCatalog
		}
		for _, m := range page.Data {
			if _, seen := titles[m.ID]; !seen && validCatalogID(m.ID) {
				titles[m.ID] = m.DisplayName
				confirmed = append(confirmed, m.ID)
			}
		}
		if !page.HasMore {
			break
		}
		if vendor != "claude" || page.LastID == "" || cursors[page.LastID] || len(cursors) >= 100 {
			return nil, errCatalog
		}
		cursor = page.LastID
		cursors[cursor] = true
	}
	answer, accounted := []CatalogModel{}, map[string]bool{}
	for _, m := range models {
		if _, ok := titles[m.ID]; ok {
			answer = append(answer, m)
			accounted[m.ID] = true
		}
	}
	if vendor == "claude" {
		for _, id := range confirmed {
			if !accounted[id] {
				answer = append(answer, catalogModel(id, titles[id], "", false))
			}
		}
	}
	return answer, nil
}

// This file is created by 'codex login --with-api-key' in the application's
// dedicated API-mode CODEX_HOME. Never inspect the user's default auth file.
func privateCodexAPIKey() string {
	home := os.Getenv("CODEX_HOME")
	if os.Getenv("HARBORLEAF_AI_ISOLATED") != "1" || os.Getenv("HARBORLEAF_CODEX_ACCOUNT_MODE") != "api" ||
		!filepath.IsAbs(home) || home != os.Getenv("HOME") {
		return ""
	}
	file, err := os.Open(filepath.Join(home, "auth.json"))
	if err != nil {
		return ""
	}
	defer file.Close()
	var auth struct {
		Key string `json:"OPENAI_API_KEY"`
	}
	if json.NewDecoder(io.LimitReader(file, 128<<10)).Decode(&auth) != nil {
		return ""
	}
	return auth.Key
}

func readVerifiedCatalog(ctx context.Context, provider string, models []CatalogModel) ([]CatalogModel, error) {
	key := os.Getenv("ANTHROPIC_API_KEY")
	if provider == "codex" {
		key = privateCodexAPIKey()
	}
	client := &http.Client{Timeout: 10 * time.Second, CheckRedirect: func(_ *http.Request, _ []*http.Request) error { return http.ErrUseLastResponse }}
	return accountCatalog(ctx, provider, key, models, client)
}
