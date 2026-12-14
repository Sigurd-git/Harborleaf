package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	"github.com/Sigurd-git/harborleaf/engine/internal/store"
)

// Isolated memory fixture; no service listener, mounted directory or real remote.
type actionBackend struct{}

func (actionBackend) List(context.Context, string) ([]remote.Entry, error) { return nil, nil }
func (actionBackend) Stat(context.Context, string) (remote.Version, error) {
	return remote.Version{}, remote.ErrNotFound
}
func (actionBackend) Open(context.Context, string, int64, int64) (io.ReadCloser, error) {
	return nil, remote.ErrNotFound
}
func (actionBackend) Put(context.Context, string, io.Reader, int64, *remote.Version) (remote.Version, error) {
	return remote.Version{}, remote.ErrUnsupported
}
func (actionBackend) Mkdir(context.Context, string) error { return remote.ErrUnsupported }
func (actionBackend) Move(context.Context, string, string, *remote.Version) error {
	return remote.ErrUnsupported
}
func (actionBackend) Delete(context.Context, string, *remote.Version) error {
	return remote.ErrUnsupported
}
func (actionBackend) Conditional() bool { return true }
func (actionBackend) Close() error      { return nil }

func TestStorageActionsStayLocalAndRejectPathArguments(t *testing.T) {
	s, err := store.Open(store.Options{Path: t.TempDir(), Volume: "00112233-4455-4677-8899-aabbccddeeff", Identity: "storage", MinFreeBytes: 1})
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	handler := actionHandler(s, func() { t.Fatal("unexpected shutdown") }, func(w http.ResponseWriter, status int, value any) {
		w.WriteHeader(status)
		json.NewEncoder(w).Encode(value)
	})
	for _, body := range []string{`{"action":"storageReport"}`, `{ "action": "reclaimStorage" }`, `{"action":"releaseCache"}`} {
		request := httptest.NewRequest(http.MethodPost, "/v1/action", strings.NewReader(body))
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, request)
		var receipt struct {
			OK      bool
			Storage store.StorageReport
		}
		if err := json.Unmarshal(response.Body.Bytes(), &receipt); err != nil || response.Code != 200 || !receipt.OK ||
			receipt.Storage.BytesUsed <= 0 || receipt.Storage.RootPinned || receipt.Storage.BytesUsed != receipt.Storage.DatabaseBytes+receipt.Storage.DatabaseFreeBytes {
			t.Fatalf("%s: %d %s err=%v", body, response.Code, response.Body.String(), err)
		}
	}
	for _, body := range []string{
		`{"action":"releaseCache","path":"partial"}`, `{"action":"releaseCache","path":""}`,
		`{"action":"releaseCache","path":null}`, `{"action":"storageReport","action":"releaseCache"}`,
		`{"action":"reclaimStorage","operationID":"id"}`, `{"action":"reclaimStorage"} {}`,
	} {
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, httptest.NewRequest(http.MethodPost, "/v1/action", strings.NewReader(body)))
		if response.Code != http.StatusBadRequest {
			t.Fatalf("invalid action accepted %s", body)
		}
	}
}

func TestActionPermanentDeleteAndTrashRejection(t *testing.T) {
	s, err := store.Open(store.Options{Path: t.TempDir(), Volume: "00112233-4455-4677-8899-aabbccddeeff", Identity: "action-fixture", MinFreeBytes: 1})
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	if err := s.Pause(true); err != nil {
		t.Fatal(err)
	}
	if err := s.Start(func(context.Context) (remote.Backend, error) { return actionBackend{}, nil }); err != nil {
		t.Fatal(err)
	}
	if err := s.MkdirAll("target/sub", 0700); err != nil {
		t.Fatal(err)
	}
	write := func(w http.ResponseWriter, status int, value any) {
		w.WriteHeader(status)
		json.NewEncoder(w).Encode(value)
	}
	handler := actionHandler(s, func() {}, write)
	call := func(body string) (int, map[string]any) {
		request := httptest.NewRequest(http.MethodPost, "/v1/action", bytes.NewBufferString(body))
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, request)
		var result map[string]any
		if err := json.Unmarshal(response.Body.Bytes(), &result); err != nil {
			t.Fatal(err)
		}
		return response.Code, result
	}
	status, result := call(`{"action":"trash","path":"target","operationID":"12345678-1234-4234-8234-123456789abc"}`)
	if status != 409 || result["code"] != "trash_disabled" {
		t.Fatalf("legacy action: %d %+v", status, result)
	}
	if _, err := s.Stat("target/sub"); err != nil {
		t.Fatal("trash rejection changed namespace", err)
	}
	for _, body := range []string{
		`{"action":"delete","path":"target"}`,
		`{"action":"delete","path":"","operationID":"12345678-1234-4234-8234-123456789abc"}`,
		`{"action":"delete","path":"/target","operationID":"12345678-1234-4234-8234-123456789abc"}`,
	} {
		if status, result := call(body); status != 409 || result["ok"] == true {
			t.Fatalf("invalid request accepted: %d %+v", status, result)
		}
	}
	body := `{"action":"delete","path":"target","operationID":"12345678-1234-4234-8234-123456789abc"}`
	status, result = call(body)
	if status != 200 || result["ok"] != true {
		t.Fatalf("delete: %d %+v", status, result)
	}
	encoded, _ := json.Marshal(result)
	status, again := call(body)
	encodedAgain, _ := json.Marshal(again)
	if status != 200 || !bytes.Equal(encoded, encodedAgain) {
		t.Fatalf("retry: %d %+v", status, again)
	}
	if status, result := call(`{"action":"delete","path":"other","operationID":"12345678-1234-4234-8234-123456789abc"}`); status != 409 || result["code"] != "invalid" {
		t.Fatalf("ID mismatch: %d %+v", status, result)
	}
	items, err := s.ListTrash()
	if err != nil || len(items) != 0 {
		t.Fatalf("unexpected trash: %+v %v", items, err)
	}
}

func TestActionStreamedMergeBody(t *testing.T) {
	s, err := store.Open(store.Options{Path: t.TempDir(), Volume: "00112233-4455-4677-8899-aabbccddeeff", Identity: "stream-merge"})
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	handler := actionHandler(s, func() {}, func(w http.ResponseWriter, status int, v any) { w.WriteHeader(status); json.NewEncoder(w).Encode(v) })
	call := func(target, kind, draft string) (int, string) {
		r := httptest.NewRequest(http.MethodPost, target, strings.NewReader(draft))
		r.Header.Set("Content-Type", kind)
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, r)
		return w.Code, w.Body.String()
	}
	large := strings.Repeat("x", (1<<20)+1)
	target := "/v1/action?action=mergeText&operationID=12345678-1234-4234-8234-123456789abc&serverSHA256=" + strings.Repeat("0", 64) + "&localSHA256=" + strings.Repeat("1", 64)
	// Validate an invalid byte after the former ceiling. The valid counterpart
	// reaches lookup and fails only because this store has no pending conflict.
	if code, body := call(target, "text/plain; charset=utf-8", large+"\xff"); code != 409 || !strings.Contains(body, `"code":"invalid"`) {
		t.Fatalf("invalid draft: %d %s", code, body)
	}
	if code, body := call(target, "text/plain; charset=utf-8", large); code != 409 || !strings.Contains(body, "no rows") {
		t.Fatalf("large merge: %d %s", code, body)
	}
	if code, _ := call("/v1/action", "application/json", `{"action":"sync","path":"`+large+`"}`); code != 400 {
		t.Fatalf("unrelated oversized request: %d", code)
	}
}
