package store_test

import (
	"bytes"
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/nfsserver"
	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	"github.com/Sigurd-git/harborleaf/engine/internal/store"
	"github.com/go-git/go-billy/v5"
	nfs "github.com/willscott/go-nfs"
)

const cacheTestSegment = 16 << 20

type cacheOpenCall struct {
	name           string
	offset, length int64
}

// Count read requests without changing the shared server's fake backend.
type cacheCountingBackend struct {
	*memoryBackend
	countMu sync.Mutex
	stats   int
	opens   []cacheOpenCall
}

func (b *cacheCountingBackend) Stat(ctx context.Context, name string) (remote.Version, error) {
	b.countMu.Lock()
	b.stats++
	b.countMu.Unlock()
	return b.memoryBackend.Stat(ctx, name)
}

func (b *cacheCountingBackend) Open(ctx context.Context, name string, offset, length int64) (io.ReadCloser, error) {
	b.countMu.Lock()
	b.opens = append(b.opens, cacheOpenCall{name, offset, length})
	b.countMu.Unlock()
	return b.memoryBackend.Open(ctx, name, offset, length)
}

func (b *cacheCountingBackend) counts() (int, []cacheOpenCall) {
	b.countMu.Lock()
	defer b.countMu.Unlock()
	return b.stats, append([]cacheOpenCall(nil), b.opens...)
}

type cacheVersionedBackend struct {
	*cacheCountingBackend
	versionMu   sync.Mutex
	versions    []remote.Version
	unsupported bool
}

func (b *cacheVersionedBackend) OpenVersioned(ctx context.Context, name string, offset, length int64, expected *remote.Version) (io.ReadCloser, error) {
	b.versionMu.Lock()
	if expected != nil {
		b.versions = append(b.versions, *expected)
	}
	b.versionMu.Unlock()
	if b.unsupported {
		return nil, remote.ErrUnsupported
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if err := b.availableLocked(ctx); err != nil {
		return nil, err
	}
	if expected == nil || !expected.Exists || expected.IsDir {
		return nil, remote.ErrUnsupported
	}
	if err := b.checkLocked(name, expected); err != nil {
		return nil, err
	}
	entry := b.entries[name]
	end := min(int64(len(entry.data)), offset+length)
	return io.NopCloser(bytes.NewReader(bytes.Clone(entry.data[offset:end]))), nil
}

func TestStoreCacheVersionedReaderUsesBoundReadOrVerifiedFallback(t *testing.T) {
	for _, scenario := range []string{"bound", "unsupported", "changed"} {
		t.Run(scenario, func(t *testing.T) {
			b := newMemoryBackend(false)
			data := strings.Repeat("v", 128<<10)
			b.seed("versioned.bin", data, false)
			h := newStoreHarness(t, b)
			counted := &cacheCountingBackend{memoryBackend: b}
			versioned := &cacheVersionedBackend{cacheCountingBackend: counted, unsupported: scenario == "unsupported"}
			restartWithCacheBackend(t, h, versioned)
			initialStats, _ := counted.counts()
			if scenario == "changed" {
				b.seed("versioned.bin", strings.Repeat("x", len(data)), false)
			}
			fs := cacheNFSFilesystem(t, h.store)
			f, err := fs.Open("versioned.bin")
			if err != nil {
				t.Fatal(err)
			}
			defer f.Close()
			buf := make([]byte, 4096)
			n, err := f.ReadAt(buf, 0)
			if scenario == "changed" {
				if n != 0 || !errors.Is(err, remote.ErrConflict) {
					t.Fatalf("changed baseline accepted: count=%d error=%v", n, err)
				}
			} else if err != nil || n != len(buf) || !bytes.Equal(buf, []byte(data[:len(buf)])) {
				t.Fatalf("versioned read: count=%d error=%v", n, err)
			}
			stats, opens := counted.counts()
			wantStats, wantOpens := 0, 0
			if scenario == "unsupported" {
				wantStats, wantOpens = 2, 1
			}
			if stats-initialStats != wantStats || len(opens) != wantOpens {
				t.Fatalf("unexpected extra requests: stats=%d opens=%+v", stats-initialStats, opens)
			}
			versioned.versionMu.Lock()
			versions := append([]remote.Version(nil), versioned.versions...)
			versioned.versionMu.Unlock()
			if len(versions) != 1 || !versions[0].Exists || versions[0].ETag == "" || versions[0].Size != int64(len(data)) {
				t.Fatalf("bound read did not receive baseline: %+v", versions)
			}
			if scenario == "changed" {
				id, err := h.store.NodeID("versioned.bin")
				if err != nil {
					t.Fatal(err)
				}
				if _, err := os.Stat(filepath.Join(h.opts.Path, "content", fmt.Sprintf("%d.bin", id))); !errors.Is(err, os.ErrNotExist) {
					t.Fatalf("rejected version wrote cache data: %v", err)
				}
			}
		})
	}
}

func restartWithCacheBackend(t *testing.T, h *storeHarness, b remote.Backend) {
	t.Helper()
	if err := h.store.Close(); err != nil {
		t.Fatal(err)
	}
	h.store = nil
	h.open()
	if err := h.store.Start(func(context.Context) (remote.Backend, error) { return b, nil }); err != nil {
		t.Fatal(err)
	}
	waitStatus(t, h.store, "cache fixture reconnect", func(s store.Status) bool { return s.Online })
}

// Exercise the same guarded filesystem/open/close path used by NFS without
// opening a listener or touching a macOS volume.
func cacheNFSFilesystem(t *testing.T, s *store.Store) billy.Filesystem {
	t.Helper()
	h := nfsserver.New(s, s, false)
	status, fs, _ := h.Mount(context.Background(), nil, nfs.MountRequest{Dirpath: []byte("/")})
	if status != nfs.MountStatusOk || fs == nil {
		t.Fatalf("virtual NFS root: status=%v fs=%v", status, fs)
	}
	return fs
}

func TestStoreCacheParallelPinCompletesOtherFileWhileDownloadIsHeld(t *testing.T) {
	b := newMemoryBackend(false)
	slow := strings.Repeat("s", 512<<10)
	fast := strings.Repeat("f", 256<<10)
	b.seed("pinned/slow.bin", slow, false)
	b.seed("pinned/fast.bin", fast, false)
	h := newStoreHarness(t, b)
	h.opts.Transfers = 2
	h.reopen()
	gate := &uploadGate{entered: make(chan []byte, 1), release: make(chan struct{})}
	b.mu.Lock()
	b.downloadGate, b.downloadPath = gate, "pinned/slow.bin"
	b.mu.Unlock()
	t.Cleanup(gate.unblock)
	if err := h.store.Pin("pinned"); err != nil {
		t.Fatal(err)
	}
	h.replay()
	select {
	case <-gate.entered:
	case <-time.After(8 * time.Second):
		t.Fatal("slow pin never reached download barrier")
	}
	status := waitStatus(t, h.store, "second pin ready while first remains held", func(s store.Status) bool {
		if s.Badges["pinned/fast.bin"] != "ready" || s.Badges["pinned/slow.bin"] != "downloading" {
			return false
		}
		for _, o := range s.Transfers {
			if o.Kind == "download" && o.Path == "pinned/slow.bin" && o.Bytes == int64(len(slow)/2) {
				return true
			}
		}
		return false
	})
	if status.PinTotal != 3 || status.PinReady != 1 {
		t.Fatalf("incomplete directory reported ready: total=%d ready=%d", status.PinTotal, status.PinReady)
	}
	requireRead(t, cacheNFSFilesystem(t, h.store), "pinned/fast.bin", fast)
	if err := h.store.Evict("pinned/slow.bin"); err == nil {
		t.Fatal("evicted pinned download in progress")
	}
	gate.unblock()
	waitStatus(t, h.store, "both pin files and directory ready", func(s store.Status) bool { return s.PinReady == 3 && len(s.Transfers) == 0 })
	requireRead(t, h.store, "pinned/slow.bin", slow)
}

func cacheSegmentData() string {
	return strings.Repeat("a", cacheTestSegment) + strings.Repeat("b", 1<<20)
}

func TestStoreCacheRangeCrashHelper(t *testing.T) {
	directory := os.Getenv("HARBORLEAF_CACHE_RANGE_CRASH_DIR")
	if directory == "" {
		t.Skip("subprocess committed-range crash fixture")
	}
	b := newMemoryBackend(os.Getenv("HARBORLEAF_CACHE_RANGE_CRASH_WEAK") == "true")
	data := cacheSegmentData()
	b.seed("segmented.bin", data, false)
	commits := 0
	opts := recoveryOptions(directory)
	opts.Failpoint = func(name string) {
		if name == "after-range-commit" {
			commits++
			if commits == 1 {
				b.setOnline(false)
			}
		}
	}
	s, err := store.Open(opts)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	if err := s.Pause(true); err != nil {
		t.Fatal(err)
	}
	if err := s.Start(b.factory); err != nil {
		t.Fatal(err)
	}
	if err := s.Pin("segmented.bin"); err != nil {
		t.Fatal(err)
	}
	f, err := s.Open("segmented.bin")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	_, err = f.ReadAt(make([]byte, len(data)), 0)
	if !errors.Is(err, remote.ErrOffline) || commits != 1 {
		t.Fatalf("second segment did not fail after first commit: commits=%d error=%v", commits, err)
	}
	// Deliberately bypass Close/checkpoint/defers after the second-range error.
	os.Exit(crashExitCode)
}

func TestStoreCacheCommittedFirstSegmentSurvivesCrashAndOfflineNFSRead(t *testing.T) {
	for _, weak := range []bool{false, true} {
		t.Run(fmt.Sprintf("weak=%v", weak), func(t *testing.T) { cacheCommittedRangeCrash(t, weak) })
	}
}

func cacheCommittedRangeCrash(t *testing.T, weak bool) {
	t.Helper()
	directory := t.TempDir()
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestStoreCacheRangeCrashHelper$", "-test.count=1")
	for _, value := range os.Environ() {
		if !strings.HasPrefix(value, "HARBORLEAF_CACHE_RANGE_CRASH_") {
			cmd.Env = append(cmd.Env, value)
		}
	}
	cmd.Env = append(cmd.Env, "HARBORLEAF_CACHE_RANGE_CRASH_DIR="+directory)
	cmd.Env = append(cmd.Env, fmt.Sprintf("HARBORLEAF_CACHE_RANGE_CRASH_WEAK=%v", weak))
	output, err := cmd.CombinedOutput()
	var exited *exec.ExitError
	if !errors.As(err, &exited) || exited.ExitCode() != crashExitCode {
		t.Fatalf("range crash helper: %v\n%s", err, output)
	}
	b := newMemoryBackend(false)
	b.setOnline(false)
	s, err := store.Open(recoveryOptions(directory))
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	if err := s.Start(b.factory); err != nil {
		t.Fatal(err)
	}
	db, err := sql.Open("sqlite3", filepath.Join(directory, "state.sqlite")+"?mode=ro&_busy_timeout=10000")
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	var complete bool
	var start, end int64
	var count int
	if err := db.QueryRow(`SELECT n.complete,min(r.start),max(r.end),count(*) FROM nodes n JOIN ranges r ON r.node=n.id WHERE n.name='segmented.bin' GROUP BY n.id`).Scan(&complete, &start, &end, &count); err != nil {
		t.Fatal(err)
	}
	if complete || count != 1 || start != 0 || end != cacheTestSegment {
		t.Fatalf("durable range map: complete=%v count=%d [%d,%d)", complete, count, start, end)
	}
	fs := cacheNFSFilesystem(t, s)
	f, err := fs.Open("segmented.bin")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	first := make([]byte, 1<<20)
	if n, err := f.ReadAt(first, cacheTestSegment-int64(len(first))); err != nil || n != len(first) || !bytes.Equal(first, bytes.Repeat([]byte("a"), len(first))) {
		t.Fatalf("offline first segment: count=%d error=%v", n, err)
	}
	if n, err := f.ReadAt(make([]byte, 4096), cacheTestSegment); n != 0 || !errors.Is(err, store.ErrNeedsNetwork) {
		t.Fatalf("uncommitted segment exposed as cached bytes: count=%d error=%v", n, err)
	}
	status := requireStatus(t, s)
	if status.Online || status.PinReady != 0 || status.Badges["segmented.bin"] != "downloading" {
		t.Fatalf("partial pinned baseline reported complete: %+v", status)
	}
}

func TestStoreCacheMinFreeRejectsDownloadAndPreservesProtectedContent(t *testing.T) {
	b := newMemoryBackend(false)
	for _, name := range []string{"fixed.bin", "dirty.bin", "inuse.bin", "clean.bin", "conflict.bin", "needed.bin"} {
		b.seed(name, "cached "+name, false)
	}
	h := newStoreHarness(t, b)
	for _, name := range []string{"fixed.bin", "dirty.bin", "inuse.bin", "clean.bin", "conflict.bin"} {
		requireRead(t, h.store, name, "cached "+name)
	}
	requireWrite(t, h.store, "conflict.bin", "local conflict content")
	b.seed("conflict.bin", "external conflict content", false)
	h.replay()
	waitConflictSettled(t, h.store, 1)
	copyPath := b.conflictPaths()[0]
	if err := h.store.Pause(true); err != nil {
		t.Fatal(err)
	}
	if err := h.store.Pin("fixed.bin"); err != nil {
		t.Fatal(err)
	}
	requireWrite(t, h.store, "dirty.bin", "dirty offline content")
	h.opts.MinFreeBytes = 1 << 62
	h.opts.CacheBytes = 1 << 62
	counted := &cacheCountingBackend{memoryBackend: b}
	restartWithCacheBackend(t, h, counted)
	fs := cacheNFSFilesystem(t, h.store)
	held, err := fs.Open("inuse.bin")
	if err != nil {
		t.Fatal(err)
	}
	defer held.Close()
	protected := map[string]string{"fixed.bin": "cached fixed.bin", "dirty.bin": "dirty offline content", "inuse.bin": "cached inuse.bin", copyPath: "local conflict content"}
	for name := range protected {
		if err := h.store.Evict(name); err == nil {
			t.Fatalf("explicit eviction accepted protected node %q", name)
		}
	}
	needed, err := fs.Open("needed.bin")
	if err != nil {
		t.Fatal(err)
	}
	n, readErr := needed.Read(make([]byte, 4096))
	needed.Close()
	if n != 0 || !errors.Is(readErr, syscall.ENOSPC) {
		t.Fatalf("MinFree download: count=%d error=%v", n, readErr)
	}
	if _, calls := counted.counts(); len(calls) != 0 {
		t.Fatalf("GET issued before space admission: %+v", calls)
	}
	if status := requireStatus(t, h.store); !status.OutOfSpace || !status.Online || status.Queued != 1 || status.Conflicts != 1 {
		t.Fatalf("space failure corrupted state: %+v", status)
	}
	for name, contents := range protected {
		requireRead(t, fs, name, contents)
	}
	cleanID, err := h.store.NodeID("clean.bin")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(h.opts.Path, "content", fmt.Sprintf("%d.bin", cleanID))); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("unprotected clean cache was not evicted: %v", err)
	}
	neededID, err := h.store.NodeID("needed.bin")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(h.opts.Path, "content", fmt.Sprintf("%d.bin", neededID))); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("rejected download wrote a cache file: %v", err)
	}
	h.offline()
	for name, contents := range protected {
		requireRead(t, fs, name, contents)
	}
}

// The barrier can be inside a ranged GET or a single full-file stream.
// It signals only after Store has accounted for all preceding bytes.
type cacheBarrierBackend struct {
	*cacheCountingBackend
	offset int64
	cutoff int64
	gate   *uploadGate
	once   sync.Once
}

func (b *cacheBarrierBackend) Open(ctx context.Context, name string, offset, length int64) (io.ReadCloser, error) {
	reader, err := b.cacheCountingBackend.Open(ctx, name, offset, length)
	if err != nil || name != "segmented.bin" || offset != b.offset {
		return reader, err
	}
	var hold bool
	b.once.Do(func() { hold = true })
	if !hold {
		return reader, nil
	}
	return &cacheBarrierReader{ReadCloser: reader, ctx: ctx, gate: b.gate, cutoff: b.cutoff}, nil
}

type cacheBarrierReader struct {
	io.ReadCloser
	ctx          context.Context
	gate         *uploadGate
	cutoff, read int64
	held         bool
}

func (r *cacheBarrierReader) Read(data []byte) (int, error) {
	if r.read == r.cutoff && !r.held {
		r.held = true
		r.gate.entered <- nil
		select {
		case <-r.gate.release:
		case <-r.ctx.Done():
			return 0, r.ctx.Err()
		}
	}
	if r.read < r.cutoff && int64(len(data)) > r.cutoff-r.read {
		data = data[:r.cutoff-r.read]
	}
	n, err := r.ReadCloser.Read(data)
	r.read += int64(n)
	return n, err
}

func cacheWaitGate(t *testing.T, gate *uploadGate) {
	t.Helper()
	select {
	case <-gate.entered:
	case <-time.After(8 * time.Second):
		t.Fatal("download did not reach barrier")
	}
}

func cacheReadWithin(t *testing.T, fs billy.Filesystem, name string, offset int64, expected string) {
	t.Helper()
	f, err := fs.Open(name)
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() {
		defer f.Close()
		data := make([]byte, len(expected))
		n, err := f.ReadAt(data, offset)
		if err == nil && (n != len(data) || string(data) != expected) {
			err = fmt.Errorf("cached bytes differ: n=%d", n)
		}
		done <- err
	}()
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(time.Second):
		t.Fatal("committed range read waited for a remote download")
	}
}

func cacheRangeState(t *testing.T, h *storeHarness, name string) (bool, int64) {
	t.Helper()
	db, err := sql.Open("sqlite3", filepath.Join(h.opts.Path, "state.sqlite")+"?mode=ro&_busy_timeout=10000")
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	var complete bool
	var end int64
	if err := db.QueryRow(`SELECT n.complete,coalesce(max(r.end),0) FROM nodes n LEFT JOIN ranges r ON r.node=n.id WHERE n.name=? GROUP BY n.id`, name).Scan(&complete, &end); err != nil {
		t.Fatal(err)
	}
	return complete, end
}

func TestStoreCacheCommittedReadProgressAndMaintenanceWhilePinBlocked(t *testing.T) {
	for _, weak := range []bool{false, true} {
		t.Run(fmt.Sprintf("weak=%v", weak), func(t *testing.T) {
			b := newMemoryBackend(weak)
			b.seed("segmented.bin", cacheSegmentData(), false)
			b.seed("clean.bin", strings.Repeat("c", 128<<10), false)
			h := newStoreHarness(t, b)
			h.opts.DirectoryTTL = 20 * time.Millisecond
			h.opts.CacheBytes = 1
			gate := &uploadGate{entered: make(chan []byte, 1), release: make(chan struct{})}
			barrier := &cacheBarrierBackend{cacheCountingBackend: &cacheCountingBackend{memoryBackend: b}, offset: cacheTestSegment, cutoff: 512 << 10, gate: gate}
			if weak {
				barrier.offset = 0
				barrier.cutoff += cacheTestSegment
			}
			restartWithCacheBackend(t, h, barrier)
			t.Cleanup(gate.unblock)
			if err := h.store.Pin("segmented.bin"); err != nil {
				t.Fatal(err)
			}
			h.replay()
			cacheWaitGate(t, gate)
			fs := cacheNFSFilesystem(t, h.store)
			cacheReadWithin(t, fs, "segmented.bin", 0, strings.Repeat("a", 4096))
			waitStatus(t, h.store, "whole-file second-segment progress", func(s store.Status) bool {
				for _, o := range s.Transfers {
					if o.Kind == "download" && o.Path == "segmented.bin" {
						return o.Size == cacheTestSegment+(1<<20) && o.Bytes == cacheTestSegment+(512<<10)
					}
				}
				return false
			})
			// Populate a fresh clean cache after the pin barrier. The maintenance
			// worker must evict it and discover the new root entry before release.
			requireRead(t, fs, "clean.bin", strings.Repeat("c", 128<<10))
			b.seed("remote-added.bin", "added", false)
			id, err := h.store.NodeID("clean.bin")
			if err != nil {
				t.Fatal(err)
			}
			content := filepath.Join(h.opts.Path, "content", fmt.Sprintf("%d.bin", id))
			waitStatus(t, h.store, "TTL and trim independent of pin", func(s store.Status) bool {
				_, present := s.Badges["remote-added.bin"]
				_, err := os.Stat(content)
				return present && errors.Is(err, os.ErrNotExist) && len(s.Transfers) == 1
			})
			gate.unblock()
			waitStatus(t, h.store, "pin complete", func(s store.Status) bool { return s.PinReady == 1 && len(s.Transfers) == 0 })
			requireRead(t, fs, "segmented.bin", cacheSegmentData())
		})
	}
}

func TestStoreCachePauseAndUnpinStopAtCommittedBoundary(t *testing.T) {
	for _, weak := range []bool{false, true} {
		for _, action := range []string{"pause", "unpin"} {
			t.Run(fmt.Sprintf("weak=%v/%s", weak, action), func(t *testing.T) {
				b := newMemoryBackend(weak)
				b.seed("segmented.bin", cacheSegmentData(), false)
				h := newStoreHarness(t, b)
				gate := &uploadGate{entered: make(chan []byte, 1), release: make(chan struct{})}
				barrier := &cacheBarrierBackend{cacheCountingBackend: &cacheCountingBackend{memoryBackend: b}, cutoff: cacheTestSegment / 2, gate: gate}
				restartWithCacheBackend(t, h, barrier)
				t.Cleanup(gate.unblock)
				if err := h.store.Pin("segmented.bin"); err != nil {
					t.Fatal(err)
				}
				h.replay()
				cacheWaitGate(t, gate)
				var err error
				if action == "pause" {
					err = h.store.Pause(true)
				} else {
					err = h.store.Unpin("segmented.bin")
				}
				if err != nil {
					t.Fatal(err)
				}
				gate.unblock()
				waitStatus(t, h.store, "background pin stopped without offline/error", func(s store.Status) bool { return len(s.Transfers) == 0 && s.Online && s.LastError == "" })
				complete, end := cacheRangeState(t, h, "segmented.bin")
				if complete || end != cacheTestSegment {
					t.Fatalf("boundary complete=%v end=%d", complete, end)
				}
				_, calls := barrier.counts()
				if len(calls) != 1 {
					t.Fatalf("new GET after stop: %+v", calls)
				}
				h.offline()
				cacheReadWithin(t, cacheNFSFilesystem(t, h.store), "segmented.bin", cacheTestSegment-4096, strings.Repeat("a", 4096))
			})
		}
	}
}

func TestStoreCacheWeakRangesRevalidateBeforeComplete(t *testing.T) {
	b := newMemoryBackend(true)
	b.seed("segmented.bin", cacheSegmentData(), false)
	h := newStoreHarness(t, b)
	counted := &cacheCountingBackend{memoryBackend: b}
	restartWithCacheBackend(t, h, counted)
	fs := cacheNFSFilesystem(t, h.store)
	cacheReadWithin(t, fs, "segmented.bin", 0, strings.Repeat("a", 4096))
	complete, end := cacheRangeState(t, h, "segmented.bin")
	if complete || end != cacheTestSegment {
		t.Fatalf("first range complete=%v end=%d", complete, end)
	}
	newData := strings.Repeat("x", cacheTestSegment) + strings.Repeat("y", 1<<20)
	b.seed("segmented.bin", newData, false)
	cacheReadWithin(t, fs, "segmented.bin", cacheTestSegment, strings.Repeat("y", 4096))
	complete, end = cacheRangeState(t, h, "segmented.bin")
	if !complete || end != int64(len(newData)) {
		t.Fatalf("revalidated file incomplete=%v end=%d", !complete, end)
	}
	_, calls := counted.counts()
	if len(calls) != 3 || calls[0].offset != 0 || calls[0].length != cacheTestSegment || calls[1].offset != cacheTestSegment || calls[2].offset != 0 || calls[2].length != int64(len(newData)) {
		t.Fatalf("missing full single-stream revalidation: %+v", calls)
	}
	h.offline()
	requireRead(t, fs, "segmented.bin", newData)
}

func TestStoreCacheWeakPinRestartsOldRangesWithOneStream(t *testing.T) {
	b := newMemoryBackend(true)
	b.seed("segmented.bin", cacheSegmentData(), false)
	h := newStoreHarness(t, b)
	counted := &cacheCountingBackend{memoryBackend: b}
	restartWithCacheBackend(t, h, counted)
	fs := cacheNFSFilesystem(t, h.store)
	cacheReadWithin(t, fs, "segmented.bin", 0, strings.Repeat("a", 4096))
	h.offline()
	cacheReadWithin(t, fs, "segmented.bin", 0, strings.Repeat("a", 4096))
	newData := strings.Repeat("x", cacheTestSegment) + strings.Repeat("y", 1<<20)
	b.seed("segmented.bin", newData, false)
	// Change the server after the first durable segment. The fake's Open owns
	// a continuous byte stream, so the rest must come from that same request.
	commits := 0
	h.opts.Failpoint = func(name string) {
		if name == "after-range-commit" {
			commits++
			if commits == 1 {
				b.seed("segmented.bin", strings.Repeat("z", len(newData)), false)
			}
		}
	}
	b.setOnline(true)
	restartWithCacheBackend(t, h, counted)
	if err := h.store.Pin("segmented.bin"); err != nil {
		t.Fatal(err)
	}
	h.replay()
	waitStatus(t, h.store, "weak pin single stream ready", func(s store.Status) bool { return s.PinReady == 1 && len(s.Transfers) == 0 })
	_, calls := counted.counts()
	if len(calls) != 2 || calls[1].offset != 0 || calls[1].length != int64(len(newData)) {
		t.Fatalf("weak pin resumed separate GET ranges: %+v", calls)
	}
	h.offline()
	requireRead(t, cacheNFSFilesystem(t, h.store), "segmented.bin", newData)
}

func TestStoreCacheCloseCancelsHeldPinAndWaitsForWorkers(t *testing.T) {
	b := newMemoryBackend(true)
	b.seed("segmented.bin", cacheSegmentData(), false)
	h := newStoreHarness(t, b)
	gate := &uploadGate{entered: make(chan []byte, 1), release: make(chan struct{})}
	barrier := &cacheBarrierBackend{cacheCountingBackend: &cacheCountingBackend{memoryBackend: b}, cutoff: cacheTestSegment + 512<<10, gate: gate}
	restartWithCacheBackend(t, h, barrier)
	t.Cleanup(gate.unblock)
	if err := h.store.Pin("segmented.bin"); err != nil {
		t.Fatal(err)
	}
	h.replay()
	cacheWaitGate(t, gate)
	done := make(chan error, 1)
	go func() { done <- h.store.Close() }()
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("Close did not cancel/wait for pin worker")
	}
	h.store = nil
}

func TestStoreCacheWarmReadRefreshesAccessWithoutRemoteRead(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("hot.bin", "hot", false)
	b.seed("cold.bin", "cold", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "hot.bin", "hot")
	requireRead(t, h.store, "cold.bin", "cold")
	counted := &cacheCountingBackend{memoryBackend: b}
	restartWithCacheBackend(t, h, counted)
	db, err := sql.Open("sqlite3", filepath.Join(h.opts.Path, "state.sqlite")+"?_busy_timeout=10000")
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.Exec(`UPDATE nodes SET accessed=CASE name WHEN 'hot.bin' THEN 1 ELSE 2 END WHERE name IN ('hot.bin','cold.bin')`); err != nil {
		t.Fatal(err)
	}
	requireRead(t, cacheNFSFilesystem(t, h.store), "hot.bin", "hot")
	if err := h.store.Flush(); err != nil {
		t.Fatal(err)
	}
	var hot, cold int64
	if err := db.QueryRow(`SELECT (SELECT accessed FROM nodes WHERE name='hot.bin'),(SELECT accessed FROM nodes WHERE name='cold.bin')`).Scan(&hot, &cold); err != nil {
		t.Fatal(err)
	}
	if hot <= cold || cold != 2 {
		t.Fatalf("warm read did not refresh LRU: hot=%d cold=%d", hot, cold)
	}
	if _, calls := counted.counts(); len(calls) != 0 {
		t.Fatalf("warm read requested network: %+v", calls)
	}
}

func TestStoreCacheRemoteDirectoryDeletionTombstonesCleanSubtree(t *testing.T) {
	for _, scenario := range []string{"clean", "dirty", "conflict"} {
		t.Run(scenario, func(t *testing.T) {
			b := newMemoryBackend(false)
			b.seed("tree/nested/item.bin", "cached leaf", false)
			h := newStoreHarness(t, b)
			requireRead(t, h.store, "tree/nested/item.bin", "cached leaf")
			contents := "cached leaf"
			if scenario != "clean" {
				contents = "local leaf"
				requireWrite(t, h.store, "tree/nested/item.bin", contents)
			}
			var copyPath string
			if scenario == "conflict" {
				b.seed("tree/nested/item.bin", "external leaf", false)
				h.replay()
				waitConflictSettled(t, h.store, 1)
				copyPath = b.conflictPaths()[0]
				if err := h.store.Pause(true); err != nil {
					t.Fatal(err)
				}
			}
			old, err := h.store.Open("tree/nested/item.bin")
			if err != nil {
				t.Fatal(err)
			}
			defer old.Close()
			if scenario != "clean" {
				if err := old.Close(); err != nil {
					t.Fatal(err)
				}
			}
			b.mu.Lock()
			for name := range b.entries {
				if name == "tree" || strings.HasPrefix(name, "tree/") {
					delete(b.entries, name)
				}
			}
			b.mu.Unlock()
			if err := h.store.Sync(""); err != nil {
				t.Fatal(err)
			}
			if scenario == "clean" {
				// Initial inuse protects the namespace for this request. Once the
				// handle closes, the next fresh listing may tombstone the subtree.
				data := make([]byte, len(contents))
				if n, err := old.ReadAt(data, 0); err != nil || n != len(data) || string(data) != contents {
					t.Fatalf("old handle lost cached bytes: n=%d err=%v", n, err)
				}
				if err := old.Close(); err != nil {
					t.Fatal(err)
				}
				if err := h.store.Sync(""); err != nil {
					t.Fatal(err)
				}
				if _, err := h.store.Stat("tree/nested/item.bin"); !errors.Is(err, os.ErrNotExist) {
					t.Fatalf("remote-deleted namespace remains visible: %v", err)
				}
				db, err := sql.Open("sqlite3", filepath.Join(h.opts.Path, "state.sqlite")+"?mode=ro&_busy_timeout=10000")
				if err != nil {
					t.Fatal(err)
				}
				defer db.Close()
				var total, deleted int
				if err := db.QueryRow(`SELECT count(*),sum(deleted) FROM nodes WHERE id>1`).Scan(&total, &deleted); err != nil {
					t.Fatal(err)
				}
				if total != 3 || deleted != total {
					t.Fatalf("unreachable live descendants: total=%d deleted=%d", total, deleted)
				}
			} else {
				target := "tree/nested/item.bin"
				if scenario == "conflict" {
					target = copyPath
				}
				requireRead(t, h.store, target, contents)
				if _, err := h.store.Stat("tree"); err != nil {
					t.Fatalf("protected subtree became unreachable: %v", err)
				}
			}
		})
	}
}

// Return a captured server listing only after uploads/local mutations finish.
type cacheListBackend struct {
	*memoryBackend
	path string
	gate *uploadGate
	once sync.Once
}

func (b *cacheListBackend) List(ctx context.Context, directory string) ([]remote.Entry, error) {
	entries, err := b.memoryBackend.List(ctx, directory)
	if err != nil || directory != b.path {
		return entries, err
	}
	var hold bool
	b.once.Do(func() { hold = true })
	if hold {
		b.gate.entered <- nil
		select {
		case <-b.gate.release:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	return entries, nil
}

func TestStoreCacheStaleListingPreservesAcknowledgedLocalNamespace(t *testing.T) {
	for _, scenario := range []string{"upload-finishes", "created-during-list", "nested-created-during-list", "dirty-at-start", "inuse-at-start", "renamed-during-list", "rename-queued-before-list", "rename-finishes-during-list", "newer-refresh-wins"} {
		t.Run(scenario, func(t *testing.T) {
			b := newMemoryBackend(false)
			b.seed("existing.bin", "original", false)
			if scenario == "nested-created-during-list" {
				b.seed("tree/nested/old.bin", "old", false)
			}
			h := newStoreHarness(t, b)
			if scenario == "nested-created-during-list" {
				requireRead(t, h.store, "tree/nested/old.bin", "old")
			}
			gate := &uploadGate{entered: make(chan []byte, 1), release: make(chan struct{})}
			listed := &cacheListBackend{memoryBackend: b, gate: gate}
			restartWithCacheBackend(t, h, listed)
			t.Cleanup(gate.unblock)
			var upload *uploadGate
			if scenario == "upload-finishes" {
				upload = &uploadGate{entered: make(chan []byte, 1), release: make(chan struct{})}
				b.mu.Lock()
				b.gate, b.gatePath = upload, "ack.bin"
				b.mu.Unlock()
				t.Cleanup(upload.unblock)
				requireWrite(t, h.store, "ack.bin", "acknowledged")
				h.replay()
				cacheWaitGate(t, upload)
			}
			if scenario == "dirty-at-start" {
				requireWrite(t, h.store, "existing.bin", "dirty before list")
				b.seed("existing.bin", "external after local baseline", false)
			}
			var held billy.File
			if scenario == "inuse-at-start" {
				requireRead(t, h.store, "existing.bin", "original")
				var err error
				held, err = h.store.Open("existing.bin")
				if err != nil {
					t.Fatal(err)
				}
				b.mu.Lock()
				delete(b.entries, "existing.bin")
				b.mu.Unlock()
			}
			if scenario == "nested-created-during-list" {
				// The remote parent vanished before this listing. A newly created,
				// acknowledged local descendant must still retain its ancestors.
				b.mu.Lock()
				delete(b.entries, "tree")
				b.mu.Unlock()
			}
			if scenario == "rename-queued-before-list" || scenario == "rename-finishes-during-list" {
				requireRead(t, h.store, "existing.bin", "original")
				if err := h.store.Rename("existing.bin", "renamed.bin"); err != nil {
					t.Fatal(err)
				}
			}
			done := make(chan error, 1)
			go func() { done <- h.store.Sync("") }()
			cacheWaitGate(t, gate)
			target, want := "existing.bin", "original"
			switch scenario {
			case "rename-queued-before-list", "rename-finishes-during-list":
				if scenario == "rename-finishes-during-list" {
					h.replay()
					requireSettled(t, h.store)
				}
				target = "renamed.bin"
			case "upload-finishes":
				upload.unblock()
				requireSettled(t, h.store)
				target, want = "ack.bin", "acknowledged"
			case "created-during-list":
				requireWrite(t, h.store, "ack.bin", "acknowledged")
				h.replay()
				requireSettled(t, h.store)
				target, want = "ack.bin", "acknowledged"
			case "nested-created-during-list":
				// Restore the server's directories so this upload can finish,
				// while the held listing continues to omit the whole tree.
				b.seed("tree", "", true)
				requireWrite(t, h.store, "tree/nested/ack.bin", "acknowledged")
				h.replay()
				requireSettled(t, h.store)
				target, want = "tree/nested/ack.bin", "acknowledged"
			case "dirty-at-start":
				// Initially dirty must remain protected even if the live op is
				// cancelled while its original generation/base stay unchanged.
				db, err := sql.Open("sqlite3", filepath.Join(h.opts.Path, "state.sqlite")+"?_busy_timeout=10000")
				if err != nil {
					t.Fatal(err)
				}
				_, err = db.Exec(`UPDATE ops SET state='cancelled' WHERE node IN (SELECT id FROM nodes WHERE name='existing.bin')`)
				db.Close()
				if err != nil {
					t.Fatal(err)
				}
				want = "dirty before list"
			case "inuse-at-start":
				if err := held.Close(); err != nil {
					t.Fatal(err)
				}
			case "renamed-during-list":
				if err := h.store.Rename("existing.bin", "renamed.bin"); err != nil {
					t.Fatal(err)
				}
				h.replay()
				requireSettled(t, h.store)
				target = "renamed.bin"
			case "newer-refresh-wins":
				b.seed("new-remote.bin", "new remote", false)
				if err := h.store.Sync(""); err != nil {
					t.Fatal(err)
				}
				target, want = "new-remote.bin", "new remote"
			}
			id, err := h.store.NodeID(target)
			if err != nil {
				t.Fatal(err)
			}
			gate.unblock()
			select {
			case err := <-done:
				if err != nil {
					t.Fatal(err)
				}
			case <-time.After(3 * time.Second):
				t.Fatal("held listing did not finish")
			}
			current, err := h.store.NodeID(target)
			if err != nil || current != id {
				t.Fatalf("stale listing lost acknowledged ID: before=%d after=%d err=%v", id, current, err)
			}
			requireRead(t, h.store, target, want)
			if scenario == "renamed-during-list" || scenario == "rename-queued-before-list" || scenario == "rename-finishes-during-list" {
				if _, err := h.store.Stat("existing.bin"); !errors.Is(err, os.ErrNotExist) {
					t.Fatalf("old listing resurrected moved path: %v", err)
				}
			}
		})
	}
}

func TestStoreCacheDownloadedShrinkRemovesOldTailAndKeepsWeakBaseline(t *testing.T) {
	b := newMemoryBackend(true)
	b.seed("shrunk.bin", strings.Repeat("old", 100<<10), false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "shrunk.bin", strings.Repeat("old", 100<<10))
	b.seed("shrunk.bin", "new short baseline", false)
	if err := h.store.Sync(""); err != nil {
		t.Fatal(err)
	}
	requireRead(t, h.store, "shrunk.bin", "new short baseline")
	id, err := h.store.NodeID("shrunk.bin")
	if err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(filepath.Join(h.opts.Path, "content", fmt.Sprintf("%d.bin", id)))
	if err != nil {
		t.Fatal(err)
	}
	if info.Size() != int64(len("new short baseline")) {
		t.Fatalf("obsolete tail retained in content/hash: size=%d", info.Size())
	}
	requireWrite(t, h.store, "shrunk.bin", "local update")
	h.replay()
	requireSettled(t, h.store)
	if status := requireStatus(t, h.store); status.Conflicts != 0 {
		t.Fatalf("obsolete tail caused false weak conflict: %+v", status)
	}
	if actual, _ := b.contents("shrunk.bin"); actual != "local update" {
		t.Fatalf("weak baseline update: %q", actual)
	}
}

func TestStoreCacheWeakFullReadUsesOneContinuousRequest(t *testing.T) {
	b := newMemoryBackend(true)
	original := cacheSegmentData()
	b.seed("segmented.bin", original, false)
	h := newStoreHarness(t, b)
	counted := &cacheCountingBackend{memoryBackend: b}
	commits := 0
	h.opts.Failpoint = func(name string) {
		if name == "after-range-commit" {
			commits++
			if commits == 1 {
				b.seed("segmented.bin", strings.Repeat("z", len(original)), false)
			}
		}
	}
	restartWithCacheBackend(t, h, counted)
	f, err := h.store.Open("segmented.bin")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	data := make([]byte, len(original))
	if n, err := f.ReadAt(data, 0); err != nil || n != len(data) || string(data) != original {
		t.Fatalf("weak full read composed requests: n=%d err=%v", n, err)
	}
	_, calls := counted.counts()
	if len(calls) != 1 || calls[0].offset != 0 || calls[0].length != int64(len(original)) {
		t.Fatalf("full read duplicated range traffic: %+v", calls)
	}
}

func TestStoreCacheWeakReadAheadReturnsDurablePrefixBeforeTail(t *testing.T) {
	b := newMemoryBackend(true)
	original := cacheSegmentData()
	b.seed("segmented.bin", original, false)
	h := newStoreHarness(t, b)
	h.opts.ReadAheadBytes = 64 << 20
	gate := &uploadGate{entered: make(chan []byte, 1), release: make(chan struct{})}
	barrier := &cacheBarrierBackend{cacheCountingBackend: &cacheCountingBackend{memoryBackend: b}, offset: 0, cutoff: 1 << 20, gate: gate}
	restartWithCacheBackend(t, h, barrier)
	if err := h.store.Pause(false); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(gate.unblock)
	// This foreground read finishes even though the same remote stream is held
	// before its tail. Sequential NFS-sized reads must not issue new range GETs.
	fs := cacheNFSFilesystem(t, h.store)
	cacheReadWithin(t, fs, "segmented.bin", 0, strings.Repeat("a", 4096))
	cacheWaitGate(t, gate)
	complete, end := cacheRangeState(t, h, "segmented.bin")
	if complete || end != 1<<20 {
		t.Fatalf("unreceived tail marked ready: complete=%v end=%d", complete, end)
	}
	gate.unblock()
	requireRead(t, fs, "segmented.bin", original)
	_, calls := barrier.counts()
	if len(calls) != 1 || calls[0].offset != 0 || calls[0].length != int64(len(original)) {
		t.Fatalf("bounded sequential read duplicated traffic: %+v", calls)
	}
}

func TestStoreCacheCloseCancelsReadAheadAndKeepsDurablePrefix(t *testing.T) {
	b := newMemoryBackend(true)
	b.seed("segmented.bin", cacheSegmentData(), false)
	h := newStoreHarness(t, b)
	h.opts.ReadAheadBytes = 64 << 20
	gate := &uploadGate{entered: make(chan []byte, 1), release: make(chan struct{})}
	barrier := &cacheBarrierBackend{cacheCountingBackend: &cacheCountingBackend{memoryBackend: b}, offset: 0, cutoff: 1 << 20, gate: gate}
	restartWithCacheBackend(t, h, barrier)
	if err := h.store.Pause(false); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(gate.unblock)
	cacheReadWithin(t, cacheNFSFilesystem(t, h.store), "segmented.bin", 0, strings.Repeat("a", 4096))
	cacheWaitGate(t, gate)
	closed := make(chan error, 1)
	go func() { closed <- h.store.Close() }()
	select {
	case err := <-closed:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("Close waited on an idle prefetch instead of cancelling it")
	}
	// Reopen offline: the acknowledged first range remains available, while
	// missing tail data never becomes a false complete offline copy.
	var err error
	h.store, err = store.Open(h.opts)
	if err != nil {
		t.Fatal(err)
	}
	cacheReadWithin(t, cacheNFSFilesystem(t, h.store), "segmented.bin", 0, strings.Repeat("a", 4096))
	complete, end := cacheRangeState(t, h, "segmented.bin")
	if complete || end != 1<<20 {
		t.Fatalf("lost committed prefix: complete=%v end=%d", complete, end)
	}
}
