package store_test

import (
	"database/sql"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/Sigurd-git/cloudmount/engine/internal/store"
	nfs "github.com/willscott/go-nfs"
)

func TestStoreIdentityLookupDepthBoundary(t *testing.T) {
	h := newStoreHarness(t, newMemoryBackend(false))
	h.offline()
	// Build a valid, enumerated namespace in the actual SQLite database so
	// fixture creation does not depend on the lookup being tested. The final
	// component is a file; all its ancestors are directories.
	db, err := sql.Open("sqlite3", filepath.Join(h.opts.Path, "state.sqlite")+"?_busy_timeout=10000")
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	tx, err := db.Begin()
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	insert, err := tx.Prepare(`INSERT INTO nodes(parent,name,dir,mtime,complete,enumerated) VALUES(?,?,?,1,1,1)`)
	if err != nil {
		t.Fatal(err)
	}
	defer insert.Close()
	const depth = 160
	names := make([]string, depth)
	ids := make([]uint64, depth)
	parent := int64(1)
	for index := range names {
		names[index] = fmt.Sprintf("level-%03d", index+1)
		result, err := insert.Exec(parent, names[index], index != depth-1)
		if err != nil {
			t.Fatal(err)
		}
		parent, err = result.LastInsertId()
		if err != nil {
			t.Fatal(err)
		}
		ids[index] = uint64(parent)
	}
	if err := tx.Commit(); err != nil {
		t.Fatal(err)
	}
	for _, depth := range []int{1, 16, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 64, 127, 128, 129, 160} {
		t.Run(fmt.Sprint(depth), func(t *testing.T) {
			name := strings.Join(names[:depth], "/")
			if current, err := h.store.PathForID(ids[depth-1]); err != nil || current != name {
				t.Fatalf("PathForID at depth %d = %q, %v; want %q", depth, current, err, name)
			}
			if id, err := h.store.NodeID(name); err != nil || id != ids[depth-1] {
				t.Fatalf("NodeID at depth %d = %d, %v; want %d", depth, id, err, ids[depth-1])
			}
			if _, err := h.store.Stat(name); err != nil {
				t.Fatalf("Stat at depth %d: %v", depth, err)
			}
			missing := strings.Join(append(append([]string(nil), names[:depth-1]...), "absent"), "/")
			if _, err := h.store.NodeID(missing); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("missing leaf at depth %d: %v", depth, err)
			}
		})
	}
	if _, err := h.store.NodeID(strings.Join(names, "/") + "/child"); !errors.Is(err, syscall.ENOTDIR) {
		t.Fatalf("deep file used as directory: %v", err)
	}
}

func TestStoreIdentityDirectoryMetadataAfterNamespaceChanges(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("left", "", true)
	b.seed("right", "", true)
	// Match servers which report a directory's content length as -1.
	b.mu.Lock()
	for _, name := range []string{"", "left", "right"} {
		entry := b.entries[name]
		entry.version.Size = -1
		b.entries[name] = entry
	}
	b.mu.Unlock()
	h := newStoreHarness(t, b)
	for _, name := range []string{"left", "right"} {
		if _, err := h.store.ReadDir(name); err != nil {
			t.Fatal(err)
		}
	}
	h.offline()
	fs := cacheNFSFilesystem(t, h.store)
	baseline := time.Unix(100, 0)
	resetParents := func(names ...string) {
		t.Helper()
		for _, name := range names {
			if err := h.store.Chtimes(name, baseline, baseline); err != nil {
				t.Fatal(err)
			}
		}
	}
	checkParent := func(name string, changed bool) time.Time {
		t.Helper()
		info, err := fs.Stat(name)
		if err != nil {
			t.Fatal(err)
		}
		if !info.IsDir() || info.Size() != 0 {
			t.Fatalf("directory %q: mode=%v size=%d", name, info.Mode(), info.Size())
		}
		rawInfo, err := h.store.Stat(name)
		if err != nil {
			t.Fatal(err)
		}
		stat, ok := rawInfo.Sys().(*syscall.Stat_t)
		if !ok || stat.Size != 0 {
			t.Fatalf("directory %q Sys() = %#v; want Stat_t.Size=0", name, rawInfo.Sys())
		}
		attribute := nfs.ToFileAttribute(info, name)
		if attribute.Type != nfs.FileTypeDirectory || attribute.Filesize != 0 || attribute.Used != 0 {
			t.Fatalf("directory %q NFS attributes = %+v", name, attribute)
		}
		if changed && !info.ModTime().After(baseline) {
			t.Fatalf("directory %q mtime did not advance: %v", name, info.ModTime())
		}
		if !changed && !info.ModTime().Equal(baseline) {
			t.Fatalf("unaffected directory %q mtime changed: %v", name, info.ModTime())
		}
		return info.ModTime()
	}
	resetParents("", "left", "right")
	checkParent("", false)
	checkParent("left", false)
	checkParent("right", false)
	file, err := h.store.Create("left/file")
	if err != nil {
		t.Fatal(err)
	}
	if err := file.Close(); err != nil {
		t.Fatal(err)
	}
	checkParent("left", true)
	checkParent("right", false)
	checkParent("", false)
	resetParents("left")
	if err := h.store.MkdirAll("left/child", 0700); err != nil {
		t.Fatal(err)
	}
	checkParent("left", true)
	resetParents("left", "right")
	if err := h.store.Rename("left/file", "right/moved"); err != nil {
		t.Fatal(err)
	}
	leftTime, rightTime := checkParent("left", true), checkParent("right", true)
	if !leftTime.Equal(rightTime) {
		t.Fatalf("cross-parent rename mtimes differ: left=%v right=%v", leftTime, rightTime)
	}
	resetParents("left", "right")
	if err := h.store.Rename("right/moved", "right/renamed"); err != nil {
		t.Fatal(err)
	}
	checkParent("right", true)
	checkParent("left", false)
	resetParents("right")
	if err := h.store.Remove("right/renamed"); err != nil {
		t.Fatal(err)
	}
	checkParent("right", true)
	resetParents("left")
	if err := h.store.Remove("left/child"); err != nil {
		t.Fatal(err)
	}
	checkParent("left", true)
	checkParent("", false)
}

func TestStoreIdentityLookupRenameReplacementAndReopen(t *testing.T) {
	h := newStoreHarness(t, newMemoryBackend(false))
	h.offline()
	if err := h.store.MkdirAll("original/sub", 0700); err != nil {
		t.Fatal(err)
	}
	// Names remain binary identities, including case, Unicode normalization,
	// and characters that must be bound as SQL parameters.
	names := []string{"Case", "case", "é", "e\u0301", "quote'?-\"$"}
	ids := make(map[string]uint64)
	for _, name := range names {
		requireWrite(t, h.store, "original/sub/"+name, name)
		id, err := h.store.NodeID("original/sub/" + name)
		if err != nil {
			t.Fatal(err)
		}
		for other, otherID := range ids {
			if id == otherID {
				t.Fatalf("distinct names %q and %q share identity %d", name, other, id)
			}
		}
		ids[name] = id
	}
	if err := h.store.MkdirAll("destination", 0700); err != nil {
		t.Fatal(err)
	}
	if err := h.store.Rename("original", "destination/moved"); err != nil {
		t.Fatal(err)
	}
	assertIdentities := func() {
		t.Helper()
		for name, id := range ids {
			currentPath := "destination/moved/sub/" + name
			if currentID, err := h.store.NodeID(currentPath); err != nil || currentID != id {
				t.Fatalf("renamed %q identity = %d, %v; want %d", name, currentID, err, id)
			}
			if current, err := h.store.PathForID(id); err != nil || current != currentPath {
				t.Fatalf("renamed ID %d path = %q, %v; want %q", id, current, err, currentPath)
			}
			if _, err := h.store.NodeID("original/sub/" + name); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("old namespace survives rename for %q: %v", name, err)
			}
			requireRead(t, h.store, currentPath, name)
		}
	}
	assertIdentities()
	requireWrite(t, h.store, "replacement", "replacement bytes")
	replacementID, err := h.store.NodeID("replacement")
	if err != nil {
		t.Fatal(err)
	}
	replacedID := ids["Case"]
	if err := h.store.Rename("replacement", "destination/moved/sub/Case"); err != nil {
		t.Fatal(err)
	}
	ids["Case"] = replacementID
	// Replacement changes identity. A deleted handle must not resolve to the
	// live node occupying the same name, even after reopening SQLite.
	for attempt := 0; attempt < 2; attempt++ {
		if _, err := h.store.PathForID(replacedID); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("replaced ID %d resolves after attempt %d: %v", replacedID, attempt, err)
		}
		if id, err := h.store.NodeID("destination/moved/sub/Case"); err != nil || id != replacementID {
			t.Fatalf("replacement identity = %d, %v; want %d", id, err, replacementID)
		}
		if current, err := h.store.PathForID(replacementID); err != nil || current != "destination/moved/sub/Case" {
			t.Fatalf("replacement path = %q, %v", current, err)
		}
		requireRead(t, h.store, "destination/moved/sub/Case", "replacement bytes")
		for _, name := range names[1:] {
			if id, err := h.store.NodeID("destination/moved/sub/" + name); err != nil || id != ids[name] {
				t.Fatalf("sibling %q identity = %d, %v; want %d", name, id, err, ids[name])
			}
			if current, err := h.store.PathForID(ids[name]); err != nil || current != "destination/moved/sub/"+name {
				t.Fatalf("sibling %q path = %q, %v", name, current, err)
			}
		}
		if attempt == 0 {
			h.reopen()
		}
	}
}

func TestStoreIdentityLookupPartialNamespaceErrors(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("known/sub/file", "cached contents", false)
	b.seed("unknown/sub/file", "unseen contents", false)
	h := newStoreHarness(t, b)
	if _, err := h.store.ReadDir("known/sub"); err != nil {
		t.Fatal(err)
	}
	requireRead(t, h.store, "known/sub/file", "cached contents")
	h.offline()
	for attempt := 0; attempt < 2; attempt++ {
		if _, err := h.store.Stat("known/sub/file"); err != nil {
			t.Fatalf("cached leaf in enumerated parent: %v", err)
		}
		if _, err := h.store.Stat("known/sub/missing"); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("missing leaf in enumerated parent: %v", err)
		}
		for _, name := range []string{"known/sub/file/child", "known/sub/file/child/grandchild"} {
			if _, err := h.store.NodeID(name); !errors.Is(err, syscall.ENOTDIR) {
				t.Fatalf("NodeID(%q): %v; want ENOTDIR", name, err)
			}
			if _, err := h.store.Stat(name); !errors.Is(err, syscall.ENOTDIR) {
				t.Fatalf("Stat(%q): %v; want ENOTDIR", name, err)
			}
		}
		for _, name := range []string{"unknown/missing", "unknown/sub/file", "unknown/sub/missing"} {
			if _, err := h.store.Stat(name); !errors.Is(err, store.ErrNeedsNetwork) {
				t.Fatalf("Stat(%q): %v; want network-required for unenumerated parent", name, err)
			}
		}
		if file, err := h.store.Create("unknown/sub/new"); !errors.Is(err, store.ErrNeedsNetwork) {
			if file != nil {
				file.Close()
			}
			t.Fatalf("create in unenumerated parent: %v", err)
		}
		if _, err := h.store.NodeID("unknown/sub/new"); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("failed create fabricated identity: %v", err)
		}
		if attempt == 0 {
			h.reopen()
		}
	}
}
