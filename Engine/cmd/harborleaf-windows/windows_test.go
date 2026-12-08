//go:build windows

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/attachmentarchive"
	"golang.org/x/net/webdav"
	"golang.org/x/sys/windows"
)

func TestWindowsProfileAndCredential(t *testing.T) {
	root := t.TempDir()
	initial := profile{Name: "Research share", Protocol: "webdav", Address: "https://example.test/dav/", Drive: "x"}
	normalized, err := normalizeProfile(initial)
	if err != nil || normalized.Drive != "X" {
		t.Fatalf("normalize: %#v %v", normalized, err)
	}
	secret := []byte("local test credential")
	encrypted, err := credential(secret, true)
	if err != nil || bytes.Contains(encrypted, secret) {
		t.Fatal("Windows did not protect the test credential")
	}
	normalized.ID = newProfileID()
	saved := savedProfile{profile: normalized, Credential: encrypted}
	if err = writePreferences(root, preferences{Profiles: []savedProfile{saved}, Language: "zh"}); err != nil {
		t.Fatal(err)
	}
	settings, err := readPreferences(root)
	if err != nil || settings.Language != "zh" || len(settings.Profiles) != 1 {
		t.Fatalf("read preferences: %v", err)
	}
	got, err := credential(settings.Profiles[0].Credential, false)
	if err != nil || !bytes.Equal(got, secret) {
		t.Fatal("protected test credential did not round trip")
	}
	app := &controller{}
	changed := normalized
	changed.Folder = "/elsewhere"
	if _, err = app.draft(request{Profile: changed}, saved); err != uiError("target_change") {
		t.Fatalf("changed shared folder: %v", err)
	}
	for _, invalid := range []string{"COM1.txt", "a/../b", "a:stream", "x.", "x ", "folder\\file"} {
		if _, err := drivePath(invalid); err == nil {
			t.Errorf("accepted unrepresentable Windows path %q", invalid)
		}
	}
}

func TestDesktopSessionChecksOrigin(t *testing.T) {
	handler := appHandler(&controller{preferences: preferences{Language: "system"}}, "127.0.0.1:54321", "test-session")
	for _, item := range []struct {
		path, origin string
		status       int
	}{
		{"/guess/api", "http://127.0.0.1:54321", http.StatusNotFound},
		{"/test-session/api", "https://example.test", http.StatusForbidden},
		{"/test-session/api", "", http.StatusForbidden},
		{"/test-session/api", "http://127.0.0.1:54321", http.StatusOK},
	} {
		req := httptest.NewRequest("POST", "http://127.0.0.1:54321"+item.path, strings.NewReader(`{"action":"state"}`))
		req.Header.Set("Origin", item.origin)
		req.Header.Set("Content-Type", "application/json")
		rec := httptest.NewRecorder()
		handler.ServeHTTP(rec, req)
		if rec.Code != item.status {
			t.Errorf("%s from %q: got %d, want %d", item.path, item.origin, rec.Code, item.status)
		}
	}
}

func TestDesktopArchiveWithoutMountingADrive(t *testing.T) {
	dav := &webdav.Handler{FileSystem: webdav.Dir(t.TempDir()), LockSystem: webdav.NewMemLS()}
	server := httptest.NewServer(dav)
	defer server.Close()
	local := t.TempDir()
	folder := filepath.Join(local, "chat", "2", "8")
	if err := os.MkdirAll(folder, 0700); err != nil {
		t.Fatal(err)
	}
	const contents = "Windows attachment archive"
	if err := os.WriteFile(filepath.Join(folder, "field-notes.txt"), []byte(contents), 0600); err != nil {
		t.Fatal(err)
	}
	id, second := newProfileID(), newProfileID()
	app := &controller{root: t.TempDir(), preferences: preferences{Profiles: []savedProfile{
		{profile: profile{ID: id, Name: "Archive", Protocol: "webdav", Address: server.URL}},
		{profile: profile{ID: second, Name: "New computer", Protocol: "webdav", Address: server.URL}},
	}}}
	const origin = "http://127.0.0.1:54321"
	handler := appHandler(app, "127.0.0.1:54321", "test-session")
	post := func(connection string, query attachmentarchive.Request) attachmentarchive.Result {
		t.Helper()
		data, err := json.Marshal(request{Action: "archive", ID: connection, Archive: query})
		if err != nil {
			t.Fatal(err)
		}
		req := httptest.NewRequest(http.MethodPost, origin+"/test-session/api", bytes.NewReader(data))
		req.Header.Set("Origin", origin)
		req.Header.Set("Content-Type", "application/json")
		rec := httptest.NewRecorder()
		handler.ServeHTTP(rec, req)
		var result attachmentarchive.Result
		if rec.Code != http.StatusOK || json.Unmarshal(rec.Body.Bytes(), &result) != nil {
			t.Fatalf("%s: %d %s", query.Action, rec.Code, rec.Body.String())
		}
		return result
	}
	if result := post(id, attachmentarchive.Request{Action: "backup", Source: "whatsapp", Folder: local}); result.Added != 1 {
		t.Fatalf("backup: %+v", result)
	}
	if result := post(second, attachmentarchive.Request{Action: "rebuild"}); result.Added != 1 {
		t.Fatalf("recover: %+v", result)
	}
	if result := post(second, attachmentarchive.Request{Action: "gallery"}); result.Count != 1 || result.Bytes != int64(len(contents)) ||
		len(result.Entries) != 1 || result.Entries[0].Name != "field-notes.txt" || !result.Entries[0].Previewable {
		t.Fatalf("gallery: %+v", result)
	}
}

func TestDesktopConflictModelsAndLargeDraftTransport(t *testing.T) {
	root := t.TempDir()
	// Existing preference files only have language and connections.
	if err := os.WriteFile(filepath.Join(root, "connections.json"), []byte(`{"profiles":[],"language":"zh"}`), 0600); err != nil {
		t.Fatal(err)
	}
	previous, err := readPreferences(root)
	if err != nil || previous.AI.Provider != "codex" || previous.AI.selectedModel() != "" {
		t.Fatalf("default model for existing preferences: %#v, %v", previous.AI, err)
	}
	app := &controller{root: root, preferences: previous}
	handler := appHandler(app, "127.0.0.1:54321", "test-session")
	post := func(path, mediaType, body string) *httptest.ResponseRecorder {
		req := httptest.NewRequest("POST", "http://127.0.0.1:54321/test-session/"+path, strings.NewReader(body))
		req.Header.Set("Origin", "http://127.0.0.1:54321")
		req.Header.Set("Content-Type", mediaType)
		req.Header.Set("X-Harborleaf-Connection", strings.Repeat("a", 32))
		req.Header.Set("X-Harborleaf-Operation", strings.Repeat("b", 36))
		req.Header.Set("X-Harborleaf-Server-Hash", strings.Repeat("1", 64))
		req.Header.Set("X-Harborleaf-Local-Hash", strings.Repeat("2", 64))
		rec := httptest.NewRecorder()
		handler.ServeHTTP(rec, req)
		return rec
	}
	result := post("api", "application/json", `{"action":"settings","language":"en","ai":{"provider":"claude","claudeModel":"opus","codexModel":"my-codex"}}`)
	if result.Code != http.StatusOK {
		t.Fatalf("save settings: %d %s", result.Code, result.Body.String())
	}
	persisted, err := readPreferences(root)
	if err != nil || persisted.AI.selectedModel() != "opus" || persisted.AI.CodexModel != "my-codex" {
		t.Fatalf("saved models: %#v, %v", persisted, err)
	}
	if result = post("api", "application/json", `{"action":"imageAdvice","provider":"claude","model":"different","language":"en"}`); !strings.Contains(result.Body.String(), "ai_settings_changed") {
		t.Fatalf("stale consent: %d %s", result.Code, result.Body.String())
	}
	draft := strings.Repeat("草稿\n", 170_000)
	result = post("api/merge", "text/plain; charset=utf-8", draft)
	// No such connection, but a complete large body reaches the controller.
	if result.Code != http.StatusConflict || !strings.Contains(result.Body.String(), "not_found") {
		t.Fatalf("large merge body: %d %s", result.Code, result.Body.String())
	}
	oversized, _ := json.Marshal(request{Action: "state", Path: draft})
	if result = post("api", "application/json", string(oversized)); result.Code != http.StatusBadRequest {
		t.Fatalf("unrelated operation accepted oversized control body: %d", result.Code)
	}
}

func TestWinFspOfflineRoundTrip(t *testing.T) {
	if os.Getenv("HARBORLEAF_TEST_WINFSP") != "1" {
		t.Skip("enable on a Windows host with the WinFsp Core driver")
	}
	if runtime.GOARCH != "amd64" {
		t.Fatalf("expected Windows x86-64, got %s", runtime.GOARCH)
	}
	if err := checkWinFsp(); err != nil {
		t.Fatal(err)
	}
	testFolder := t.TempDir()
	path := filepath.Join(testFolder, "field-note.txt")
	const original = "original note\n"
	const edited = "edited while offline\n"
	if err := os.WriteFile(path, []byte(original), 0600); err != nil {
		t.Fatal(err)
	}
	dav := &webdav.Handler{FileSystem: webdav.Dir(testFolder), LockSystem: webdav.NewMemLS()}
	var offline atomic.Bool
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if offline.Load() {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		if r.Method == "REPORT" {
			// The fixture doesn't implement RFC 6578 sync collections.
			w.WriteHeader(http.StatusNotImplemented)
			return
		}
		head := func(target string) *httptest.ResponseRecorder {
			check := httptest.NewRequest(http.MethodHead, target, nil)
			rec := httptest.NewRecorder()
			dav.ServeHTTP(rec, check)
			return rec
		}
		// The local handler supplies ETags. Enforce the source and tagged
		// destination conditions used by Harborleaf's staged DAV uploads.
		if r.Method == http.MethodPut || r.Method == "MOVE" {
			rec := head(r.URL.RequestURI())
			if tag := r.Header.Get("If-Match"); tag != "" && (rec.Code != 200 || rec.Header().Get("ETag") != tag) ||
				r.Header.Get("If-None-Match") == "*" && rec.Code == 200 {
				w.WriteHeader(http.StatusPreconditionFailed)
				return
			}
		}
		if r.Header.Get("If") != "" {
			dest := r.Header.Get("Destination")
			if dest == "" {
				dest = "http://" + r.Host + r.URL.RequestURI()
			}
			target, err := url.Parse(dest)
			tag, found := strings.CutPrefix(r.Header.Get("If"), "<"+dest+"> ([")
			tag, complete := strings.CutSuffix(tag, "])")
			if err != nil || !found || !complete {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			rec := head(target.RequestURI())
			if rec.Code != 200 || rec.Header().Get("ETag") != tag {
				w.WriteHeader(http.StatusPreconditionFailed)
				return
			}
			r.Header.Del("If")
		}
		dav.ServeHTTP(w, r)
	}))
	defer server.Close()

	root := t.TempDir()
	p := savedProfile{profile: profile{
		ID: newProfileID(), Name: "Test share", Protocol: "webdav", Address: server.URL,
	}}
	if err := probe(context.Background(), p); err != nil {
		t.Fatalf("probe: %v", err)
	}

	open := func() *mount {
		t.Helper()
		occupied, err := windows.GetLogicalDrives()
		if err != nil {
			t.Fatal(err)
		}
		drive, err := driveLetter("", occupied)
		if err != nil {
			t.Fatal(err)
		}
		m, err := prepareMount(root, p, drive)
		if err != nil {
			t.Fatal(err)
		}
		if err := m.waitReady(); err != nil {
			_ = m.disconnect()
			t.Fatalf("attach %s: %v", drive, err)
		}
		return m
	}
	first := open()
	t.Cleanup(func() { _ = first.disconnect() })
	name := "field-note.txt"
	driveFile := filepath.Join(first.drive+`\`, name)
	if got, err := os.ReadFile(driveFile); err != nil || string(got) != original {
		t.Fatalf("read through the drive: %q %v", got, err)
	}
	if err := first.fs.store.Pin(name); err != nil {
		t.Fatal(err)
	}
	waitFor(t, "offline selection", func() bool {
		status, err := first.fs.store.Status()
		return err == nil && status.PinReady == 1
	})
	if err := first.disconnect(); err != nil {
		t.Fatalf("first disconnect: %v", err)
	}

	offline.Store(true)
	m := open()
	t.Cleanup(func() { _ = m.disconnect() })
	driveFile = filepath.Join(m.drive+`\`, name)
	if got, err := os.ReadFile(driveFile); err != nil || string(got) != original {
		t.Fatalf("read the pinned file offline: %q %v", got, err)
	}
	if err := os.WriteFile(driveFile, []byte(edited), 0600); err != nil {
		t.Fatalf("save through File Explorer's drive interface: %v", err)
	}
	if got, err := os.ReadFile(driveFile); err != nil || string(got) != edited {
		t.Fatalf("offline changes: %q %v", got, err)
	}
	if got, err := os.ReadFile(path); err != nil || string(got) != original {
		t.Fatalf("offline save reached the fixture: %q %v", got, err)
	}
	offline.Store(false)
	waitFor(t, "saved file to upload", func() bool {
		got, err := os.ReadFile(path)
		status, statusErr := m.fs.store.Status()
		return err == nil && string(got) == edited && statusErr == nil &&
			status.Queued+status.Uploading+status.Verifying+status.Conflicts+status.Errors == 0
	})
	if err := m.disconnect(); err != nil {
		t.Fatalf("safe disconnect: %v", err)
	}
	if err := m.disconnect(); err != nil {
		t.Fatalf("repeat disconnect: %v", err)
	}
}

func waitFor(t *testing.T, phase string, done func() bool) {
	t.Helper()
	for deadline := time.Now().Add(25 * time.Second); time.Now().Before(deadline); {
		if done() {
			return
		}
		time.Sleep(100 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %s", phase)
}
