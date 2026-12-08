package store_test

import (
	"database/sql"
	"errors"
	"os"
	"path/filepath"
	"syscall"
	"testing"

	"github.com/Sigurd-git/harborleaf/engine/internal/store"
)

func TestFinderMetadataPolicySettlesExistingQueueAndKeepsServerFiles(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed(".DS_Store", "remote", false)
	b.seed("sub/.DS_Store", "remote", false)
	h := newStoreHarness(t, b)
	requireWrite(t, h.store, ".DS_Store", "cached")
	requireWrite(t, h.store, "sub/.DS_Store", "cached")
	db, err := sql.Open("sqlite3", filepath.Join(h.opts.Path, "state.sqlite")+"?mode=rw&_busy_timeout=5000")
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	result, err := db.Exec(`UPDATE ops SET state='verify',tries=12310,error='MOVE HTTP 405',reason_code='unsupported' WHERE path='.DS_Store'`)
	if err != nil {
		t.Fatal(err)
	}
	if count, err := result.RowsAffected(); err != nil || count != 1 {
		t.Fatalf("seed legacy verification: count=%d error=%v", count, err)
	}
	h.opts.IgnoreFinderMetadata = true
	h.reopen()
	h.replay()
	requireSettled(t, h.store)
	for _, path := range []string{".DS_Store", "sub/.DS_Store"} {
		var state string
		var tries int
		if err := db.QueryRow(`SELECT state,tries FROM ops WHERE path=?`, path).Scan(&state, &tries); err != nil {
			t.Fatal(err)
		}
		if state != "cancelled" || path == ".DS_Store" && tries != 12310 {
			t.Fatalf("%s: state=%s attempts=%d", path, state, tries)
		}
		requireRemote(t, b, path, "remote")
		if f, err := h.store.OpenFile(path, os.O_CREATE|os.O_RDWR|os.O_TRUNC, 0600); !errors.Is(err, syscall.EROFS) {
			if f != nil {
				_ = f.Close()
			}
			t.Fatalf("ignored open for %q: %v", path, err)
		}
	}
	if calls := b.mutations(); len(calls) != 0 {
		t.Fatalf("ignore policy changed remote files: %+v", calls)
	}

	// The preference is read again from service options at restart. Only
	// edits made after turning it off become pending again.
	h.opts.IgnoreFinderMetadata = false
	h.reopen()
	requireWrite(t, h.store, ".DS_Store", "again!")
	requireSettled(t, h.store)
	requireRemote(t, b, ".DS_Store", "again!")
}

func TestFinderMetadataPolicyImportAndOfflinePin(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("album/.DS_Store", "remote", false)
	b.seed("directory/.DS_Store/.DS_Store.notes", "ordinary", false)
	h := newStoreHarness(t, b)
	h.opts.IgnoreFinderMetadata = true
	h.reopen()
	if _, err := h.store.ReadDir("album"); err != nil {
		t.Fatal(err)
	}
	if _, err := h.store.Open("album/.DS_Store"); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("uncached Finder metadata was not skipped: %v", err)
	}
	if err := h.store.Pin("album/.DS_Store"); !errors.Is(err, syscall.EROFS) {
		t.Fatalf("ignored file pin: %v", err)
	}
	if err := h.store.Pin("album"); err != nil {
		t.Fatal(err)
	}
	status := waitStatus(t, h.store, "album offline ready without Finder metadata", func(status store.Status) bool {
		return status.Badges["album"] == "ready"
	})
	if status.PinTotal != 1 || status.PinReady != 1 || len(status.MissingPins) != 0 || status.Cached["album/.DS_Store"] {
		t.Fatalf("unexpected pin status: %+v", status)
	}
	watched, err := h.store.WatchedStatus([]string{"album", "album/.DS_Store"})
	if err != nil || watched.Badges["album"] != "ready" || watched.Badges["album/.DS_Store"] != "online" {
		t.Fatalf("unexpected watched status: %+v, error=%v", watched, err)
	}
	requireRead(t, h.store, "directory/.DS_Store/.DS_Store.notes", "ordinary")

	fixture := t.TempDir()
	for name, contents := range map[string]string{".DS_Store": "ignore me", ".DS_Store.notes": "ordinary", "file.txt": "contents"} {
		if err := os.WriteFile(filepath.Join(fixture, name), []byte(contents), 0600); err != nil {
			t.Fatal(err)
		}
	}
	if err := h.store.Import(filepath.Join(fixture, ".DS_Store"), ""); err == nil {
		t.Fatal("direct import of ignored file did not report being skipped")
	}
	if err := h.store.Import(fixture, ""); err != nil {
		t.Fatal(err)
	}
	if err := h.store.Rename("file.txt", ".DS_Store"); !errors.Is(err, syscall.EROFS) {
		t.Fatalf("rename across ignore boundary: %v", err)
	}
	h.replay()
	requireSettled(t, h.store)
	requireRemote(t, b, ".DS_Store.notes", "ordinary")
	requireRemote(t, b, "file.txt", "contents")
	if _, exists := b.contents(".DS_Store"); exists {
		t.Fatal("folder import uploaded Finder metadata")
	}
}
