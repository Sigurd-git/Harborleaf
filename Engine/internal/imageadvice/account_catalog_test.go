package imageadvice

import (
	"context"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
)

type catalogTransport func(*http.Request) (*http.Response, error)

func (transport catalogTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	return transport(req)
}

func TestPrivateCatalogVerifiesAccount(t *testing.T) {
	requests := 0
	client := &http.Client{Transport: catalogTransport(func(req *http.Request) (*http.Response, error) {
		requests++
		if req.URL.Scheme != "https" || req.URL.Host != "api.anthropic.com" || req.URL.Path != "/v1/models" ||
			req.Header.Get("x-api-key") != "test-only" || req.Header.Get("anthropic-version") != "2023-06-01" {
			t.Fatal("catalog did not call the official account endpoint")
		}
		var body string
		switch req.URL.Query().Get("after_id") {
		case "":
			body = `{"data":[{"id":"known","display_name":"Known"}],"has_more":true,"last_id":"known"}`
		case "known":
			body = `{"data":[{"id":"new","display_name":"Recently released"}],"has_more":false}`
		default:
			t.Fatal("unexpected cursor")
		}
		return &http.Response{StatusCode: http.StatusOK, Body: io.NopCloser(strings.NewReader(body))}, nil
	})}
	models := []CatalogModel{{ID: "known", Name: "CLI label", IsDefault: true}, {ID: "unlicensed", Name: "Built-in alias"}}
	got, err := accountCatalog(context.Background(), "claude", "test-only", models, client)
	want := []CatalogModel{{ID: "known", Name: "CLI label", IsDefault: true}, {ID: "new", Name: "Recently released"}}
	if err != nil || requests != 2 || !reflect.DeepEqual(got, want) {
		t.Fatalf("catalog=%v requests=%d err=%v", got, requests, err)
	}
	if got, err := accountCatalog(context.Background(), "claude", "", models, client); err == nil || len(got) != 0 || requests != 2 {
		t.Fatal("missing key did not fail closed")
	}
	client.Transport = catalogTransport(func(req *http.Request) (*http.Response, error) {
		if req.URL.Host != "api.openai.com" || req.Header.Get("Authorization") != "Bearer test-only" {
			t.Fatal("wrong OpenAI account request")
		}
		body := `{"data":[{"id":"known"},{"id":"openai-api-only"}]}`
		return &http.Response{StatusCode: http.StatusOK, Body: io.NopCloser(strings.NewReader(body))}, nil
	})
	got, err = accountCatalog(context.Background(), "codex", "test-only", models, client)
	if err != nil || !reflect.DeepEqual(got, models[:1]) {
		t.Fatalf("catalog=%v err=%v", got, err)
	}
	client.Transport = catalogTransport(func(_ *http.Request) (*http.Response, error) {
		return &http.Response{StatusCode: http.StatusUnauthorized, Body: io.NopCloser(strings.NewReader(`{"error":"private"}`))}, nil
	})
	if got, err := accountCatalog(context.Background(), "codex", "test-only", models, client); err == nil || len(got) != 0 {
		t.Fatal("unverified built-in catalog escaped failed authorization")
	}
}

func TestPrivateAIWorkersNeverReadHostCredentials(t *testing.T) {
	private := t.TempDir()
	host := t.TempDir()
	writeAuth := func(dir, key string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, "auth.json"), []byte(`{"OPENAI_API_KEY":"`+key+`"}`), 0600); err != nil {
			t.Fatal(err)
		}
	}
	writeAuth(private, "app-key")
	writeAuth(host, "host-key")
	t.Setenv("HOME", private)
	t.Setenv("CODEX_HOME", host)
	t.Setenv("HARBORLEAF_AI_ISOLATED", "1")
	t.Setenv("HARBORLEAF_CODEX_ACCOUNT_MODE", "api")
	if key := privateCodexAPIKey(); key != "" {
		t.Fatal("accepted a different config directory than the private home")
	}
	t.Setenv("CODEX_HOME", private)
	if key := privateCodexAPIKey(); key != "app-key" {
		t.Fatal("did not load app-managed API key")
	}
	t.Setenv("HARBORLEAF_CODEX_ACCOUNT_MODE", "subscription")
	if key := privateCodexAPIKey(); key != "" {
		t.Fatal("tried to use API authentication in subscription mode")
	}

	t.Setenv("CODEX_HOME", "")
	t.Setenv("CLAUDE_CONFIG_DIR", private)
	t.Setenv("ANTHROPIC_API_KEY", "test-only")
	t.Setenv("HARBORLEAF_AI_ISOLATED", "")
	if slices.Contains(providerEnvironment(), "ANTHROPIC_API_KEY=test-only") {
		t.Fatal("passed a host API key to the CLI")
	}
	t.Setenv("HARBORLEAF_AI_ISOLATED", "1")
	if !slices.Contains(providerEnvironment(), "ANTHROPIC_API_KEY=test-only") {
		t.Fatal("lost the app-managed API key passed to the Claude CLI")
	}
}
