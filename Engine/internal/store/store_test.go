package store_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	"github.com/Sigurd-git/harborleaf/engine/internal/store"
	"github.com/go-git/go-billy/v5"
)

const testVolume = "00112233-4455-4677-8899-aabbccddeeff"

type memoryEntry struct {
	data    []byte
	version remote.Version
}

type backendCall struct {
	kind, source, destination string
	expected                  *remote.Version
	data                      []byte
}

type uploadGate struct {
	entered chan []byte
	release chan struct{}
	once    sync.Once
}

func (g *uploadGate) unblock() { g.once.Do(func() { close(g.release) }) }

// memoryBackend represents a server, rather than a disposable client session.
// Close therefore leaves its state intact across reconnects and SQLite reopen.
// Every configurable field and recorded call is protected by mu. Versions have
// second-resolution timestamps; weak mode deliberately conceals same-size edits.
type memoryBackend struct {
	mu           sync.Mutex
	entries      map[string]memoryEntry
	online       bool
	weak, noETag bool
	revision     uint64
	calls        []backendCall
	lost         map[string]int
	statNotFound map[string]bool
	gate         *uploadGate
	gatePath     string
	downloadGate *uploadGate
	downloadPath string
	loseConflict bool
	factoryCalls int
}

var _ remote.Backend = (*memoryBackend)(nil)

func newMemoryBackend(weak bool) *memoryBackend {
	b := &memoryBackend{entries: map[string]memoryEntry{}, online: true, weak: weak, lost: map[string]int{}, statNotFound: map[string]bool{}}
	b.entries[""] = memoryEntry{version: remote.Version{Exists: true, IsDir: true, ModTime: time.Unix(1_700_000_000, 0).UnixNano()}}
	return b
}

func (b *memoryBackend) versionLocked(data []byte, directory bool) remote.Version {
	b.revision++
	version := remote.Version{Exists: true, IsDir: directory, Size: int64(len(data)), ModTime: time.Unix(1_700_000_000, 0).UnixNano()}
	if directory {
		version.Size = 0
	}
	if !b.noETag {
		version.ETag = fmt.Sprintf("\"revision-%d\"", b.revision)
		if b.weak {
			version.ETag = "W/\"second-resolution\""
		}
	}
	return version
}

func (b *memoryBackend) seed(name, contents string, directory bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	for parent := path.Dir(name); parent != "." && parent != ""; parent = path.Dir(parent) {
		if _, exists := b.entries[parent]; !exists {
			b.entries[parent] = memoryEntry{version: b.versionLocked(nil, true)}
		}
	}
	data := []byte(contents)
	b.entries[name] = memoryEntry{data: bytes.Clone(data), version: b.versionLocked(data, directory)}
}

func (b *memoryBackend) setOnline(online bool) {
	b.mu.Lock()
	b.online = online
	b.mu.Unlock()
}

func (b *memoryBackend) factory(ctx context.Context) (remote.Backend, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.factoryCalls++
	if err := b.availableLocked(ctx); err != nil {
		return nil, err
	}
	return b, nil
}

func (b *memoryBackend) availableLocked(ctx context.Context) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if !b.online {
		return remote.ErrOffline
	}
	return nil
}

func (b *memoryBackend) List(ctx context.Context, directory string) ([]remote.Entry, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if err := b.availableLocked(ctx); err != nil {
		return nil, err
	}
	if key := "list:" + directory; b.lost[key] > 0 {
		b.lost[key]--
		return nil, errors.New("temporary directory listing failure")
	}
	entry, exists := b.entries[directory]
	if !exists {
		return nil, remote.ErrNotFound
	}
	if !entry.version.IsDir {
		return nil, remote.ErrUnsupported
	}
	var entries []remote.Entry
	for name, entry := range b.entries {
		parent := path.Dir(name)
		if parent == "." {
			parent = ""
		}
		if name != directory && parent == directory {
			entries = append(entries, remote.Entry{Path: name, Version: entry.version})
		}
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Path < entries[j].Path })
	return entries, nil
}

func (b *memoryBackend) Stat(ctx context.Context, name string) (remote.Version, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if err := b.availableLocked(ctx); err != nil {
		return remote.Version{}, err
	}
	entry, exists := b.entries[name]
	if !exists || b.statNotFound[name] {
		return remote.Version{}, remote.ErrNotFound
	}
	return entry.version, nil
}

func (b *memoryBackend) Open(ctx context.Context, name string, offset, length int64) (io.ReadCloser, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if err := b.availableLocked(ctx); err != nil {
		return nil, err
	}
	entry, exists := b.entries[name]
	if !exists {
		return nil, remote.ErrNotFound
	}
	if entry.version.IsDir || offset < 0 || offset > int64(len(entry.data)) {
		return nil, remote.ErrUnsupported
	}
	end := int64(len(entry.data))
	if length >= 0 {
		end = min(end, offset+length)
	}
	data := bytes.Clone(entry.data[offset:end])
	if b.downloadGate != nil && b.downloadPath == name {
		gate := b.downloadGate
		b.downloadGate = nil
		return &gatedDownload{reader: bytes.NewReader(data), gate: gate, cutoff: len(data) / 2, ctx: ctx}, nil
	}
	return io.NopCloser(bytes.NewReader(data)), nil
}

func (b *memoryBackend) recordLocked(kind, source, destination string, expected *remote.Version, data []byte) {
	call := backendCall{kind: kind, source: source, destination: destination, data: bytes.Clone(data)}
	if expected != nil {
		copy := *expected
		call.expected = &copy
	}
	b.calls = append(b.calls, call)
}

func (b *memoryBackend) checkLocked(name string, expected *remote.Version) error {
	if expected == nil {
		return nil
	}
	entry, exists := b.entries[name]
	if exists != expected.Exists {
		return remote.ErrConflict
	}
	if !exists {
		return nil
	}
	if !b.weak && !b.noETag {
		if entry.version.ETag != expected.ETag {
			return remote.ErrConflict
		}
	} else if entry.version.Size != expected.Size || entry.version.ModTime != expected.ModTime || entry.version.IsDir != expected.IsDir {
		return remote.ErrConflict
	}
	return nil
}

func (b *memoryBackend) loseResponseLocked(kind, name string) bool {
	key := kind + ":" + name
	if kind == "put" && b.loseConflict && strings.Contains(name, "Harborleaf 冲突") {
		b.loseConflict = false
		b.online = false
		return true
	}
	if b.lost[key] > 0 {
		b.lost[key]--
		b.online = false
		return true
	}
	return false
}

func (b *memoryBackend) Put(ctx context.Context, name string, reader io.Reader, size int64, expected *remote.Version) (remote.Version, error) {
	data, err := io.ReadAll(reader)
	if err != nil {
		return remote.Version{}, err
	}
	if int64(len(data)) != size {
		return remote.Version{}, io.ErrUnexpectedEOF
	}
	b.mu.Lock()
	if err := b.availableLocked(ctx); err != nil {
		b.mu.Unlock()
		return remote.Version{}, err
	}
	b.recordLocked("put", name, "", expected, data)
	gate := b.gate
	if gate != nil && b.gatePath == name {
		b.gate = nil // block exactly one immutable upload snapshot
	} else {
		gate = nil
	}
	b.mu.Unlock()
	if gate != nil {
		gate.entered <- bytes.Clone(data)
		select {
		case <-gate.release:
		case <-ctx.Done():
			return remote.Version{}, ctx.Err()
		}
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if err := b.availableLocked(ctx); err != nil {
		return remote.Version{}, err
	}
	if err := b.checkLocked(name, expected); err != nil {
		return remote.Version{}, err
	}
	parent := path.Dir(name)
	if parent == "." {
		parent = ""
	}
	if entry, exists := b.entries[parent]; !exists || !entry.version.IsDir {
		return remote.Version{}, remote.ErrNotFound
	}
	version := b.versionLocked(data, false)
	b.entries[name] = memoryEntry{data: bytes.Clone(data), version: version}
	if b.loseResponseLocked("put", name) {
		return remote.Version{}, remote.ErrOffline // mutation already committed
	}
	return version, nil
}

func (b *memoryBackend) Mkdir(ctx context.Context, name string) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	if err := b.availableLocked(ctx); err != nil {
		return err
	}
	b.recordLocked("mkdir", name, "", nil, nil)
	if entry, exists := b.entries[name]; exists {
		if entry.version.IsDir {
			return nil
		}
		return remote.ErrConflict
	}
	parent := path.Dir(name)
	if parent == "." {
		parent = ""
	}
	if entry, exists := b.entries[parent]; !exists || !entry.version.IsDir {
		return remote.ErrNotFound
	}
	b.entries[name] = memoryEntry{version: b.versionLocked(nil, true)}
	if b.loseResponseLocked("mkdir", name) {
		return remote.ErrOffline
	}
	return nil
}

func (b *memoryBackend) Move(ctx context.Context, source, destination string, expected *remote.Version) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	if err := b.availableLocked(ctx); err != nil {
		return err
	}
	b.recordLocked("move", source, destination, expected, nil)
	if _, exists := b.entries[destination]; exists {
		return remote.ErrConflict
	}
	if _, exists := b.entries[source]; !exists {
		return remote.ErrNotFound
	}
	if err := b.checkLocked(source, expected); err != nil {
		return err
	}
	for name, entry := range b.entries {
		if name == source || strings.HasPrefix(name, source+"/") {
			delete(b.entries, name)
			b.entries[destination+strings.TrimPrefix(name, source)] = entry
		}
	}
	if b.loseResponseLocked("move", source) {
		return remote.ErrOffline
	}
	return nil
}

func (b *memoryBackend) Delete(ctx context.Context, name string, expected *remote.Version) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	if err := b.availableLocked(ctx); err != nil {
		return err
	}
	b.recordLocked("delete", name, "", expected, nil)
	if _, exists := b.entries[name]; !exists {
		return remote.ErrNotFound
	}
	if err := b.checkLocked(name, expected); err != nil {
		return err
	}
	for child := range b.entries {
		if strings.HasPrefix(child, name+"/") {
			return remote.ErrConflict // non-recursive delete must protect additions
		}
	}
	delete(b.entries, name)
	if b.loseResponseLocked("delete", name) {
		return remote.ErrOffline
	}
	return nil
}

func (b *memoryBackend) Conditional() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return !b.weak && !b.noETag
}

func (*memoryBackend) Close() error { return nil }

func (b *memoryBackend) contents(name string) (string, bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	entry, exists := b.entries[name]
	return string(entry.data), exists
}

func (b *memoryBackend) mutations() []backendCall {
	b.mu.Lock()
	defer b.mu.Unlock()
	return append([]backendCall(nil), b.calls...)
}

func (b *memoryBackend) conflictPaths() []string {
	b.mu.Lock()
	defer b.mu.Unlock()
	var names []string
	for name := range b.entries {
		if strings.Contains(name, "Harborleaf 冲突") {
			names = append(names, name)
		}
	}
	sort.Strings(names)
	return names
}

type storeHarness struct {
	t       *testing.T
	backend *memoryBackend
	opts    store.Options
	store   *store.Store
}

func newStoreHarness(t *testing.T, backend *memoryBackend) *storeHarness {
	t.Helper()
	h := &storeHarness{t: t, backend: backend, opts: store.Options{Path: t.TempDir(), Volume: testVolume, Identity: "memory-server:/root", CacheBytes: 64 << 20, MinFreeBytes: 1, DirectoryTTL: time.Hour, Transfers: 1}}
	h.open()
	t.Cleanup(func() {
		if h.store != nil {
			if err := h.store.Close(); err != nil {
				t.Errorf("Close: %v", err)
			}
		}
	})
	// Initial enumeration is synchronous; pausing before Start prevents a
	// background upload from racing fixture preparation.
	if err := h.store.Pause(true); err != nil {
		t.Fatal(err)
	}
	if err := h.store.Start(backend.factory); err != nil {
		t.Fatal(err)
	}
	return h
}

func (h *storeHarness) open() {
	h.t.Helper()
	var err error
	h.store, err = store.Open(h.opts)
	if err != nil {
		h.t.Fatal(err)
	}
}

func (h *storeHarness) reopen() {
	h.t.Helper()
	if err := h.store.Close(); err != nil {
		h.t.Fatal(err)
	}
	h.store = nil
	h.open()
	if err := h.store.Start(h.backend.factory); err != nil {
		h.t.Fatal(err)
	}
	h.backend.mu.Lock()
	available := h.backend.online
	h.backend.mu.Unlock()
	if available {
		// Restart mounts the local namespace before the asynchronous network
		// worker connects. Tests which next exercise remote refresh wait for it.
		waitStatus(h.t, h.store, "online reconnect after reopen", func(status store.Status) bool { return status.Online })
	}
}

func requireRead(t *testing.T, fs billy.Filesystem, name, expected string) {
	t.Helper()
	opened, err := fs.Open(name)
	if err != nil {
		t.Fatalf("Open(%q): %v", name, err)
	}
	data, readErr := io.ReadAll(opened)
	closeErr := opened.Close()
	if readErr != nil || closeErr != nil || string(data) != expected {
		t.Fatalf("Read(%q) = %q, read=%v close=%v; want %q", name, data, readErr, closeErr, expected)
	}
}

func requireWrite(t *testing.T, fs billy.Filesystem, name, contents string) {
	t.Helper()
	opened, err := fs.OpenFile(name, os.O_RDWR|os.O_CREATE|os.O_TRUNC, 0600)
	if err != nil {
		t.Fatalf("OpenFile(%q): %v", name, err)
	}
	count, writeErr := opened.Write([]byte(contents))
	closeErr := opened.Close()
	if writeErr != nil || closeErr != nil || count != len(contents) {
		t.Fatalf("Write(%q) = %d, write=%v close=%v", name, count, writeErr, closeErr)
	}
}

func requireStatus(t *testing.T, s *store.Store) store.Status {
	t.Helper()
	status, err := s.Status()
	if err != nil {
		t.Fatal(err)
	}
	for _, operation := range status.Transfers {
		// Download display IDs are strings; mutation IDs reach Swift's UUID
		// validation when the user resolves a conflict.
		if operation.Kind != "download" && !canonicalOperationID(operation.ID) {
			t.Fatalf("operation ID is not a canonical version-4 UUID: %+v", operation)
		}
	}
	return status
}

func waitStatus(t *testing.T, s *store.Store, description string, predicate func(store.Status) bool) store.Status {
	t.Helper()
	deadline := time.NewTimer(8 * time.Second)
	defer deadline.Stop()
	ticker := time.NewTicker(10 * time.Millisecond)
	defer ticker.Stop()
	for {
		status := requireStatus(t, s)
		if predicate(status) {
			return status
		}
		select {
		case <-deadline.C:
			t.Fatalf("timeout waiting for %s: %+v", description, status)
		case <-ticker.C:
		}
	}
}

func (h *storeHarness) offline() {
	h.t.Helper()
	h.backend.setOnline(false)
	// A synchronous failed refresh informs Store that cached operations must
	// use the offline path; Pause keeps the queue deterministic throughout.
	if err := h.store.Sync(""); !errors.Is(err, remote.ErrOffline) {
		h.t.Fatalf("offline refresh: %v", err)
	}
	if requireStatus(h.t, h.store).Online {
		h.t.Fatal("Store still reports online after ErrOffline")
	}
}

func (h *storeHarness) replay() {
	h.t.Helper()
	h.backend.setOnline(true)
	if err := h.store.Pause(false); err != nil {
		h.t.Fatal(err)
	}
	if err := h.store.Retry(); err != nil {
		h.t.Fatal(err)
	}
}

func requireSettled(t *testing.T, s *store.Store) store.Status {
	t.Helper()
	return waitStatus(t, s, "queue settlement", func(status store.Status) bool { return status.Online && status.Queued == 0 && status.Uploading == 0 })
}

func digest(contents string) string {
	hash := sha256.Sum256([]byte(contents))
	return hex.EncodeToString(hash[:])
}

func requireRemote(t *testing.T, backend *memoryBackend, name, expected string) {
	t.Helper()
	contents, exists := backend.contents(name)
	if !exists || contents != expected {
		t.Fatalf("remote %q = %q, exists=%v; want %q", name, contents, exists, expected)
	}
}

func TestStoreOfflineNamespaceAndUnknownDirectories(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("known/cached.txt", "cached", false)
	b.seed("known/delete.txt", "delete", false)
	b.seed("cold.txt", "not downloaded", false)
	b.seed("unknown/hidden.txt", "hidden", false)
	h := newStoreHarness(t, b)
	if _, err := h.store.ReadDir("known"); err != nil {
		t.Fatal(err)
	}
	requireRead(t, h.store, "known/cached.txt", "cached")
	h.offline()
	requireRead(t, h.store, "known/cached.txt", "cached")
	requireWrite(t, h.store, "known/cached.txt", "local cached edit")
	if err := h.store.MkdirAll("local/sub", 0700); err != nil {
		t.Fatal(err)
	}
	requireWrite(t, h.store, "local/sub/new.txt", "offline creation")
	id, err := h.store.NodeID("local/sub/new.txt")
	if err != nil {
		t.Fatal(err)
	}
	if err := h.store.Rename("local", "moved"); err != nil {
		t.Fatal(err)
	}
	if current, err := h.store.NodeID("moved/sub/new.txt"); err != nil || current != id {
		t.Fatalf("offline directory rename lost ID: %d -> %d, %v", id, current, err)
	}
	if err := h.store.Remove("known/delete.txt"); err != nil {
		t.Fatal(err)
	}
	if _, err := h.store.Stat("known/delete.txt"); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("offline deletion not visible: %v", err)
	}
	for _, name := range []string{"unknown", "unknown/missing"} {
		if entries, err := h.store.ReadDir(name); !errors.Is(err, store.ErrNeedsNetwork) {
			t.Fatalf("unknown directory %q fabricated entries %v: %v", name, entries, err)
		}
	}
	opened, err := h.store.Open("cold.txt")
	if err != nil {
		t.Fatal(err)
	}
	_, err = io.ReadAll(opened)
	opened.Close()
	if !errors.Is(err, store.ErrNeedsNetwork) {
		t.Fatalf("uncached offline read: %v", err)
	}
	if opened, err := h.store.OpenFile("cold.txt", os.O_RDWR, 0600); !errors.Is(err, store.ErrNeedsNetwork) {
		if opened != nil {
			opened.Close()
		}
		t.Fatalf("uncached offline edit: %v", err)
	}
	if created, err := h.store.Create("unknown/new.txt"); !errors.Is(err, store.ErrNeedsNetwork) {
		if created != nil {
			created.Close()
		}
		t.Fatalf("created inside unknown offline directory: %v", err)
	}
	h.reopen()
	status := requireStatus(t, h.store)
	if !status.Initialized || status.Online || !status.Paused {
		t.Fatalf("offline reopen lost state: %+v", status)
	}
	requireRead(t, h.store, "known/cached.txt", "local cached edit")
	requireRead(t, h.store, "moved/sub/new.txt", "offline creation")
}

func TestStoreDirectoryTTLAndRemoteAdditions(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("directory/original.txt", "old", false)
	b.seed("unknown/hidden.txt", "hidden", false)
	h := newStoreHarness(t, b)
	if _, err := h.store.ReadDir("directory"); err != nil {
		t.Fatal(err)
	}
	// A nanosecond TTL expires deterministically; no long timing assumption.
	h.opts.DirectoryTTL = time.Nanosecond
	b.setOnline(false)
	h.reopen()
	entries, err := h.store.ReadDir("directory")
	if err != nil || len(entries) != 1 || entries[0].Name() != "original.txt" {
		t.Fatalf("expired but known offline listing: %v, %v", entries, err)
	}
	if entries, err := h.store.ReadDir("unknown"); !errors.Is(err, store.ErrNeedsNetwork) {
		t.Fatalf("expired unknown directory fabricated empty listing: %v, %v", entries, err)
	}
	b.seed("directory/新文件.txt", "new", false)
	b.setOnline(true)
	h.reopen()
	if err := h.store.Sync("directory"); err != nil {
		t.Fatal(err)
	}
	entries, err = h.store.ReadDir("directory")
	if err != nil || len(entries) != 2 {
		t.Fatalf("refresh missed remote addition: %v, %v", entries, err)
	}
	requireRead(t, h.store, "directory/新文件.txt", "new")
}

func TestStoreParentUnpinKeepsChildPinAndEvictionProtection(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("parent/child.txt", "child", false)
	b.seed("parent/sibling.txt", "sibling", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "parent/child.txt", "child")
	requireRead(t, h.store, "parent/sibling.txt", "sibling")
	for _, name := range []string{"parent", "parent/child.txt"} {
		if err := h.store.Pin(name); err != nil {
			t.Fatal(err)
		}
	}
	if err := h.store.Unpin("parent"); err != nil {
		t.Fatal(err)
	}
	status := requireStatus(t, h.store)
	if status.PinTotal != 1 || status.PinReady != 1 || status.Badges["parent/child.txt"] != "ready" {
		t.Fatalf("child pin lost after parent unpin: %+v", status)
	}
	if err := h.store.Evict("parent/child.txt"); err == nil {
		t.Fatal("evicted independently pinned child")
	}
	if err := h.store.Evict("parent"); err != nil {
		t.Fatalf("recursive eviction failed to release the unpinned sibling: %v", err)
	}
	if status := requireStatus(t, h.store); !status.Cached["parent/child.txt"] || status.Cached["parent/sibling.txt"] {
		t.Fatalf("recursive eviction did not preserve the pinned child and release the sibling: %v", status.Cached)
	}
	result, err := h.store.EvictWithResult("parent")
	if !errors.Is(err, store.ErrEvictPinnedChildren) || result.Released != 0 || result.Pinned != 1 {
		t.Fatalf("repeating directory eviction should only report the remaining explicit pin: %+v, %v", result, err)
	}
	if err := h.store.Evict("parent/sibling.txt"); err != nil {
		t.Fatalf("repeating eviction on the released sibling: %v", err)
	}
	h.offline()
	h.reopen()
	requireRead(t, h.store, "parent/child.txt", "child")
	if status := requireStatus(t, h.store); status.PinTotal != 1 || status.PinReady != 1 {
		t.Fatalf("child pin not persistent: %+v", status)
	}
	requireWrite(t, h.store, "dirty.txt", "journal-only edit")
	if err := h.store.Evict("dirty.txt"); err == nil {
		t.Fatal("evicted dirty content")
	}
	requireRead(t, h.store, "dirty.txt", "journal-only edit")
}

func TestStoreSelectiveUnpinKeepsExplicitChildAndSkipsExcludedDownloads(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("subset/skip.txt", "release my cached bytes", false)
	b.seed("subset/explicit.txt", "keep through its own rule", false)
	b.seed("other.txt", "keep through the root rule", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "subset/skip.txt", "release my cached bytes")
	requireRead(t, h.store, "other.txt", "keep through the root rule")
	for _, name := range []string{"", "subset/explicit.txt"} {
		if err := h.store.Pin(name); err != nil {
			t.Fatal(err)
		}
	}
	event := h.store.StatusEvents()
	if err := h.store.Unpin("subset"); err != nil {
		t.Fatal(err)
	}
	select {
	case <-event:
	default:
		t.Fatal("inherited unpin did not notify watchers")
	}
	if err := h.store.Evict("subset/skip.txt"); err != nil {
		t.Fatalf("excluded file could not be released: %v", err)
	}
	for _, name := range []string{"other.txt", "subset/explicit.txt"} {
		if err := h.store.Evict(name); err == nil {
			t.Fatalf("unpin removed protection for %s", name)
		}
	}
	h.offline()
	h.reopen()
	want := map[string]string{"": "ready", "subset": "online", "subset/skip.txt": "online", "subset/explicit.txt": "downloading", "other.txt": "ready"}
	paths := []string{"", "subset", "subset/skip.txt", "subset/explicit.txt", "other.txt"}
	full := requireStatus(t, h.store)
	watched, err := h.store.WatchedStatus(paths)
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range paths {
		if full.Badges[name] != want[name] || watched.Badges[name] != want[name] {
			t.Fatalf("badge for %q after reopen = %q (watched %q), want %q", name, full.Badges[name], watched.Badges[name], want[name])
		}
	}
	if full.PinTotal != 3 || full.PinReady != 2 || len(full.MissingPins) != 1 || full.MissingPins[0] != "subset/explicit.txt" {
		t.Fatalf("incorrect offline counts after exclusion: total=%d ready=%d missing=%q", full.PinTotal, full.PinReady, full.MissingPins)
	}
	b.setOnline(true)
	counted := &cacheCountingBackend{memoryBackend: b}
	restartWithCacheBackend(t, h, counted)
	h.replay()
	waitStatus(t, h.store, "standalone pin within an excluded subtree", func(s store.Status) bool {
		return s.PinReady == 3 && s.Badges["subset/explicit.txt"] == "ready"
	})
	_, opens := counted.counts()
	if len(opens) != 1 || opens[0].name != "subset/explicit.txt" {
		t.Fatalf("pin pass downloaded outside the active rules: %+v", opens)
	}
	if err := h.store.Pin("subset"); err != nil {
		t.Fatal(err)
	}
	waitStatus(t, h.store, "explicitly retained subtree again", func(s store.Status) bool {
		return s.PinReady == 5 && s.Badges["subset/skip.txt"] == "ready"
	})
}

func TestStoreSelectiveUnpinSurvivesAtomicReplacementAndMove(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("file.txt", "original", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "file.txt", "original")
	if err := h.store.Pin(""); err != nil {
		t.Fatal(err)
	}
	if err := h.store.Unpin("file.txt"); err != nil {
		t.Fatal(err)
	}
	h.offline()
	requireWrite(t, h.store, ".replacement", "edited")
	if err := h.store.Pin(".replacement"); err != nil {
		t.Fatal(err)
	}
	if err := h.store.Rename(".replacement", "file.txt"); err != nil {
		t.Fatal(err)
	}
	if err := h.store.Rename("file.txt", "moved.txt"); err != nil {
		t.Fatal(err)
	}
	h.reopen()
	requireRead(t, h.store, "moved.txt", "edited")
	status := requireStatus(t, h.store)
	if status.PinTotal != 1 || status.PinReady != 1 || status.Badges["moved.txt"] != "pending" {
		t.Fatalf("replacement did not preserve exclusion and local edit: %+v", status)
	}
	if err := h.store.Evict("moved.txt"); err == nil {
		t.Fatal("offline exclusion permitted eviction of unsynced edits")
	}
	if err := h.store.Pin("moved.txt"); err != nil {
		t.Fatal(err)
	}
	if status := requireStatus(t, h.store); status.PinTotal != 2 || status.PinReady != 2 {
		t.Fatalf("re-pin did not replace the persisted exclusion: %+v", status)
	}
}

func TestStoreCoalescedReplacementInheritsRemoteBaseline(t *testing.T) {
	b := newMemoryBackend(true)
	b.seed("document.txt", "baseline", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "document.txt", "baseline")
	oldID, err := h.store.NodeID("document.txt")
	if err != nil {
		t.Fatal(err)
	}
	baseline, err := b.Stat(context.Background(), "document.txt")
	if err != nil {
		t.Fatal(err)
	}
	baseline.Hash = digest("baseline")
	h.offline()
	requireWrite(t, h.store, "document.txt", "first local edit")
	requireWrite(t, h.store, "document.txt", "second local edit")
	if status := requireStatus(t, h.store); len(status.Transfers) != 1 {
		t.Fatalf("successive edits were not coalesced: %+v", status.Transfers)
	}
	requireWrite(t, h.store, ".replacement.tmp", "temporary draft")
	requireWrite(t, h.store, ".replacement.tmp", "final replacement")
	newID, err := h.store.NodeID(".replacement.tmp")
	if err != nil {
		t.Fatal(err)
	}
	if err := h.store.Rename(".replacement.tmp", "document.txt"); err != nil {
		t.Fatal(err)
	}
	if current, err := h.store.NodeID("document.txt"); err != nil || current != newID || current == oldID {
		t.Fatalf("replacement namespace identity: old=%d new=%d current=%d err=%v", oldID, newID, current, err)
	}
	if _, err := h.store.PathForID(oldID); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("replaced node ID still resolves: %v", err)
	}
	status := requireStatus(t, h.store)
	if len(status.Transfers) != 1 || status.Transfers[0].Path != "document.txt" || status.Transfers[0].Base != baseline {
		t.Fatalf("replacement did not inherit remote baseline/hash: %+v; want %+v", status.Transfers, baseline)
	}
	h.reopen()
	if status := requireStatus(t, h.store); len(status.Transfers) != 1 || status.Transfers[0].Base != baseline {
		t.Fatalf("coalesced baseline lost across restart: %+v", status.Transfers)
	}
	h.replay()
	status = requireSettled(t, h.store)
	if status.Conflicts != 0 {
		t.Fatalf("replacement caused a spurious conflict: %+v", status)
	}
	requireRemote(t, b, "document.txt", "final replacement")
	calls := b.mutations()
	if len(calls) != 1 || calls[0].kind != "put" || calls[0].source != "document.txt" || calls[0].expected == nil || *calls[0].expected != baseline {
		t.Fatalf("replacement replay duplicated work or discarded baseline: %+v", calls)
	}
}

func TestStoreWeakMetadataDetectsSameSizeSameSecondConflict(t *testing.T) {
	for _, noETag := range []bool{false, true} {
		t.Run(fmt.Sprintf("empty-etag=%v", noETag), func(t *testing.T) {
			b := newMemoryBackend(true)
			b.noETag = noETag
			b.seed("file.txt", "base", false)
			h := newStoreHarness(t, b)
			requireRead(t, h.store, "file.txt", "base")
			before, err := b.Stat(context.Background(), "file.txt")
			if err != nil {
				t.Fatal(err)
			}
			h.offline()
			requireWrite(t, h.store, "file.txt", "mine")
			if status := requireStatus(t, h.store); len(status.Transfers) != 1 || status.Transfers[0].Base.Hash != digest("base") {
				t.Fatalf("small-file baseline hash missing: %+v", status.Transfers)
			}
			b.seed("file.txt", "else", false)
			b.setOnline(true)
			after, err := b.Stat(context.Background(), "file.txt")
			if err != nil || before != after {
				t.Fatalf("fixture failed to hide same-size/same-second edit: before=%+v after=%+v err=%v", before, after, err)
			}
			h.replay()
			status := waitStatus(t, h.store, "weak metadata conflict", func(status store.Status) bool {
				return status.Conflicts == 1 && status.Queued == 0 && status.Uploading == 0
			})
			copies := b.conflictPaths()
			if len(copies) != 1 {
				t.Fatalf("expected one preserved conflict copy: %v, %+v", copies, status)
			}
			requireRemote(t, b, "file.txt", "else")
			requireRemote(t, b, copies[0], "mine")
			requireRead(t, h.store, "file.txt", "else")
			requireRead(t, h.store, copies[0], "mine")
			if err := h.store.Evict(copies[0]); err == nil {
				t.Fatal("evicted conflict copy")
			}
		})
	}
}

func TestStoreLostUploadResponseVerifiesInsteadOfDuplicating(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("file.txt", "base", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "file.txt", "base")
	requireWrite(t, h.store, "file.txt", "mine")
	b.mu.Lock()
	b.lost["put:file.txt"] = 1
	b.mu.Unlock()
	h.replay()
	waitStatus(t, h.store, "lost response verification state", func(status store.Status) bool {
		return !status.Online && status.Uploading == 0 && len(status.Transfers) == 1 && status.Transfers[0].State == "verify"
	})
	requireRemote(t, b, "file.txt", "mine")
	h.reopen()
	requireRead(t, h.store, "file.txt", "mine")
	h.replay()
	status := requireSettled(t, h.store)
	if status.Conflicts != 0 || len(b.conflictPaths()) != 0 || len(b.mutations()) != 1 {
		t.Fatalf("committed upload replayed or conflicted after response loss: %+v calls=%+v", status, b.mutations())
	}
}

func TestStoreLostConflictCopyResponseDoesNotCreateAnotherCopy(t *testing.T) {
	b := newMemoryBackend(true)
	b.seed("file.txt", "base", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "file.txt", "base")
	h.offline()
	requireWrite(t, h.store, "file.txt", "mine")
	b.seed("file.txt", "else", false)
	b.mu.Lock()
	b.loseConflict = true
	b.mu.Unlock()
	h.replay()
	status := waitStatus(t, h.store, "lost conflict-copy response", func(status store.Status) bool {
		if status.Online || status.Uploading != 0 || status.Conflicts != 1 {
			return false
		}
		for _, operation := range status.Transfers {
			if strings.Contains(operation.Path, "Harborleaf 冲突") && operation.State == "verify" {
				return true
			}
		}
		return false
	})
	copies := b.conflictPaths()
	if len(copies) != 1 {
		t.Fatalf("first conflict copy missing: %v, %+v", copies, status)
	}
	h.reopen()
	if err := h.store.Evict(copies[0]); err == nil {
		t.Fatal("lost-response conflict content became evictable after reopen")
	}
	h.replay()
	status = requireSettled(t, h.store)
	if status.Conflicts != 1 || len(b.conflictPaths()) != 1 || len(b.mutations()) != 1 {
		t.Fatalf("conflict copy duplicated after response loss/restart: %+v copies=%v calls=%+v", status, b.conflictPaths(), b.mutations())
	}
	requireRemote(t, b, "file.txt", "else")
	requireRemote(t, b, copies[0], "mine")
	requireRead(t, h.store, copies[0], "mine")
}

func TestStoreRemoteDeletionAndDirectoryAdditionPreserveBothSides(t *testing.T) {
	t.Run("stat-not-found", func(t *testing.T) {
		b := newMemoryBackend(false)
		b.seed("file.txt", "base", false)
		h := newStoreHarness(t, b)
		requireRead(t, h.store, "file.txt", "base")
		h.offline()
		requireWrite(t, h.store, "file.txt", "mine")
		b.mu.Lock()
		delete(b.entries, "file.txt")
		b.statNotFound["file.txt"] = true
		b.mu.Unlock()
		h.replay()
		waitStatus(t, h.store, "remote deletion conflict", func(status store.Status) bool {
			return status.Conflicts == 1 && status.Queued == 0 && status.Uploading == 0
		})
		if _, exists := b.contents("file.txt"); exists {
			t.Fatal("recreated a remotely deleted original without approval")
		}
		copies := b.conflictPaths()
		if len(copies) != 1 {
			t.Fatalf("local edit not preserved after remote deletion: %v", copies)
		}
		requireRead(t, h.store, copies[0], "mine")
		if _, err := h.store.Stat("file.txt"); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("remotely deleted original still present locally: %v", err)
		}
	})
	t.Run("remote-directory-addition", func(t *testing.T) {
		b := newMemoryBackend(false)
		b.seed("directory", "", true)
		h := newStoreHarness(t, b)
		if _, err := h.store.ReadDir("directory"); err != nil {
			t.Fatal(err)
		}
		h.offline()
		if err := h.store.Remove("directory"); err != nil {
			t.Fatal(err)
		}
		b.seed("directory/remote-new.txt", "keep remote addition", false)
		h.replay()
		waitStatus(t, h.store, "non-recursive directory delete conflict", func(status store.Status) bool {
			return status.Conflicts == 1 && status.Queued == 0 && status.Uploading == 0
		})
		requireRemote(t, b, "directory/remote-new.txt", "keep remote addition")
		entries, err := h.store.ReadDir("directory")
		if err != nil || len(entries) != 1 || entries[0].Name() != "remote-new.txt" {
			t.Fatalf("conflicted directory was not restored/refreshed: %v, %v", entries, err)
		}
	})
}

func TestStoreIdentityChangeBlocksReplay(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("file.txt", "base", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "file.txt", "base")
	h.offline()
	requireWrite(t, h.store, "file.txt", "mine")
	if err := h.store.Pause(false); err != nil {
		t.Fatal(err)
	}
	volume := h.store.VolumeID()
	// Stop the old identity's worker while its server is still offline, before
	// exposing the online replacement target to the newly opened store.
	if err := h.store.Close(); err != nil {
		t.Fatal(err)
	}
	h.store = nil
	b.mu.Lock()
	factoryCalls := b.factoryCalls
	b.mu.Unlock()
	h.opts.Identity = "different-server:/other-root"
	b.setOnline(true)
	h.open()
	if err := h.store.Start(b.factory); err != nil {
		t.Fatal(err)
	}
	status := requireStatus(t, h.store)
	if !status.IdentityBlocked || status.Online || status.Queued != 1 || h.store.VolumeID() != volume {
		t.Fatalf("changed identity not blocked with queue retained: %+v", status)
	}
	if err := h.store.Pause(false); !errors.Is(err, store.ErrIdentity) {
		t.Fatalf("changed identity resume must report the remaining block: %v", err)
	}
	if err := h.store.Retry(); err != nil {
		t.Fatal(err)
	}
	// Observe multiple dispatch ticks for this negative assertion. Positive
	// async conditions elsewhere use waitStatus rather than fixed sleeps.
	timer := time.NewTimer(450 * time.Millisecond)
	<-timer.C
	b.mu.Lock()
	currentFactoryCalls := b.factoryCalls
	b.mu.Unlock()
	if currentFactoryCalls != factoryCalls || len(b.mutations()) != 0 {
		t.Fatalf("blocked identity contacted/replayed onto new server: factory %d -> %d calls=%+v", factoryCalls, currentFactoryCalls, b.mutations())
	}
	requireRead(t, h.store, "file.txt", "mine")
	if opened, err := h.store.Create("blocked.txt"); !errors.Is(err, store.ErrIdentity) {
		if opened != nil {
			opened.Close()
		}
		t.Fatalf("identity-blocked edit accepted: %v", err)
	}
	h.opts.Identity = "memory-server:/root"
	h.reopen()
	h.replay()
	if status := requireSettled(t, h.store); status.IdentityBlocked || status.Conflicts != 0 {
		t.Fatalf("original identity did not resume safely: %+v", status)
	}
	requireRemote(t, b, "file.txt", "mine")
}

func TestStoreOfflineNewDirectoryRenameReplaysDescendants(t *testing.T) {
	for _, names := range [][2]string{{"local", "moved"}, {"本地目录", "新位置"}} {
		t.Run(names[0], func(t *testing.T) {
			b := newMemoryBackend(false)
			h := newStoreHarness(t, b)
			h.offline()
			if err := h.store.MkdirAll(names[0]+"/sub", 0700); err != nil {
				t.Fatal(err)
			}
			requireWrite(t, h.store, names[0]+"/sub/文件.txt", "offline descendant")
			id, err := h.store.NodeID(names[0] + "/sub/文件.txt")
			if err != nil {
				t.Fatal(err)
			}
			if err := h.store.Rename(names[0], names[1]); err != nil {
				t.Fatal(err)
			}
			status := requireStatus(t, h.store)
			var parentOperation string
			for _, operation := range status.Transfers {
				if operation.Kind == "mkdir" && operation.Path == names[1] {
					parentOperation = operation.ID
				}
			}
			if parentOperation == "" {
				t.Fatalf("renamed parent has no queued mkdir: %+v", status.Transfers)
			}
			for _, operation := range status.Transfers {
				if operation.Path == names[0] || strings.HasPrefix(operation.Path, names[0]+"/") {
					t.Fatalf("queued descendant still targets pre-rename namespace: %+v", operation)
				}
				if strings.HasPrefix(operation.Path, names[1]+"/") {
					var dependencies []string
					if err := json.Unmarshal([]byte(operation.Depends), &dependencies); err != nil {
						t.Fatal(err)
					}
					found := false
					for _, id := range dependencies {
						found = found || id == parentOperation
					}
					if !found {
						t.Fatalf("descendant can dispatch before new parent exists: %+v, parent=%s", operation, parentOperation)
					}
				}
			}
			h.replay()
			if status := requireSettled(t, h.store); status.Conflicts != 0 {
				t.Fatalf("offline namespace replay conflicted: %+v", status)
			}
			requireRemote(t, b, names[1]+"/sub/文件.txt", "offline descendant")
			if current, err := h.store.NodeID(names[1] + "/sub/文件.txt"); err != nil || current != id {
				t.Fatalf("replay changed descendant ID: %d -> %d, %v", id, current, err)
			}
		})
	}
}

func TestStoreEditsDuringUploadRemainAfterSnapshotCompletionAndRestart(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("file.txt", "base", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "file.txt", "base")
	requireWrite(t, h.store, "file.txt", "first upload")
	gate := &uploadGate{entered: make(chan []byte, 1), release: make(chan struct{})}
	b.mu.Lock()
	b.gate, b.gatePath = gate, "file.txt"
	b.mu.Unlock()
	t.Cleanup(gate.unblock) // release before the harness waits for Store.Close
	h.replay()
	select {
	case data := <-gate.entered:
		if string(data) != "first upload" {
			t.Fatalf("first snapshot changed: %q", data)
		}
	case <-time.After(8 * time.Second):
		t.Fatal("upload did not reach controlled barrier")
	}
	requireWrite(t, h.store, "file.txt", "newer edit, preserve me")
	if status := requireStatus(t, h.store); status.Uploading != 1 || status.Queued != 1 {
		t.Fatalf("new generation merged into immutable active upload: %+v", status)
	}
	if err := h.store.Pause(true); err != nil {
		t.Fatal(err)
	}
	gate.unblock()
	waitStatus(t, h.store, "first upload completion while second paused", func(status store.Status) bool { return status.Uploading == 0 && status.Queued == 1 })
	requireRemote(t, b, "file.txt", "first upload")
	requireRead(t, h.store, "file.txt", "newer edit, preserve me")
	h.offline()
	h.reopen()
	requireRead(t, h.store, "file.txt", "newer edit, preserve me")
	if status := requireStatus(t, h.store); status.Queued != 1 {
		t.Fatalf("newer queued generation lost across restart: %+v", status)
	}
	h.replay()
	if status := requireSettled(t, h.store); status.Conflicts != 0 {
		t.Fatalf("new generation did not inherit completed snapshot baseline: %+v", status)
	}
	requireRemote(t, b, "file.txt", "newer edit, preserve me")
	calls := b.mutations()
	if len(calls) != 2 || string(calls[0].data) != "first upload" || string(calls[1].data) != "newer edit, preserve me" {
		t.Fatalf("upload generations lost or duplicated: %+v", calls)
	}
}

func TestStoreDirectoryMoveOrdersPendingChildUpload(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("目录/child.txt", "baseline", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "目录/child.txt", "baseline")
	h.offline()
	requireWrite(t, h.store, "目录/child.txt", "pending child edit")
	if err := h.store.Rename("目录", "移动后"); err != nil {
		t.Fatal(err)
	}
	status := requireStatus(t, h.store)
	var moveID string
	var child *store.Operation
	for index := range status.Transfers {
		operation := &status.Transfers[index]
		if operation.Kind == "move" && operation.Path == "目录" && operation.Dest == "移动后" {
			moveID = operation.ID
		}
		if operation.Kind == "upload" && operation.Path == "移动后/child.txt" {
			child = operation
		}
	}
	if moveID == "" || child == nil {
		t.Fatalf("directory move lost its pending child operation: %+v", status.Transfers)
	}
	var dependencies []string
	if err := json.Unmarshal([]byte(child.Depends), &dependencies); err != nil {
		t.Fatal(err)
	}
	found := false
	for _, id := range dependencies {
		found = found || id == moveID
	}
	if !found {
		t.Fatalf("pending child does not depend on parent move: %+v parent=%s", child, moveID)
	}
	h.replay()
	if status := requireSettled(t, h.store); status.Conflicts != 0 {
		t.Fatalf("directory move/child replay conflicted: %+v", status)
	}
	calls := b.mutations()
	if len(calls) != 2 || calls[0].kind != "move" || calls[1].kind != "put" || calls[1].source != "移动后/child.txt" {
		t.Fatalf("child replayed before directory move or retried unnecessarily: %+v", calls)
	}
	requireRemote(t, b, "移动后/child.txt", "pending child edit")
}

func TestStorageReclaimsBothLocalAndRemoteDeletesOnRestart(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("local", "cached at the client", false)
	b.seed("remote", "cached from the server", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "local", "cached at the client")
	requireRead(t, h.store, "remote", "cached from the server")
	local, err := h.store.NodeID("local")
	if err != nil {
		t.Fatal(err)
	}
	remoteID, err := h.store.NodeID("remote")
	if err != nil {
		t.Fatal(err)
	}
	if err = h.store.Remove("local"); err != nil {
		t.Fatal(err)
	}
	b.mu.Lock()
	delete(b.entries, "remote")
	b.mu.Unlock()
	if err = h.store.Sync(""); err != nil {
		t.Fatal(err)
	}
	if report, err := h.store.ManageStorage(t.Context(), "storageReport"); err != nil || report.ProtectedBytes == 0 || report.DeletedBytes == 0 {
		t.Fatalf("pending local deletion must be protected while remote deletion is eligible: %+v %v", report, err)
	}
	h.replay()
	requireSettled(t, h.store)
	h.reopen()
	waitStatus(t, h.store, "automatic cache reclamation below limit", func(_ store.Status) bool {
		for _, id := range []uint64{local, remoteID} {
			if _, err := os.Stat(path.Join(h.opts.Path, "content", fmt.Sprintf("%d.bin", id))); !os.IsNotExist(err) {
				return false
			}
		}
		return true
	})
	if status := requireStatus(t, h.store); status.Queued != 0 || status.Conflicts != 0 || status.Errors != 0 {
		t.Fatalf("maintenance created remote work: %+v", status)
	}
}

func TestStoreRemoteDeleteRecreateAllocatesNewStableID(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("recreated.txt", "old", false)
	h := newStoreHarness(t, b)
	original, err := h.store.NodeID("recreated.txt")
	if err != nil {
		t.Fatal(err)
	}
	b.mu.Lock()
	delete(b.entries, "recreated.txt")
	b.mu.Unlock()
	if err := h.store.Sync(""); err != nil {
		t.Fatal(err)
	}
	if _, err := h.store.PathForID(original); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("remote deletion left old ID live: %v", err)
	}
	b.seed("recreated.txt", "new", false)
	if err := h.store.Sync(""); err != nil {
		t.Fatal(err)
	}
	recreated, err := h.store.NodeID("recreated.txt")
	if err != nil || recreated == original {
		t.Fatalf("remote recreation not discovered with a new ID: original=%d recreated=%d err=%v", original, recreated, err)
	}
	h.reopen()
	if current, err := h.store.NodeID("recreated.txt"); err != nil || current != recreated {
		t.Fatalf("recreated remote ID not stable after restart: %d -> %d, %v", recreated, current, err)
	}
	requireRead(t, h.store, "recreated.txt", "new")
}

func TestStoreLostNamespaceResponsesAreVerifiedAfterRestart(t *testing.T) {
	for _, kind := range []string{"move", "delete", "mkdir"} {
		t.Run(kind, func(t *testing.T) {
			b := newMemoryBackend(false)
			b.seed("source.txt", "baseline", false)
			h := newStoreHarness(t, b)
			requireRead(t, h.store, "source.txt", "baseline")
			id, err := h.store.NodeID("source.txt")
			if err != nil {
				t.Fatal(err)
			}
			name := "source.txt"
			if kind == "mkdir" {
				name = "new-directory"
			}
			b.mu.Lock()
			b.lost[kind+":"+name] = 1
			b.mu.Unlock()
			switch kind {
			case "move":
				err = h.store.Rename("source.txt", "destination.txt")
			case "delete":
				err = h.store.Remove("source.txt")
			case "mkdir":
				err = h.store.MkdirAll(name, 0700)
			}
			if err != nil {
				t.Fatal(err)
			}
			h.replay()
			waitStatus(t, h.store, kind+" lost-response verification", func(status store.Status) bool {
				return !status.Online && status.Uploading == 0 && len(status.Transfers) == 1 && status.Transfers[0].State == "verify"
			})
			h.reopen()
			h.replay()
			if status := requireSettled(t, h.store); status.Conflicts != 0 || len(b.mutations()) != 1 {
				t.Fatalf("%s replay duplicated mutation or conflicted: %+v calls=%+v", kind, status, b.mutations())
			}
			switch kind {
			case "move":
				requireRemote(t, b, "destination.txt", "baseline")
				if _, exists := b.contents("source.txt"); exists {
					t.Fatal("move source resurrected")
				}
				if current, err := h.store.NodeID("destination.txt"); err != nil || current != id {
					t.Fatalf("lost-response move changed ID: %d -> %d, %v", id, current, err)
				}
			case "delete":
				if _, exists := b.contents("source.txt"); exists {
					t.Fatal("lost-response deletion resurrected")
				}
				if _, err := h.store.PathForID(id); !errors.Is(err, os.ErrNotExist) {
					t.Fatalf("deleted ID still resolves: %v", err)
				}
			case "mkdir":
				version, err := b.Stat(context.Background(), name)
				if err != nil || !version.IsDir {
					t.Fatalf("lost-response mkdir absent: %+v, %v", version, err)
				}
			}
		})
	}
}
