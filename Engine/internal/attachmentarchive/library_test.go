package attachmentarchive

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	"golang.org/x/net/webdav"
)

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
