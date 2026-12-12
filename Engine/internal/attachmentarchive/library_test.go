package attachmentarchive

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	"github.com/klauspost/compress/zstd"
	"golang.org/x/net/webdav"
)

func TestCodexArchivesBothHeadersAndPreservesCompressedObjects(t *testing.T) {
	const id = "4d3ccc1e-a2d0-409a-a556-bd7faa2569ae"
	const base = "rollout-2025-01-02T03-04-05-" + id + ".jsonl"
	legacy := []byte(`{"id":"` + id + `","timestamp":"2025-01-02T03:04:05Z","cwd":"/workspace/legacy"}` + "\n")
	modern := []byte(`{"type":"session_meta","payload":{"id":"` + id + `","timestamp":"2025-01-02T03:04:05Z","cwd":"/workspace/modern"}}` + "\n")
	encoder, err := zstd.NewWriter(nil, zstd.WithEncoderConcurrency(1))
	if err != nil {
		t.Fatal(err)
	}
	defer encoder.Close()
	compressed := encoder.EncodeAll(legacy, nil)
	source := t.TempDir()
	for name, data := range map[string][]byte{
		"sessions/2025/01/02/" + base:                                        legacy,
		"sessions/2025/01/02/" + base + ".zst":                               compressed,
		"archived_sessions/" + base:                                          modern,
		"archived_sessions/" + base + ".zst":                                 encoder.EncodeAll(modern, nil),
		"archived_sessions/rollout-2025-01-03T03-04-05-" + id + ".jsonl.zst": []byte("broken frame"),
		"archived_sessions/rollout-2025-01-04T03-04-05-aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.jsonl.zst": compressed,
	} {
		file := filepath.Join(source, filepath.FromSlash(name))
		if err := os.MkdirAll(filepath.Dir(file), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(file, data, 0600); err != nil {
			t.Fatal(err)
		}
	}
	serverRoot := t.TempDir()
	server := httptest.NewServer(&webdav.Handler{FileSystem: webdav.Dir(serverRoot), LockSystem: webdav.NewMemLS()})
	defer server.Close()
	config := remote.Config{Kind: "webdav", Name: "test", Options: map[string]string{"url": server.URL + "/"}}
	state := t.TempDir()
	backup := Request{Action: "backup", Source: "codex", Folder: source}
	if result, err := Run(t.Context(), config, state, backup); err != nil || result.Added != 4 || result.Skipped != 2 {
		t.Fatalf("Codex backup: %+v, %v", result, err)
	}
	archive := filepath.Join(serverRoot, defaultFolder, "harborleaf-v1")
	oldVisible, err := filepath.Glob(filepath.Join(archive, "records", "*.json"))
	if err != nil || len(oldVisible) != 2 {
		t.Fatalf("old manifest list: %v, %v", oldVisible, err)
	}
	if data, err := os.ReadFile(filepath.Join(archive, "objects", sum(compressed)+".bin")); err != nil || !bytes.Equal(data, compressed) {
		t.Fatalf("archived bytes must match the compressed file: %v", err)
	}
	rebuilt := t.TempDir()
	if result, err := Run(t.Context(), config, rebuilt, Request{Action: "rebuild"}); err != nil || result.Added != 4 {
		t.Fatalf("rebuild: %+v, %v", result, err)
	}
	result, err := Run(t.Context(), config, rebuilt, Request{Action: "gallery", Query: "/workspace/legacy"})
	if err != nil || result.Count != 4 || result.Matching != 2 {
		t.Fatalf("search: %+v, %v", result, err)
	}
	for _, entry := range result.Entries {
		if entry.Name == base+".zst" {
			preview, err := Run(t.Context(), config, rebuilt, Request{Action: "preview", ID: entry.ID})
			if err != nil {
				t.Fatal(err)
			}
			if text, err := os.ReadFile(preview.Preview); err != nil || !bytes.Equal(text, legacy) {
				t.Fatalf("decoded preview: %q, %v", text, err)
			}
			return
		}
	}
	t.Fatal("compressed Codex transcript missing in the gallery")
}

func TestGalleryUsesOneEntryForAnArchivedWeChatMigrationGroup(t *testing.T) {
	config := remote.Config{Kind: "webdav", Options: map[string]string{"url": "http://127.0.0.1:9/"}}
	dest, err := locate(t.Context(), config, defaultFolder)
	if err != nil {
		t.Fatal(err)
	}
	state := t.TempDir()
	root, err := os.OpenRoot(state)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	lib := library{root: root, dest: dest}
	original := record{ID: "10000000-0000-4000-8000-000000000001", Source: "wechat", Target: dest.identity,
		Paths: []string{"account/msg/file/2026-01/report.pdf"}, Bytes: 31, Stamp: stamp{Size: 31, Links: 1}, SHA256: strings.Repeat("a", 64)}
	complete := original
	complete.ID = "10000000-0000-4000-8000-000000000002"
	complete.WeChatMigration = &wechatMigration{OriginalID: original.ID, Paths: []string{"old-account/Message/MessageTemp/chat/File/original.pdf"}}
	for _, row := range []record{original, complete} {
		if added, err := lib.insert(row); err != nil || !added {
			t.Fatalf("store manifest %s: %v", row.ID, err)
		}
	}
	result, err := Run(t.Context(), config, state, Request{Action: "gallery"})
	if err != nil || result.Count != 1 || result.Bytes != original.Bytes || len(result.Entries) != 1 || result.Entries[0].ID != complete.ID {
		t.Fatalf("gallery migration result: %+v, %v", result, err)
	}
	result, err = Run(t.Context(), config, state, Request{Action: "gallery", Query: `微信 文件 old-account\Message\MessageTemp original.pdf`})
	if err != nil || result.Matching != 1 || result.Entries[0].ID != complete.ID {
		t.Fatalf("search for the old WeChat path: %+v, %v", result, err)
	}
	bad := complete
	bad.WeChatMigration = &wechatMigration{OriginalID: original.ID, Paths: []string{"account/Message/MessageTemp/chat/Rec/file.pdf"}}
	data, err := json.Marshal(bad)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := parseRecord(data, dest.identity, complete.ID); !errors.Is(err, errArchiveChecksum) {
		t.Fatalf("accepted an out-of-scope alias: %v", err)
	}
	complete.SHA256 = strings.Repeat("b", 64)
	if got := galleryRecords([]record{original, complete}); len(got) != 2 {
		t.Fatalf("a companion with different content hid the original: %+v", got)
	}
}

func TestGalleryFoldsOnlyEqualChatPathGroups(t *testing.T) {
	config := remote.Config{Kind: "webdav", Options: map[string]string{"url": "http://127.0.0.1:9/"}}
	dest, err := locate(t.Context(), config, defaultFolder)
	if err != nil {
		t.Fatal(err)
	}
	state := t.TempDir()
	root, err := os.OpenRoot(state)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	lib := library{root: root, dest: dest}
	older := record{Source: "wechat", Target: dest.identity, Bytes: 10, SHA256: strings.Repeat("a", 64),
		Paths: []string{"account/msg/file/2026-01/report.pdf", "account/msg/file/2026-01/alias.pdf"},
		Stamp: stamp{Size: 10, Links: 2, Mtime: time.Date(2026, 1, 8, 12, 0, 0, 0, time.Local).Unix()}}
	newest := older
	newest.Paths = []string{older.Paths[1], older.Paths[0]}
	newest.Archived++
	newest.Stamp.Mtime += int64(24 * time.Hour / time.Second)
	otherPath := older
	otherPath.Paths = []string{older.Paths[0]}
	otherHash := older
	otherHash.SHA256 = strings.Repeat("b", 64)
	withMigration := older
	withMigration.WeChatMigration = &wechatMigration{OriginalID: "20000000-0000-4000-8000-000000000009",
		Paths: []string{"account/Message/MessageTemp/chat/File/old.pdf"}}
	transcript := record{Source: "codex", Target: dest.identity, Bytes: 10, SHA256: older.SHA256,
		Paths: []string{"archived_sessions/rollout-2025-01-02T03-04-05-4d3ccc1e-a2d0-409a-a556-bd7faa2569ae.jsonl"},
		Stamp: stamp{Size: 10, Links: 1}, Session: &session{Title: "Title", SessionID: "4d3ccc1e-a2d0-409a-a556-bd7faa2569ae"}}
	for index, row := range []record{older, newest, otherPath, otherHash, withMigration, transcript, transcript} {
		row.ID = fmt.Sprintf("20000000-0000-4000-8000-%012d", index+1)
		if added, err := lib.insert(row); err != nil || !added {
			t.Fatalf("store %s: %v", row.ID, err)
		}
	}
	result, err := Run(t.Context(), config, state, Request{Action: "gallery", Query: "微信 文档 2026-01-08 aaaaaaaa"})
	if err != nil || result.Count != 6 || result.Matching != 3 || result.Entries[0].ID != "20000000-0000-4000-8000-000000000002" {
		t.Fatalf("folding and searching records: %+v, %v", result, err)
	}
}

func TestBackupRecoversMissingRemoteFilesAndRebuildRepairsLocalManifest(t *testing.T) {
	serverRoot := t.TempDir()
	server := httptest.NewServer(&webdav.Handler{FileSystem: webdav.Dir(serverRoot), LockSystem: webdav.NewMemLS()})
	defer server.Close()
	config := remote.Config{Kind: "webdav", Name: "test", Options: map[string]string{"url": server.URL + "/"}}
	state, source := t.TempDir(), t.TempDir()
	folder := filepath.Join(source, "chat", "2", "8")
	if err := os.MkdirAll(folder, 0700); err != nil {
		t.Fatal(err)
	}
	body := []byte("attachment to restore")
	if err := os.WriteFile(filepath.Join(folder, "first.txt"), body, 0600); err != nil {
		t.Fatal(err)
	}
	run := func(request Request) Result {
		t.Helper()
		result, err := Run(t.Context(), config, state, request)
		if err != nil {
			t.Fatalf("%s: %+v, %v", request.Action, result, err)
		}
		return result
	}
	backup := Request{Action: "backup", Source: "whatsapp", Folder: source}
	if result := run(backup); result.Added != 1 {
		t.Fatalf("initial backup: %+v", result)
	}
	first := run(Request{Action: "gallery"})
	manifest := first.Entries[0].ID + ".json"
	base := filepath.Join(serverRoot, defaultFolder, "harborleaf-v1")
	object := filepath.Join(base, "objects", sum(body)+".bin")
	if err := os.Remove(object); err != nil {
		t.Fatal(err)
	}
	if result := run(backup); result.Unchanged != 1 || result.Skipped != 0 {
		t.Fatalf("restoring missing object: %+v", result)
	}
	if restored, err := os.ReadFile(object); err != nil || !bytes.Equal(restored, body) {
		t.Fatalf("restored object: %q, %v", restored, err)
	}
	remoteManifest := filepath.Join(base, "records", manifest)
	original, err := os.ReadFile(remoteManifest)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(remoteManifest); err != nil {
		t.Fatal(err)
	}
	if result := run(backup); result.Unchanged != 1 || result.Skipped != 0 {
		t.Fatalf("restoring missing manifest: %+v", result)
	}
	if restored, err := os.ReadFile(remoteManifest); err != nil || !bytes.Equal(restored, original) {
		t.Fatalf("original manifest changed during restoration: %s, %v", restored, err)
	}
	dest, err := locate(t.Context(), config, defaultFolder)
	if err != nil {
		t.Fatal(err)
	}
	localManifest := filepath.Join(state, dest.identity, "records", manifest)
	if err := os.WriteFile(localManifest, []byte("{"), 0600); err != nil {
		t.Fatal(err)
	}
	damaged := run(Request{Action: "gallery"})
	if damaged.Count != 0 {
		t.Fatalf("damaged local manifest visible: %+v", damaged)
	}
	if result := run(Request{Action: "rebuild"}); result.Added != 1 || result.Skipped != 0 {
		t.Fatalf("repair from remote: %+v", result)
	}
	if gallery := run(Request{Action: "gallery", Revision: damaged.Revision}); gallery.NotModified || gallery.Count != 1 || gallery.Entries[0].ID != first.Entries[0].ID {
		t.Fatalf("repaired record missing: %+v", gallery)
	}
	if err := os.WriteFile(remoteManifest, []byte("{"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(folder, "second.txt"), []byte("independent attachment"), 0600); err != nil {
		t.Fatal(err)
	}
	if result := run(backup); result.Skipped != 1 || result.Added != 1 {
		t.Fatalf("damaged remote manifest blocked an independent file: %+v", result)
	}
}

func TestWebDAVDuplicateBackupUsesTwoDirectoryListings(t *testing.T) {
	var collecting atomic.Bool
	var lists, fileReads atomic.Int64
	dav := &webdav.Handler{FileSystem: webdav.Dir(t.TempDir()), LockSystem: webdav.NewMemLS()}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, request *http.Request) {
		if collecting.Load() {
			name := strings.TrimRight(request.URL.Path, "/")
			if request.Method == "PROPFIND" && request.Header.Get("Depth") == "1" && (strings.HasSuffix(name, "/records") || strings.HasSuffix(name, "/objects")) {
				lists.Add(1)
			}
			if request.Method == "GET" || request.Method == "PROPFIND" && request.Header.Get("Depth") == "0" {
				fileReads.Add(1)
			}
		}
		dav.ServeHTTP(w, request)
	}))
	defer server.Close()
	config := remote.Config{Kind: "webdav", Name: "test", Options: map[string]string{"url": server.URL + "/"}}
	state, source := t.TempDir(), t.TempDir()
	folder := filepath.Join(source, "chat", "2", "8")
	if err := os.MkdirAll(folder, 0700); err != nil {
		t.Fatal(err)
	}
	const files = 12
	for index := range files {
		name := fmt.Sprintf("file-%d.txt", index)
		if err := os.WriteFile(filepath.Join(folder, name), []byte(name), 0600); err != nil {
			t.Fatal(err)
		}
	}
	backup := Request{Action: "backup", Source: "whatsapp", Folder: source}
	if result, err := Run(t.Context(), config, state, backup); err != nil || result.Added != files {
		t.Fatalf("first backup: %+v (%v)", result, err)
	}
	collecting.Store(true)
	if result, err := Run(t.Context(), config, state, backup); err != nil || result.Unchanged != files {
		t.Fatalf("duplicate backup: %+v (%v)", result, err)
	}
	if lists.Load() != 2 || fileReads.Load() != 0 {
		t.Fatalf("duplicate backup requested %d directory listings and %d individual file reads", lists.Load(), fileReads.Load())
	}
}

func TestWeChatBackupRequiresExplicitSwitchBetweenTargets(t *testing.T) {
	serverRoot := t.TempDir()
	server := httptest.NewServer(&webdav.Handler{FileSystem: webdav.Dir(serverRoot), LockSystem: webdav.NewMemLS()})
	defer server.Close()
	config := remote.Config{Kind: "webdav", Name: "test", Options: map[string]string{"url": server.URL + "/"}}
	parent := filepath.Join(t.TempDir(), "attachment-archive")
	first, second := filepath.Join(parent, "first"), filepath.Join(parent, "second")
	source := t.TempDir()
	folder := filepath.Join(source, "account", "msg", "file", "2026-01")
	if err := os.MkdirAll(folder, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(folder, "record.txt"), []byte("WeChat attachment"), 0600); err != nil {
		t.Fatal(err)
	}
	run := func(state string, request Request, expectedCode string) Result {
		t.Helper()
		result, err := Run(t.Context(), config, state, request)
		if code := ErrorCode(err); code != expectedCode {
			t.Fatalf("%s on %s: got %s (%v), want %s", request.Action, filepath.Base(state), code, err, expectedCode)
		}
		return result
	}
	backup := Request{Action: "backup", Source: "wechat", Folder: source}
	if result := run(first, backup, "ok"); result.Added != 1 {
		t.Fatalf("first archive: %+v", result)
	}
	run(second, Request{Action: "configure", Directory: "Other"}, "ok")
	run(second, Request{Action: "inspect", Source: "wechat", Folder: source}, "ok")
	run(second, backup, "archive_wechat_bound")
	run(second, Request{Action: "wechatSwitch", Directory: "Stale"}, "archive_invalid")
	if _, err := os.Stat(filepath.Join(serverRoot, "Other")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("the blocked backup wrote to the second target: %v", err)
	}
	run(second, Request{Action: "wechatSwitch", Directory: "Other"}, "ok")
	if result := run(second, backup, "ok"); result.Added != 1 {
		t.Fatalf("archive after switching: %+v", result)
	}
	run(first, backup, "archive_wechat_bound")
	if result := run(first, Request{Action: "gallery"}, "ok"); result.Count != 1 {
		t.Fatalf("historical gallery: %+v", result)
	}
}

func TestWebDAVGalleryWhileNextBackupIsUploading(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 25*time.Second)
	defer cancel()
	first, second := "first verified backup", "second verified backup, currently uploading"
	uploading, resume := make(chan struct{}), make(chan struct{})
	var hold sync.Once
	serverRoot := t.TempDir()
	dav := &webdav.Handler{FileSystem: webdav.Dir(serverRoot), LockSystem: webdav.NewMemLS()}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, request *http.Request) {
		if request.Method == http.MethodPut && request.ContentLength == int64(len(second)) && strings.Contains(request.URL.Path, "/objects/pending-") {
			hold.Do(func() { close(uploading) })
			select {
			case <-resume:
			case <-ctx.Done():
				return
			}
		}
		dav.ServeHTTP(w, request)
	}))
	defer server.Close()
	var release sync.Once
	defer release.Do(func() { close(resume) })
	config := remote.Config{Kind: "webdav", Name: "test", Options: map[string]string{"url": server.URL + "/"}}
	library, source := t.TempDir(), t.TempDir()
	write := func(name, body string) {
		t.Helper()
		file := filepath.Join(source, "chat", "2", "8", name)
		if err := os.MkdirAll(filepath.Dir(file), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(file, []byte(body), 0600); err != nil {
			t.Fatal(err)
		}
	}
	check := func(dir string, request Request) Result {
		t.Helper()
		result, err := Run(ctx, config, dir, request)
		if err != nil {
			t.Fatalf("%s: %v", request.Action, err)
		}
		return result
	}
	backup := Request{Action: "backup", Source: "whatsapp", Folder: source}
	write("first.txt", first)
	write("messages.sqlite", "must stay local")
	if result := check(library, backup); result.Added != 1 || result.Skipped != 0 {
		t.Fatalf("first backup: %+v", result)
	}
	write("second.txt", second)
	finished := make(chan error, 1)
	go func() {
		_, err := Run(ctx, config, library, backup)
		finished <- err
	}()
	select {
	case <-uploading:
	case err := <-finished:
		t.Fatalf("backup stopped before uploading: %v", err)
	case <-ctx.Done():
		t.Fatal("second file never reached the server")
	}
	before := check(library, Request{Action: "gallery"})
	if before.Count != 1 || before.Bytes != int64(len(first)) || len(before.Entries) != 1 {
		t.Fatalf("in-progress file entered gallery: %+v", before)
	}
	if poll := check(library, Request{Action: "gallery", Revision: before.Revision}); !poll.NotModified || len(poll.Entries) > 0 {
		t.Fatalf("identical poll returned the gallery again: %+v", poll)
	}
	if search := check(library, Request{Action: "gallery", Query: "second", Revision: before.Revision}); search.NotModified || search.Count != 1 || search.Matching != 0 {
		t.Fatalf("search incorrectly reused an unfiltered page: %+v", search)
	}
	preview := check(library, Request{Action: "preview", ID: before.Entries[0].ID})
	if bytes, err := os.ReadFile(preview.Preview); err != nil || string(bytes) != first {
		t.Fatalf("verified preview during upload: %q, %v", bytes, err)
	}
	release.Do(func() { close(resume) })
	if err := <-finished; err != nil {
		t.Fatal(err)
	}
	if poll := check(library, Request{Action: "gallery", Revision: before.Revision}); poll.NotModified || poll.Count != 2 || poll.Revision == before.Revision {
		t.Fatalf("committed upload did not invalidate the previous page: %+v", poll)
	}
	after := check(library, Request{Action: "gallery", Query: "first"})
	if after.Count != 2 || after.Bytes != int64(len(first)+len(second)) || after.Matching != 1 {
		t.Fatalf("gallery total after finishing: %+v", after)
	}
	fresh := t.TempDir()
	if result := check(fresh, Request{Action: "rebuild"}); result.Added != 2 || result.Skipped != 0 {
		t.Fatalf("rebuild: %+v", result)
	}
	if result := check(fresh, Request{Action: "rebuild"}); result.Added != 0 {
		t.Fatalf("rebuild must be idempotent: %+v", result)
	}
	object := filepath.Join(serverRoot, defaultFolder, "harborleaf-v1", "objects", sum([]byte(first))+".bin")
	if err := os.WriteFile(object, []byte(strings.Repeat("x", len(first))), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := Run(ctx, config, fresh, Request{Action: "preview", ID: before.Entries[0].ID}); !errors.Is(err, errArchiveChecksum) {
		t.Fatalf("preview of corrupted object returned %v", err)
	}
}
