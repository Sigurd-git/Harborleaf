package store

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

type sharedTestBackend struct {
	remote.Backend
	data                                                  []byte
	version                                               remote.Version
	missing, directory, mutateStat, mutateVerifier, extra bool
	statCalls, closed, opened                             int
	openError                                             error
	cancelOpen                                            context.CancelFunc
	fingerprint                                           string
}

func (b *sharedTestBackend) IdentityFingerprint() string { return b.fingerprint }
func (b *sharedTestBackend) Close() error                { b.closed++; return nil }
func (b *sharedTestBackend) Stat(ctx context.Context, name string) (remote.Version, error) {
	if err := ctx.Err(); err != nil {
		return remote.Version{}, err
	}
	if name == "" {
		return remote.Version{Exists: true, IsDir: true}, nil
	}
	b.statCalls++
	if b.missing {
		return remote.Version{}, remote.ErrNotFound
	}
	v := b.version
	if b.directory {
		v.IsDir = true
	}
	if b.mutateStat && b.statCalls > 1 {
		v.ModTime++
	}
	return v, nil
}

type sharedTestReader struct {
	*bytes.Reader
	version remote.Version
}

func (r *sharedTestReader) Close() error                            { return nil }
func (r *sharedTestReader) CurrentVersion() (remote.Version, error) { return r.version, nil }
func (b *sharedTestBackend) Open(ctx context.Context, name string, offset, length int64) (io.ReadCloser, error) {
	b.opened++
	if b.cancelOpen != nil {
		b.cancelOpen()
	}
	if b.openError != nil {
		return nil, b.openError
	}
	end := min(int64(len(b.data)), offset+length)
	if offset > end {
		return nil, io.ErrUnexpectedEOF
	}
	data := b.data[offset:end]
	if b.extra {
		data = append(bytes.Clone(data), 'x')
	}
	v := b.version
	if b.mutateVerifier {
		v.ModTime++
	}
	return &sharedTestReader{bytes.NewReader(data), v}, nil
}

func sharedFixture(t *testing.T) (*Store, *sharedTestBackend, int64) {
	t.Helper()
	s := newMetadataTestStore(t)
	b := &sharedTestBackend{data: []byte("cached content"), fingerprint: "new-ssh", version: remote.Version{Exists: true, Size: 14, ModTime: 7}}
	id := insertMetadataTestNode(t, s, 1, "file", false)
	if _, err := s.db.Exec(`UPDATE nodes SET size=?,base=?,refreshed=123 WHERE id=?`, len(b.data), encode(b.version), id); err != nil {
		t.Fatal(err)
	}
	if _, err := s.db.Exec(`INSERT INTO pins(node) VALUES(?)`, id); err != nil {
		t.Fatal(err)
	}
	if _, err := s.db.Exec(`INSERT INTO meta(key,value) VALUES('ssh_identity','old-ssh'),('identity_blocked','1')`); err != nil {
		t.Fatal(err)
	}
	s.runtimeIdentityBlocked = true
	s.blocked.Store(true)
	s.paused.Store(true)
	s.opts.Identity = "new-identity"
	if err := os.WriteFile(s.content(id), b.data, 0600); err != nil {
		t.Fatal(err)
	}
	return s, b, id
}

// Compare every durable table touched by recovery plus all local file bytes.
// SQLite's WAL/header bytes are deliberately excluded from this logical check.
func sharedSnapshot(t *testing.T, s *Store) string {
	t.Helper()
	var snapshot []any
	for _, table := range []string{"meta", "nodes", "pins", "ranges", "ops", "chunks", "trash", "directory_sync"} {
		rows, err := s.db.Query(`SELECT * FROM ` + table + ` ORDER BY 1`)
		if err != nil {
			t.Fatal(err)
		}
		columns, err := rows.Columns()
		if err != nil {
			t.Fatal(err)
		}
		var records [][]any
		for rows.Next() {
			values := make([]any, len(columns))
			destinations := make([]any, len(columns))
			for i := range values {
				destinations[i] = &values[i]
			}
			if err := rows.Scan(destinations...); err != nil {
				t.Fatal(err)
			}
			records = append(records, values)
		}
		if err := rows.Err(); err != nil {
			t.Fatal(err)
		}
		rows.Close()
		snapshot = append(snapshot, table, records)
	}
	files, err := filepath.Glob(filepath.Join(s.opts.Path, "content", "*"))
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range files {
		data, err := os.ReadFile(name)
		if err != nil {
			t.Fatal(err)
		}
		snapshot = append(snapshot, filepath.Base(name), data)
	}
	data, err := json.Marshal(snapshot)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func TestRebindSharedDirectoryPreservesCacheVolumeAndPins(t *testing.T) {
	s, b, id := sharedFixture(t)
	volume := s.VolumeID()
	result, err := s.RebindSharedDirectory(context.Background(), func(context.Context) (remote.Backend, error) { return b, nil })
	if err != nil {
		t.Fatal(err)
	}
	if result.VerifiedFiles != 1 || result.VerifiedBytes != int64(len(b.data)) || b.closed != 1 {
		t.Fatalf("verification: %+v, closed=%d", result, b.closed)
	}
	if s.VolumeID() != volume {
		t.Fatal("volume changed")
	}
	data, err := os.ReadFile(s.content(id))
	if err != nil || !bytes.Equal(data, b.data) {
		t.Fatalf("cache changed: %q %v", data, err)
	}
	var pin int
	if err := s.db.QueryRow(`SELECT node FROM pins`).Scan(&pin); err != nil || int64(pin) != id {
		t.Fatalf("pin changed: %d %v", pin, err)
	}
	for key, want := range map[string]string{"identity": "new-identity", "ssh_identity": "new-ssh", "identity_blocked": "0", "paused": "0"} {
		var got string
		if err := s.db.QueryRow(`SELECT value FROM meta WHERE key=?`, key).Scan(&got); err != nil || got != want {
			t.Fatalf("%s=%q (%v), want %q", key, got, err, want)
		}
	}
	if s.backend != nil || s.factory != nil || s.online.Load() || s.blocked.Load() || s.paused.Load() {
		t.Fatal("recovery started service or retained block")
	}
	opts := s.opts
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}
	reopened, err := Open(opts)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()
	if reopened.VolumeID() != volume || reopened.blocked.Load() || reopened.runtimeIdentityBlocked {
		t.Fatal("recovered identity was not durable")
	}
	data, err = os.ReadFile(reopened.content(id))
	if err != nil || !bytes.Equal(data, b.data) {
		t.Fatal("reopen changed cached bytes")
	}
	if err := reopened.db.QueryRow(`SELECT node FROM pins`).Scan(&pin); err != nil || int64(pin) != id {
		t.Fatal("reopen changed pin")
	}
}

func TestRebindSharedDirectoryRefusesWithoutChangingDurableState(t *testing.T) {
	for _, test := range []struct {
		name   string
		change func(*Store, *sharedTestBackend, int64)
		want   error
	}{
		{"pending", func(s *Store, b *sharedTestBackend, id int64) {
			insertDispatchOperation(t, s, "upload", "file", "", "queued", "")
		}, ErrRebindPendingWrites},
		{"chunk", func(s *Store, b *sharedTestBackend, id int64) {
			_, err := s.db.Exec(`INSERT INTO chunks(node,generation,offset,length,data) VALUES(?,1,0,1,'x')`, id)
			if err != nil {
				t.Fatal(err)
			}
		}, ErrRebindPendingWrites},
		{"unsynced-conflict-copy", func(s *Store, b *sharedTestBackend, id int64) {
			_, err := s.db.Exec(`UPDATE nodes SET conflict=1,base='{}' WHERE id=?`, id)
			if err != nil {
				t.Fatal(err)
			}
		}, ErrRebindPendingWrites},
		{"unresolved-conflict", func(s *Store, b *sharedTestBackend, id int64) {
			insertDispatchOperation(t, s, "upload", "file", "", "conflict", "")
		}, ErrRebindPendingWrites},
		{"missing-trash-op", func(s *Store, b *sharedTestBackend, id int64) {
			_, err := s.db.Exec(`INSERT INTO trash(id,node,original_path,trashed_path,deleted_at,size,is_directory,operation_id) VALUES('trash',?,'file','trash/file','now',14,0,'missing')`, id)
			if err != nil {
				t.Fatal(err)
			}
		}, ErrRebindPendingWrites},
		{"wrong-byte", func(s *Store, b *sharedTestBackend, id int64) { b.data[0] = 'X' }, ErrRebindContentMismatch},
		{"local-byte", func(s *Store, b *sharedTestBackend, id int64) {
			if err := os.WriteFile(s.content(id), []byte("Cached content"), 0600); err != nil {
				t.Fatal(err)
			}
		}, ErrRebindContentMismatch},
		{"missing", func(s *Store, b *sharedTestBackend, id int64) { b.missing = true }, ErrRebindContentMismatch},
		{"type", func(s *Store, b *sharedTestBackend, id int64) { b.directory = true }, ErrRebindContentMismatch},
		// The only cached file changed remotely: nothing is left to prove the
		// directory, so recovery must not succeed on metadata alone.
		{"only-remote-updated", func(s *Store, b *sharedTestBackend, id int64) { b.version.Size++ }, ErrRebindInsufficientCache},
		{"same-version-other-size", func(s *Store, b *sharedTestBackend, id int64) {
			if _, err := s.db.Exec(`UPDATE nodes SET size=size+1 WHERE id=?`, id); err != nil {
				t.Fatal(err)
			}
		}, ErrRebindContentMismatch},
		{"truncated", func(s *Store, b *sharedTestBackend, id int64) { b.data = b.data[:3] }, ErrRebindContentMismatch},
		{"extra", func(s *Store, b *sharedTestBackend, id int64) { b.extra = true }, ErrRebindContentMismatch},
		{"changed-stat", func(s *Store, b *sharedTestBackend, id int64) { b.mutateStat = true }, ErrRebindContentMismatch},
		{"changed-reader", func(s *Store, b *sharedTestBackend, id int64) { b.mutateVerifier = true }, ErrRebindContentMismatch},
		{"network", func(s *Store, b *sharedTestBackend, id int64) { b.openError = remote.ErrOffline }, remote.ErrOffline},
		{"no-fingerprint", func(s *Store, b *sharedTestBackend, id int64) { b.fingerprint = "" }, ErrRebindInvalidState},
	} {
		t.Run(test.name, func(t *testing.T) {
			s, b, id := sharedFixture(t)
			test.change(s, b, id)
			before := sharedSnapshot(t, s)
			_, err := s.RebindSharedDirectory(context.Background(), func(context.Context) (remote.Backend, error) { return b, nil })
			if !errors.Is(err, test.want) {
				t.Fatalf("got %v want %v", err, test.want)
			}
			if after := sharedSnapshot(t, s); after != before {
				t.Fatal("failure changed persistent data")
			}
			if !s.runtimeIdentityBlocked || !s.blocked.Load() || !s.paused.Load() {
				t.Fatal("failure cleared identity block")
			}
			if b.closed > 1 {
				t.Fatal("candidate closed more than once")
			}
		})
	}
}

func TestRebindSharedDirectoryPartialRanges(t *testing.T) {
	for _, mismatch := range []bool{false, true} {
		t.Run(map[bool]string{false: "valid", true: "wrong-range"}[mismatch], func(t *testing.T) {
			s, b, id := sharedFixture(t)
			if _, err := s.db.Exec(`UPDATE nodes SET complete=0 WHERE id=?`, id); err != nil {
				t.Fatal(err)
			}
			if _, err := s.db.Exec(`INSERT INTO ranges(node,start,end) VALUES(?,2,5),(?,8,10)`, id, id); err != nil {
				t.Fatal(err)
			}
			// Uncached bytes are intentionally different, and must never be counted.
			data := bytes.Clone(b.data)
			data[0] = 'X'
			if mismatch {
				data[3] = 'X'
			}
			if err := os.WriteFile(s.content(id), data, 0600); err != nil {
				t.Fatal(err)
			}
			before := sharedSnapshot(t, s)
			result, err := s.RebindSharedDirectory(context.Background(), func(context.Context) (remote.Backend, error) { return b, nil })
			if mismatch {
				if !errors.Is(err, ErrRebindContentMismatch) || sharedSnapshot(t, s) != before {
					t.Fatalf("partial mismatch: %v", err)
				}
				return
			}
			if err != nil || !reflect.DeepEqual(result, SharedDirectoryVerification{VerifiedFiles: 1, VerifiedBytes: 5}) {
				t.Fatalf("partial result: %+v %v", result, err)
			}
		})
	}
}

func TestRebindSharedDirectoryCancellationDuringReadPreservesState(t *testing.T) {
	s, b, _ := sharedFixture(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	b.cancelOpen = cancel
	before := sharedSnapshot(t, s)
	_, err := s.RebindSharedDirectory(ctx, func(context.Context) (remote.Backend, error) { return b, nil })
	if !errors.Is(err, context.Canceled) || sharedSnapshot(t, s) != before || b.closed != 1 {
		t.Fatalf("canceled read: %v closed=%d", err, b.closed)
	}
}

func TestRebindSharedDirectoryPartialVersionAndRangeValidation(t *testing.T) {
	for _, kind := range []string{"version", "range", "missing-bytes", "no-ranges"} {
		t.Run(kind, func(t *testing.T) {
			s, b, id := sharedFixture(t)
			if _, err := s.db.Exec(`UPDATE nodes SET complete=0 WHERE id=?`, id); err != nil {
				t.Fatal(err)
			}
			if kind != "no-ranges" {
				if _, err := s.db.Exec(`INSERT INTO ranges(node,start,end) VALUES(?,2,5)`, id); err != nil {
					t.Fatal(err)
				}
			}
			want := ErrRebindContentMismatch
			switch kind {
			case "version":
				// A newer remote version only drops this partial cache; with no
				// other cached bytes there is no proof left.
				want = ErrRebindInsufficientCache
				b.version.ModTime++
			case "range":
				if _, err := s.db.Exec(`UPDATE ranges SET end=100 WHERE node=?`, id); err != nil {
					t.Fatal(err)
				}
			case "missing-bytes":
				if err := os.Truncate(s.content(id), 3); err != nil {
					t.Fatal(err)
				}
			case "no-ranges":
				want = ErrRebindInsufficientCache
			}
			before := sharedSnapshot(t, s)
			_, err := s.RebindSharedDirectory(context.Background(), func(context.Context) (remote.Backend, error) { return b, nil })
			if !errors.Is(err, want) || sharedSnapshot(t, s) != before {
				t.Fatalf("%s: %v", kind, err)
			}
		})
	}
}

func TestRebindSharedDirectoryRequiresNonemptyProofAndIdleStore(t *testing.T) {
	for _, kind := range []string{"empty", "zero", "canceled", "started", "inuse", "active", "not-blocked"} {
		t.Run(kind, func(t *testing.T) {
			s, b, id := sharedFixture(t)
			ctx := context.Background()
			want := ErrRebindInvalidState
			switch kind {
			case "empty":
				want = ErrRebindInsufficientCache
				if _, err := s.db.Exec(`DELETE FROM pins; DELETE FROM nodes WHERE id<>1`); err != nil {
					t.Fatal(err)
				}
			case "zero":
				want = ErrRebindInsufficientCache
				b.data = nil
				b.version.Size = 0
				if _, err := s.db.Exec(`UPDATE nodes SET size=0,base=? WHERE id=?`, encode(b.version), id); err != nil {
					t.Fatal(err)
				}
				if err := os.Remove(s.content(id)); err != nil {
					t.Fatal(err)
				}
			case "canceled":
				var cancel context.CancelFunc
				ctx, cancel = context.WithCancel(ctx)
				cancel()
				want = context.Canceled
			case "started":
				if err := s.Start(func(context.Context) (remote.Backend, error) { return b, nil }); err != nil {
					t.Fatal(err)
				}
			case "inuse":
				s.inuse[id] = 1
			case "active":
				s.active["operation"] = true
			case "not-blocked":
				s.opts.Identity = "metadata-cache-test"
				s.runtimeIdentityBlocked = false
			}
			before := sharedSnapshot(t, s)
			_, err := s.RebindSharedDirectory(ctx, func(context.Context) (remote.Backend, error) { return b, nil })
			if !errors.Is(err, want) || sharedSnapshot(t, s) != before {
				t.Fatalf("%s: %v", kind, err)
			}
		})
	}
}

type concurrentSharedBackend struct {
	remote.Backend
	mu                                               sync.Mutex
	data                                             map[string][]byte
	ready                                            chan struct{}
	active, maximum, opens, closes, closedWithActive int
}

func (b *concurrentSharedBackend) IdentityFingerprint() string { return "concurrent-ssh" }
func (b *concurrentSharedBackend) Stat(ctx context.Context, name string) (remote.Version, error) {
	if err := ctx.Err(); err != nil {
		return remote.Version{}, err
	}
	if name == "" {
		return remote.Version{Exists: true, IsDir: true}, nil
	}
	data, ok := b.data[name]
	if !ok {
		return remote.Version{}, remote.ErrNotFound
	}
	return remote.Version{Exists: true, Size: int64(len(data)), ModTime: 7}, nil
}

func (b *concurrentSharedBackend) Close() error {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.closes++
	b.closedWithActive = b.active
	return nil
}

type concurrentSharedReader struct {
	*bytes.Reader
	backend *concurrentSharedBackend
	once    sync.Once
}

func (r *concurrentSharedReader) Close() error {
	r.once.Do(func() { r.backend.mu.Lock(); r.backend.active--; r.backend.mu.Unlock() })
	return nil
}

func (b *concurrentSharedBackend) Open(ctx context.Context, name string, offset, length int64) (io.ReadCloser, error) {
	b.mu.Lock()
	b.active++
	b.opens++
	b.maximum = max(b.maximum, b.active)
	if b.opens == 8 {
		close(b.ready)
	}
	b.mu.Unlock()
	reader := &concurrentSharedReader{Reader: bytes.NewReader(b.data[name][offset : offset+length]), backend: b}
	// Hold the first eight readers together so the test proves parallel work,
	// instead of depending on scheduler timing or merely observing a limit.
	select {
	case <-b.ready:
		return reader, nil
	case <-ctx.Done():
		reader.Close()
		return nil, ctx.Err()
	}
}

func TestRebindSharedDirectoryBoundsParallelReadsAndDrainsFailure(t *testing.T) {
	for _, mismatch := range []bool{false, true} {
		t.Run(fmt.Sprintf("mismatch=%t", mismatch), func(t *testing.T) {
			s := newMetadataTestStore(t)
			s.opts.Identity = "new-identity"
			b := &concurrentSharedBackend{data: make(map[string][]byte), ready: make(chan struct{})}
			const files = 25
			for index := range files {
				name := fmt.Sprintf("file-%02d", index)
				data := []byte("parallel cached content")
				id := insertMetadataTestNode(t, s, 1, name, false)
				version := remote.Version{Exists: true, Size: int64(len(data)), ModTime: 7}
				if _, err := s.db.Exec(`UPDATE nodes SET size=?,base=? WHERE id=?`, len(data), encode(version), id); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(s.content(id), data, 0600); err != nil {
					t.Fatal(err)
				}
				b.data[name] = bytes.Clone(data)
			}
			if mismatch {
				b.data["file-00"][0] = 'X'
			}
			before := sharedSnapshot(t, s)
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			result, err := s.RebindSharedDirectory(ctx, func(context.Context) (remote.Backend, error) { return b, nil })
			if mismatch {
				if !errors.Is(err, ErrRebindContentMismatch) {
					t.Fatalf("mismatch: %v", err)
				}
				if sharedSnapshot(t, s) != before {
					t.Fatal("parallel failure changed durable state")
				}
			} else if err != nil || result.VerifiedFiles != files || result.VerifiedBytes != files*int64(len("parallel cached content")) {
				t.Fatalf("parallel result: %+v %v", result, err)
			}
			b.mu.Lock()
			defer b.mu.Unlock()
			if b.maximum != 8 {
				t.Fatalf("maximum readers=%d, want 8", b.maximum)
			}
			if b.active != 0 || b.closedWithActive != 0 || b.closes != 1 {
				t.Fatalf("candidate closed before readers drained: active=%d closedWithActive=%d closes=%d", b.active, b.closedWithActive, b.closes)
			}
		})
	}
}

// mapSharedBackend serves several files with independent versions.
type mapSharedBackend struct {
	remote.Backend
	files   map[string][]byte
	mtimes  map[string]int64
	folders map[string]bool
	closed  int
	mu      sync.Mutex
	asked   map[string]int
}

func (b *mapSharedBackend) IdentityFingerprint() string { return "map-ssh" }
func (b *mapSharedBackend) Close() error                { b.closed++; return nil }
func (b *mapSharedBackend) Stat(ctx context.Context, name string) (remote.Version, error) {
	if err := ctx.Err(); err != nil {
		return remote.Version{}, err
	}
	if name == "" {
		return remote.Version{Exists: true, IsDir: true}, nil
	}
	b.mu.Lock()
	if b.asked == nil {
		b.asked = map[string]int{}
	}
	b.asked[name]++
	b.mu.Unlock()
	if b.folders[name] {
		return remote.Version{Exists: true, IsDir: true}, nil
	}
	data, ok := b.files[name]
	if !ok {
		return remote.Version{}, remote.ErrNotFound
	}
	return remote.Version{Exists: true, Size: int64(len(data)), ModTime: b.mtimes[name]}, nil
}
func (b *mapSharedBackend) Open(ctx context.Context, name string, offset, length int64) (io.ReadCloser, error) {
	version, err := b.Stat(ctx, name)
	if err != nil {
		return nil, err
	}
	data := b.files[name]
	end := min(int64(len(data)), offset+length)
	return &sharedTestReader{bytes.NewReader(data[offset:end]), version}, nil
}

// A live shared directory keeps changing while the identity block pauses sync.
// Files replaced after their cached baseline must not block recovery: their old
// bytes are dropped exactly like a refresh would, while every byte that stays
// cached is still compared with the new target.
func TestRebindSharedDirectoryDropsRemoteUpdatedCacheAndKeepsVerifiedBytes(t *testing.T) {
	s := newMetadataTestStore(t)
	s.opts.Identity = "new-identity"
	s.runtimeIdentityBlocked = true
	s.blocked.Store(true)
	s.paused.Store(true)
	if _, err := s.db.Exec(`INSERT INTO meta(key,value) VALUES('ssh_identity','old-ssh'),('identity_blocked','1'),('paused','1') ON CONFLICT(key) DO UPDATE SET value=excluded.value`); err != nil {
		t.Fatal(err)
	}
	b := &mapSharedBackend{files: map[string][]byte{}, mtimes: map[string]int64{}}
	add := func(name string, cached []byte, complete bool, conflict bool) int64 {
		id := insertMetadataTestNode(t, s, 1, name, false)
		base := remote.Version{Exists: true, Size: int64(len(cached)), ModTime: 7}
		if _, err := s.db.Exec(`UPDATE nodes SET size=?,mtime=7,complete=?,conflict=?,base=? WHERE id=?`, len(cached), complete, conflict, encode(base), id); err != nil {
			t.Fatal(err)
		}
		if complete {
			if err := os.WriteFile(s.content(id), cached, 0600); err != nil {
				t.Fatal(err)
			}
		}
		b.files[name] = bytes.Clone(cached)
		b.mtimes[name] = 7
		return id
	}
	kept := add("kept.ai", []byte("unchanged cached bytes"), true, false)
	copyID := add("kept (Harborleaf 冲突 1).png", []byte("synced conflict copy"), true, true)
	updated := add("updated.ai", []byte("old cached bytes"), true, false)
	uncached := add("uncached.png", []byte("never downloaded"), false, false)
	if _, err := s.db.Exec(`INSERT INTO pins(node) VALUES(1)`); err != nil {
		t.Fatal(err)
	}
	b.files["updated.ai"] = []byte("newer remote bytes, longer")
	b.mtimes["updated.ai"] = 9
	b.files["uncached.png"] = []byte("newer uncached")
	b.mtimes["uncached.png"] = 9

	result, err := s.RebindSharedDirectory(context.Background(), func(context.Context) (remote.Backend, error) { return b, nil })
	if err != nil {
		t.Fatal(err)
	}
	want := SharedDirectoryVerification{VerifiedFiles: 2, VerifiedBytes: int64(len("unchanged cached bytes") + len("synced conflict copy")), RemoteUpdatedFiles: 1}
	if result != want || b.closed != 1 {
		t.Fatalf("result %+v closed=%d, want %+v", result, b.closed, want)
	}
	for id, wantVersion := range map[int64]remote.Version{
		updated:  {Exists: true, Size: int64(len("newer remote bytes, longer")), ModTime: 9},
		uncached: {Exists: true, Size: int64(len("newer uncached")), ModTime: 9},
	} {
		node, err := s.nodeByID(id)
		if err != nil {
			t.Fatal(err)
		}
		if node.Complete || node.Size != wantVersion.Size || node.Mtime != wantVersion.ModTime || node.Base != wantVersion {
			t.Fatalf("node %d not refreshed to remote version: %+v", id, node)
		}
		var ranges int
		if err := s.db.QueryRow(`SELECT count(*) FROM ranges WHERE node=?`, id).Scan(&ranges); err != nil || ranges != 0 {
			t.Fatalf("node %d kept ranges=%d %v", id, ranges, err)
		}
	}
	if _, err := os.Stat(s.content(updated)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("stale cache file remains: %v", err)
	}
	for id, data := range map[int64]string{kept: "unchanged cached bytes", copyID: "synced conflict copy"} {
		node, err := s.nodeByID(id)
		if err != nil || !node.Complete {
			t.Fatalf("verified node %d lost completeness: %+v %v", id, node, err)
		}
		if got, err := os.ReadFile(s.content(id)); err != nil || string(got) != data {
			t.Fatalf("verified cache %d changed: %q %v", id, got, err)
		}
	}
	var pin int64
	if err := s.db.QueryRow(`SELECT node FROM pins`).Scan(&pin); err != nil || pin != 1 {
		t.Fatalf("pin changed: %d %v", pin, err)
	}
	for key, value := range map[string]string{"identity": "new-identity", "ssh_identity": "map-ssh", "identity_blocked": "0", "paused": "0"} {
		var got string
		if err := s.db.QueryRow(`SELECT value FROM meta WHERE key=?`, key).Scan(&got); err != nil || got != value {
			t.Fatalf("%s=%q (%v), want %q", key, got, err, value)
		}
	}
	if s.blocked.Load() || s.paused.Load() {
		t.Fatal("identity block retained after successful recovery")
	}
}

// Remote updates never excuse a byte difference under an unchanged version.
// The failure names the cached path so the user can be told what differed.
func TestRebindSharedDirectoryRemoteUpdatesDoNotHideMismatches(t *testing.T) {
	s, b, _ := sharedFixture(t)
	other := insertMetadataTestNode(t, s, 1, "other", false)
	base := remote.Version{Exists: true, Size: 5, ModTime: 7}
	if _, err := s.db.Exec(`UPDATE nodes SET size=5,base=? WHERE id=?`, encode(base), other); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(s.content(other), []byte("other"), 0600); err != nil {
		t.Fatal(err)
	}
	multi := &mapSharedBackend{files: map[string][]byte{"file": b.data, "other": []byte("OTHER")}, mtimes: map[string]int64{"file": 7, "other": 7}}
	before := sharedSnapshot(t, s)
	_, err := s.RebindSharedDirectory(context.Background(), func(context.Context) (remote.Backend, error) { return multi, nil })
	if !errors.Is(err, ErrRebindContentMismatch) || sharedSnapshot(t, s) != before || !s.blocked.Load() {
		t.Fatalf("same version, other bytes: %v", err)
	}
	var mismatch *RebindMismatchError
	if !errors.As(err, &mismatch) || mismatch.Path != "other" || mismatch.Reason != "different_content" {
		t.Fatalf("mismatch detail: %+v", mismatch)
	}
}

type sharedRemovalFixture struct {
	store   *Store
	backend *mapSharedBackend
	ids     map[string]int64
}

// add creates a cached entry below an already added folder. present decides
// whether the candidate still has it.
func (f *sharedRemovalFixture) add(t *testing.T, name string, folder, conflict, present bool) {
	t.Helper()
	parent := int64(1)
	if index := strings.LastIndexByte(name, '/'); index >= 0 {
		parent = f.ids[name[:index]]
	}
	id := insertMetadataTestNode(t, f.store, parent, name[strings.LastIndexByte(name, '/')+1:], folder)
	f.ids[name] = id
	if folder {
		if _, err := f.store.db.Exec(`UPDATE nodes SET size=0,base=? WHERE id=?`, encode(remote.Version{Exists: true, IsDir: true}), id); err != nil {
			t.Fatal(err)
		}
		f.backend.folders[name] = present
		return
	}
	data := []byte("bytes of " + name)
	base := remote.Version{Exists: true, Size: int64(len(data)), ModTime: 7}
	if _, err := f.store.db.Exec(`UPDATE nodes SET size=?,mtime=7,complete=1,conflict=?,base=? WHERE id=?`, len(data), conflict, encode(base), id); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(f.store.content(id), data, 0600); err != nil {
		t.Fatal(err)
	}
	if present {
		f.backend.files[name] = data
		f.backend.mtimes[name] = 7
	}
}

func newSharedRemovalFixture(t *testing.T) *sharedRemovalFixture {
	t.Helper()
	s := newMetadataTestStore(t)
	s.opts.Identity = "new-identity"
	s.runtimeIdentityBlocked = true
	s.blocked.Store(true)
	s.paused.Store(true)
	if _, err := s.db.Exec(`INSERT INTO meta(key,value) VALUES('ssh_identity','old-ssh'),('identity_blocked','1'),('paused','1') ON CONFLICT(key) DO UPDATE SET value=excluded.value`); err != nil {
		t.Fatal(err)
	}
	return &sharedRemovalFixture{store: s, ids: map[string]int64{},
		backend: &mapSharedBackend{files: map[string][]byte{}, mtimes: map[string]int64{}, folders: map[string]bool{}}}
}

// Deleting files on the server while sync is paused is ordinary work, not a
// sign of another directory. Removed entries leave the local namespace the way
// a refresh removes them; conflict copies and their folders stay local.
func TestRebindSharedDirectoryAdoptsRemoteRemovals(t *testing.T) {
	f := newSharedRemovalFixture(t)
	for _, name := range []string{"kept.ai", "keep/", "keep/b.txt", "keep/k1", "keep/k2", "keep/k3", "keep/k4", "keep/k5", "keep/k6"} {
		f.add(t, strings.TrimSuffix(name, "/"), strings.HasSuffix(name, "/"), false, true)
	}
	f.add(t, "gone.png", false, false, false)
	f.add(t, "old", true, false, false)
	f.add(t, "old/a.txt", false, false, false)
	f.add(t, "old/deeper", true, false, false)
	f.add(t, "keep/copy (Harborleaf 冲突 1).png", false, true, false)
	f.add(t, "ghost", true, false, false)
	f.add(t, "ghost/c (Harborleaf 冲突 2).png", false, true, false)
	f.add(t, "ghost/d.txt", false, false, false)
	s, b := f.store, f.backend

	result, err := s.RebindSharedDirectory(context.Background(), func(context.Context) (remote.Backend, error) { return b, nil })
	if err != nil {
		t.Fatal(err)
	}
	if result.VerifiedFiles != 8 || result.RemoteRemovedItems != 5 || result.RemoteUpdatedFiles != 0 || result.VerifiedBytes == 0 {
		t.Fatalf("result %+v", result)
	}
	for name, deleted := range map[string]bool{
		"kept.ai": false, "keep": false, "keep/b.txt": false,
		"gone.png": true, "old": true, "old/a.txt": true, "old/deeper": true, "ghost/d.txt": true,
		// Conflict copies hold the user's own version and are never dropped.
		"keep/copy (Harborleaf 冲突 1).png": false, "ghost": false, "ghost/c (Harborleaf 冲突 2).png": false,
	} {
		node, err := s.nodeByID(f.ids[name])
		if err != nil || node.Deleted != deleted {
			t.Fatalf("%s deleted=%v want %v (%v)", name, node.Deleted, deleted, err)
		}
	}
	for _, name := range []string{"keep/copy (Harborleaf 冲突 1).png", "ghost/c (Harborleaf 冲突 2).png"} {
		if data, err := os.ReadFile(s.content(f.ids[name])); err != nil || string(data) != "bytes of "+name {
			t.Fatalf("conflict copy %s changed: %q %v", name, data, err)
		}
	}
	// Cached bytes of removed files are released; kept files keep theirs.
	for name, cached := range map[string]bool{"gone.png": false, "old/a.txt": false, "ghost/d.txt": false, "kept.ai": true, "keep/b.txt": true} {
		_, err := os.Stat(s.content(f.ids[name]))
		if cached != (err == nil) || (!cached && !errors.Is(err, os.ErrNotExist)) {
			t.Fatalf("%s cached=%v want %v (%v)", name, err == nil, cached, err)
		}
		if node, err := s.nodeByID(f.ids[name]); err != nil || node.Complete != cached {
			t.Fatalf("%s complete=%v want %v (%v)", name, node.Complete, cached, err)
		}
	}
	// Nothing below a removed folder is requested from the new target.
	for _, name := range []string{"old/a.txt", "old/deeper", "ghost/c (Harborleaf 冲突 2).png", "ghost/d.txt"} {
		if b.asked[name] != 0 {
			t.Fatalf("asked the candidate for %s below a removed folder", name)
		}
	}
	var blocked string
	if err := s.db.QueryRow(`SELECT value FROM meta WHERE key='identity_blocked'`).Scan(&blocked); err != nil || blocked != "0" || s.blocked.Load() {
		t.Fatalf("identity block retained: %q %v", blocked, err)
	}
	// Adopting a removal is local bookkeeping: nothing is queued for the remote.
	var operations int
	if err := s.db.QueryRow(`SELECT count(*) FROM ops`).Scan(&operations); err != nil || operations != 0 {
		t.Fatalf("recovery queued %d remote operations (%v)", operations, err)
	}
}

// With two cached files, one removal still leaves one byte-verified file as
// proof; with a single cached file the same removal leaves no proof at all.
func TestRebindSharedDirectorySmallCacheRemovals(t *testing.T) {
	f := newSharedRemovalFixture(t)
	f.add(t, "kept.ai", false, false, true)
	f.add(t, "gone.png", false, false, false)
	result, err := f.store.RebindSharedDirectory(context.Background(), func(context.Context) (remote.Backend, error) { return f.backend, nil })
	if err != nil || result.VerifiedFiles != 1 || result.RemoteRemovedItems != 1 {
		t.Fatalf("one of two removed: %+v %v", result, err)
	}

	single := newSharedRemovalFixture(t)
	single.add(t, "gone.png", false, false, false)
	before := sharedSnapshot(t, single.store)
	_, err = single.store.RebindSharedDirectory(context.Background(), func(context.Context) (remote.Backend, error) { return single.backend, nil })
	if !errors.Is(err, ErrRebindMostlyMissing) || sharedSnapshot(t, single.store) != before {
		t.Fatalf("only cached file removed: %v", err)
	}
}

// A candidate that lost most cached paths no longer resembles the cache, even
// when one file still matches byte for byte.
func TestRebindSharedDirectoryRefusesMostlyMissingDirectory(t *testing.T) {
	f := newSharedRemovalFixture(t)
	f.add(t, "kept.ai", false, false, true)
	f.add(t, "gone1.png", false, false, false)
	f.add(t, "gone2.png", false, false, false)
	before := sharedSnapshot(t, f.store)
	_, err := f.store.RebindSharedDirectory(context.Background(), func(context.Context) (remote.Backend, error) { return f.backend, nil })
	if !errors.Is(err, ErrRebindMostlyMissing) || !errors.Is(err, ErrRebindContentMismatch) {
		t.Fatalf("got %v", err)
	}
	if sharedSnapshot(t, f.store) != before || !f.store.blocked.Load() || !f.store.paused.Load() {
		t.Fatal("refusal changed durable state")
	}
}
