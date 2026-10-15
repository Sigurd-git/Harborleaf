package store

import (
	"context"
	"errors"
	"io"
	"os"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/Sigurd-git/cloudmount/engine/internal/remote"
)

type largeReadCall struct{ offset, length int64 }

type largeReadBackend struct {
	remote.Backend
	mu      sync.Mutex
	version remote.Version
	calls   []largeReadCall
	read    int64
	value   byte
	cutoff  int64
	entered chan struct{}
	gate    chan struct{}
	once    sync.Once
}

func (b *largeReadBackend) Stat(ctx context.Context, _ string) (remote.Version, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.version, ctx.Err()
}
func (b *largeReadBackend) Open(ctx context.Context, _ string, offset, length int64) (io.ReadCloser, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.calls = append(b.calls, largeReadCall{offset, length})
	return &largeReadReader{backend: b, ctx: ctx, remaining: length, value: b.value, offset: offset}, nil
}
func (*largeReadBackend) Close() error { return nil }

type largeReadReader struct {
	backend                      *largeReadBackend
	ctx                          context.Context
	remaining, delivered, offset int64
	value                        byte
}

func (*largeReadReader) Close() error { return nil }
func (r *largeReadReader) Read(data []byte) (int, error) {
	b := r.backend
	if r.offset == 0 && b.gate != nil && r.delivered >= b.cutoff {
		b.once.Do(func() { close(b.entered) })
		select {
		case <-r.ctx.Done():
			return 0, r.ctx.Err()
		case <-b.gate:
		}
	}
	if err := r.ctx.Err(); err != nil {
		return 0, err
	}
	if r.remaining == 0 {
		return 0, io.EOF
	}
	count := min(int64(len(data)), r.remaining)
	if r.offset == 0 && b.gate != nil && r.delivered < b.cutoff {
		count = min(count, b.cutoff-r.delivered)
	}
	for i := range data[:count] {
		data[i] = r.value
	}
	r.remaining -= count
	r.delivered += count
	b.mu.Lock()
	b.read += count
	b.mu.Unlock()
	return int(count), nil
}

func newLargeReadFixture(t *testing.T, size int64) (*Store, *largeReadBackend, int64) {
	t.Helper()
	s := newMetadataTestStore(t)
	b := &largeReadBackend{version: remote.Version{Exists: true, Size: size, ModTime: 1}, value: 'a'}
	s.mu.Lock()
	s.opts.ReadAheadBytes = 16 << 20
	s.opts.Transfers = 1
	s.backend = b
	s.online.Store(true)
	id := insertMetadataTestNode(t, s, 1, "large.bin", false)
	_, err := s.db.Exec(`UPDATE nodes SET size=?,complete=0,base=? WHERE id=?`, size, encode(b.version), id)
	s.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	return s, b, id
}
func largeReadCheck(t *testing.T, s *Store, id, offset int64, value byte) {
	t.Helper()
	data := make([]byte, 4096)
	if count, err := s.readAt(id, data, offset); err != nil || count != len(data) {
		t.Fatalf("read %d: count=%d err=%v", offset, count, err)
	}
	for _, v := range data {
		if v != value {
			t.Fatalf("read %d: value=%q want %q", offset, v, value)
		}
	}
}
func waitLargeRead(t *testing.T, predicate func() bool) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for !predicate() {
		if time.Now().After(deadline) {
			t.Fatal("timed out waiting for large read")
		}
		time.Sleep(time.Millisecond)
	}
}

func TestLargeReadVirtualFirstOpenAndSeek(t *testing.T) {
	for _, size := range []int64{80 << 20, 1 << 30, 10 << 30} {
		t.Run(stringSize(size), func(t *testing.T) {
			for _, seek := range []bool{false, true} {
				t.Run(map[bool]string{false: "prefix", true: "seek"}[seek], func(t *testing.T) {
					s, b, id := newLargeReadFixture(t, size)
					offset := int64(0)
					if seek {
						offset = size - 4096
					}
					largeReadCheck(t, s, id, offset, 'a')
					if seek {
						waitLargeRead(t, func() bool { s.readAheadMu.Lock(); defer s.readAheadMu.Unlock(); return len(s.readAhead) == 0 })
					} else {
						waitLargeRead(t, func() bool { s.mu.Lock(); defer s.mu.Unlock(); ok, _ := s.hasRange(id, 0, 16<<20); return ok })
					}
					b.mu.Lock()
					read := b.read
					calls := append([]largeReadCall(nil), b.calls...)
					b.mu.Unlock()
					if read > 4096+(16<<20) || len(calls) != 1 || calls[0].offset != offset {
						t.Fatalf("unbounded/duplicate: read=%d calls=%+v", read, calls)
					}
					if seek && (read != 4096 || calls[0].length != 4096) {
						t.Fatalf("seek fetched prefix: read=%d calls=%+v", read, calls)
					}
					s.mu.Lock()
					n, _ := s.nodeByID(id)
					s.mu.Unlock()
					if n.Complete {
						t.Fatal("partial marked complete")
					}
				})
			}
		})
	}
}
func stringSize(size int64) string {
	if size == 80<<20 {
		return "80MiB"
	}
	if size == 1<<30 {
		return "1GiB"
	}
	return "10GiB"
}

func TestLargeReadSeekPreemptsBlockedStreamAndPreservesPrefix(t *testing.T) {
	s, b, id := newLargeReadFixture(t, 10<<30)
	b.cutoff = 1 << 20
	b.gate = make(chan struct{})
	b.entered = make(chan struct{})
	largeReadCheck(t, s, id, 0, 'a')
	select {
	case <-b.entered:
	case <-time.After(3 * time.Second):
		t.Fatal("stream did not block")
	}
	result := make(chan error, 1)
	go func() { data := make([]byte, 4096); _, err := s.readAt(id, data, (10<<30)-4096); result <- err }()
	select {
	case err := <-result:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("seek waited for blocked read")
	}
	largeReadCheck(t, s, id, 0, 'a')
	if !s.online.Load() {
		t.Fatal("local preemption marked remote offline")
	}
}

func TestLargeReadRestartKeepsCommittedPrefix(t *testing.T) {
	s, b, id := newLargeReadFixture(t, 10<<30)
	b.cutoff = 1 << 20
	b.gate = make(chan struct{})
	b.entered = make(chan struct{})
	largeReadCheck(t, s, id, 0, 'a')
	select {
	case <-b.entered:
	case <-time.After(3 * time.Second):
		t.Fatal("stream did not block")
	}
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}
	reopened, err := Open(s.opts)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()
	largeReadCheck(t, reopened, id, 0, 'a')
	if _, err := reopened.readAt(id, make([]byte, 4096), 2<<20); !errors.Is(err, ErrNeedsNetwork) {
		t.Fatalf("missing bytes accepted: %v", err)
	}
}

func TestLargeReadFragmentedMutableVersionsNeverComplete(t *testing.T) {
	s, b, id := newLargeReadFixture(t, 80<<20)
	// Stage an old prefix, then obtain the tail from a new same-size/time
	// version. Both ranges are readable, but their union is not a snapshot.
	if err := s.ensureSegment(id, 0, (80<<20)-4096); err != nil {
		t.Fatal(err)
	}
	// ensureSegment rounds to 16MiB, so explicitly leave a narrow tail hole.
	s.mu.Lock()
	_, err := s.db.Exec(`UPDATE nodes SET complete=0 WHERE id=?`, id)
	if err == nil {
		_, err = s.db.Exec(`UPDATE ranges SET end=? WHERE node=?`, (80<<20)-4096, id)
	}
	s.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	b.mu.Lock()
	b.value = 'z'
	b.mu.Unlock()
	largeReadCheck(t, s, id, (80<<20)-4096, 'z')
	s.mu.Lock()
	n, _ := s.nodeByID(id)
	covered, err := s.hasRange(id, 0, n.Size)
	s.mu.Unlock()
	if err != nil || !covered || n.Complete {
		t.Fatalf("fragmented state: covered=%v complete=%v err=%v", covered, n.Complete, err)
	}
}

func TestLargeReadRejectsChangedSnapshotBeforePublishing(t *testing.T) {
	for _, change := range []string{"path", "size", "generation", "hash", "remote-size", "remote-hash", "remote-deleted"} {
		t.Run(change, func(t *testing.T) {
			s, b, id := newLargeReadFixture(t, 1<<30)
			b.cutoff = 0
			b.gate = make(chan struct{})
			b.entered = make(chan struct{})
			done := make(chan error, 1)
			go func() { _, err := s.readAt(id, make([]byte, 4096), 0); done <- err }()
			select {
			case <-b.entered:
			case <-time.After(3 * time.Second):
				t.Fatal("not reading")
			}
			s.mu.Lock()
			var err error
			switch change {
			case "path":
				_, err = s.db.Exec(`UPDATE nodes SET name='renamed.bin' WHERE id=?`, id)
			case "size":
				_, err = s.db.Exec(`UPDATE nodes SET size=size+1 WHERE id=?`, id)
			case "generation":
				_, err = s.db.Exec(`UPDATE nodes SET generation=generation+1 WHERE id=?`, id)
			case "hash":
				v := b.version
				v.Hash = "changed"
				_, err = s.db.Exec(`UPDATE nodes SET base=? WHERE id=?`, encode(v), id)
			case "remote-size":
				b.mu.Lock()
				b.version.Size++
				b.mu.Unlock()
			case "remote-hash":
				// Both hashes present and different must conflict, even with
				// identical weak timestamps and sizes.
				b.mu.Lock()
				b.version.Hash = "changed"
				b.mu.Unlock()
				v := remote.Version{Exists: true, Size: 1 << 30, ModTime: 1, Hash: "original"}
				_, err = s.db.Exec(`UPDATE nodes SET base=? WHERE id=?`, encode(v), id)
			case "remote-deleted":
				b.mu.Lock()
				b.version.Exists = false
				b.mu.Unlock()
			}
			s.mu.Unlock()
			if err != nil {
				t.Fatal(err)
			}
			close(b.gate)
			select {
			case err := <-done:
				if !errors.Is(err, remote.ErrConflict) {
					t.Fatalf("changed snapshot accepted: %v", err)
				}
			case <-time.After(3 * time.Second):
				t.Fatal("read stuck")
			}
			s.mu.Lock()
			covered, err := s.hasRange(id, 0, 4096)
			s.mu.Unlock()
			if err != nil || covered {
				t.Fatalf("unverified bytes published: covered=%v err=%v", covered, err)
			}
		})
	}
}

func TestLargeReadWeakSameSizeSequentialUsesSingleHandle(t *testing.T) {
	s, b, id := newLargeReadFixture(t, 80<<20)
	largeReadCheck(t, s, id, 0, 'a')
	b.mu.Lock()
	b.value = 'z'
	b.mu.Unlock()
	for position := int64(1 << 20); position < 80<<20; position += 1 << 20 {
		largeReadCheck(t, s, id, position, 'a')
	}
	waitLargeRead(t, func() bool { s.mu.Lock(); defer s.mu.Unlock(); n, _ := s.nodeByID(id); return n.Complete })
	b.mu.Lock()
	defer b.mu.Unlock()
	if len(b.calls) != 1 || b.read != 80<<20 {
		t.Fatalf("coherent stream reopened: calls=%+v read=%d", b.calls, b.read)
	}
}

func TestLargeReadCloseCancelsConcurrentWaiters(t *testing.T) {
	for iteration := 0; iteration < 8; iteration++ {
		s, b, id := newLargeReadFixture(t, 10<<30)
		b.cutoff = 0
		b.gate = make(chan struct{})
		b.entered = make(chan struct{})
		var readers sync.WaitGroup
		for i := 0; i < 4; i++ {
			readers.Add(1)
			go func() { defer readers.Done(); _, _ = s.readAt(id, make([]byte, 4096), 0) }()
		}
		select {
		case <-b.entered:
		case <-time.After(3 * time.Second):
			t.Fatal("not reading")
		}
		if err := s.Close(); err != nil {
			t.Fatal(err)
		}
		done := make(chan struct{})
		go func() { readers.Wait(); close(done) }()
		select {
		case <-done:
		case <-time.After(3 * time.Second):
			t.Fatal("waiters survived close")
		}
		if s.downloadReserved.Load() != 0 {
			t.Fatal("reservation leaked")
		}
	}
}

func TestLargeReadBudgetPauseAndForegroundPreemption(t *testing.T) {
	s, b, id := newLargeReadFixture(t, 10<<30)
	s.opts.ReadAheadBytes = 8 << 20
	s.opts.CacheBytes = 8 << 20
	b.cutoff = 1 << 20
	b.gate = make(chan struct{})
	b.entered = make(chan struct{})
	largeReadCheck(t, s, id, 0, 'a')
	select {
	case <-b.entered:
	case <-time.After(3 * time.Second):
		t.Fatal("not reading speculative window")
	}
	if reserved := s.downloadReserved.Load(); reserved <= 0 || reserved > 8<<20 {
		t.Fatalf("unbounded reservation: %d", reserved)
	}
	s.paused.Store(true)
	close(b.gate)
	waitLargeRead(t, func() bool { return s.downloadReserved.Load() == 0 })
	b.mu.Lock()
	before := b.read
	b.mu.Unlock()
	// The first in-flight segment may finish, then pause prevents speculation.
	time.Sleep(20 * time.Millisecond)
	b.mu.Lock()
	after := b.read
	b.mu.Unlock()
	if before != after || after > 8<<20 {
		t.Fatalf("paused read continued: before=%d after=%d", before, after)
	}
	s.mu.Lock()
	other := insertMetadataTestNode(t, s, 1, "other.bin", false)
	_, err := s.db.Exec(`UPDATE nodes SET size=?,complete=0,base=? WHERE id=?`, 10<<30, encode(b.version), other)
	s.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	// A different foreground file takes the single slot from the idle handle.
	largeReadCheck(t, s, other, (10<<30)-4096, 'a')
	largeReadCheck(t, s, id, 0, 'a')
	if !s.online.Load() {
		t.Fatal("preemption disconnected unrelated reads")
	}
}

func TestLargeReadUploadConcurrencyDoesNotFragmentSequentialCommits(t *testing.T) {
	s, b, id := newLargeReadFixture(t, 64<<20)
	s.opts.ReadAheadBytes = 64 << 20
	s.opts.Transfers = 16
	var commits atomic.Int64
	s.opts.Failpoint = func(point string) {
		if point == "after-download-fsync" {
			commits.Add(1)
		}
	}
	largeReadCheck(t, s, id, 0, 'a')
	// Unused upload slots must not shrink this reader to a 16 MiB window:
	// the whole 64 MiB file fits its budget without further consumer demand.
	waitLargeRead(t, func() bool {
		s.mu.Lock()
		defer s.mu.Unlock()
		n, err := s.nodeByID(id)
		return err == nil && n.Complete
	})
	if count := commits.Load(); count != 5 {
		t.Fatalf("64 MiB must retain the first 1 MiB and four bounded commits, got %d", count)
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if len(b.calls) != 1 || b.read != 64<<20 {
		t.Fatalf("sequential read restarted or fetched extra bytes: calls=%+v bytes=%d", b.calls, b.read)
	}
}

func TestLargeReadENOSPCReleasesReservation(t *testing.T) {
	s, b, id := newLargeReadFixture(t, 1<<30)
	s.opts.MinFreeBytes = 1 << 62
	if _, err := s.readAt(id, make([]byte, 4096), 0); !errors.Is(err, syscall.ENOSPC) {
		t.Fatalf("expected ENOSPC: %v", err)
	}
	waitLargeRead(t, func() bool { return s.downloadReserved.Load() == 0 })
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.read != 0 {
		t.Fatalf("download read without reservation: %d", b.read)
	}
}

func TestLargeReadFileReadCloseAndStoreCancel(t *testing.T) {
	s, b, id := newLargeReadFixture(t, 10<<30)
	b.cutoff = 0
	b.gate = make(chan struct{})
	b.entered = make(chan struct{})
	f, err := s.Open("large.bin")
	if err != nil {
		t.Fatal(err)
	}
	read := make(chan error, 1)
	go func() { _, err := f.ReadAt(make([]byte, 4096), 0); read <- err }()
	select {
	case <-b.entered:
	case <-time.After(3 * time.Second):
		t.Fatal("not reading")
	}
	closed := make(chan error, 1)
	go func() { closed <- f.Close() }()
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}
	for _, done := range []chan error{read, closed} {
		select {
		case <-done:
		case <-time.After(3 * time.Second):
			t.Fatal("read/close race hung")
		}
	}
	if _, err := f.ReadAt(make([]byte, 4096), 0); !errors.Is(err, os.ErrClosed) {
		t.Fatalf("closed file read: %v", err)
	}
	s.mu.Lock()
	_, inuse := s.inuse[id]
	s.mu.Unlock()
	if inuse {
		t.Fatal("file close leaked inuse")
	}
}

// The reference is the previous continuous path with the same 1 MiB initial
// commit and 16 MiB segments. This isolates local pipeline cost, not SFTP RTT.
func BenchmarkLargeRead64MiB(b *testing.B) {
	for _, mode := range []string{"continuous-reference", "progressive"} {
		b.Run(mode, func(b *testing.B) {
			s := newMetadataTestStore(b)
			backend := &largeReadBackend{version: remote.Version{Exists: true, Size: 64 << 20, ModTime: 1}, value: 'a'}
			s.opts.ReadAheadBytes = 64 << 20
			s.opts.Transfers = 1
			s.backend = backend
			s.online.Store(true)
			s.mu.Lock()
			id := insertMetadataTestNode(b, s, 1, "bench.bin", false)
			_, err := s.db.Exec(`UPDATE nodes SET size=?,complete=0,base=? WHERE id=?`, 64<<20, encode(backend.version), id)
			s.mu.Unlock()
			if err != nil {
				b.Fatal(err)
			}
			data := make([]byte, 128<<10)
			b.SetBytes(64 << 20)
			b.ResetTimer()
			for iteration := 0; iteration < b.N; iteration++ {
				b.StopTimer()
				s.mu.Lock()
				err := s.evictNode(&Node{ID: id, Size: 64 << 20})
				s.mu.Unlock()
				if err != nil {
					b.Fatal(err)
				}
				b.StartTimer()
				if mode == "continuous-reference" {
					if err := s.ensureContinuousProgress(id, false, func(int64) {}); err != nil {
						b.Fatal(err)
					}
				}
				for offset := int64(0); offset < 64<<20; offset += int64(len(data)) {
					if _, err := s.readAt(id, data, offset); err != nil {
						b.Fatal(err)
					}
				}
			}
			b.StopTimer()
		})
	}
}

func TestLargeReadFullRequestRevalidatesFragmentedCoverage(t *testing.T) {
	s, b, id := newLargeReadFixture(t, 80<<20)
	// Two separately validated weak ranges can cover the file; only an
	// explicit coherent full request is allowed to turn that into complete.
	if err := s.ensureSegment(id, 0, 16<<20); err != nil {
		t.Fatal(err)
	}
	b.mu.Lock()
	b.value = 'z'
	b.mu.Unlock()
	if err := s.ensureRange(id, 16<<20, 64<<20); err != nil {
		t.Fatal(err)
	}
	s.mu.Lock()
	n, _ := s.nodeByID(id)
	covered, err := s.hasRange(id, 0, n.Size)
	s.mu.Unlock()
	if err != nil || !covered || n.Complete {
		t.Fatalf("fragmented coverage: covered=%v complete=%v err=%v", covered, n.Complete, err)
	}
	if err := s.ensureRange(id, 0, n.Size); err != nil {
		t.Fatal(err)
	}
	largeReadCheck(t, s, id, 0, 'z')
	s.mu.Lock()
	n, _ = s.nodeByID(id)
	s.mu.Unlock()
	if !n.Complete {
		t.Fatal("coherent full request stayed incomplete")
	}
}

func TestLargeReadThrottleKeepsTransportOnline(t *testing.T) {
	s, _, _ := newLargeReadFixture(t, 1<<30)
	for _, status := range []int{429, 503} {
		s.remoteFailure(errors.Join(&remote.ThrottleError{StatusCode: status, RetryAfter: time.Second}))
		if !s.online.Load() || s.blocked.Load() || s.paused.Load() {
			t.Fatalf("explicit overload changed transport state: %d", status)
		}
	}
	s.remoteFailure(remote.ErrOffline)
	if s.online.Load() {
		t.Fatal("actual network failure left store online")
	}
}

func TestLargeReadNonzeroSequentialStaysInBoundedHandle(t *testing.T) {
	s, b, id := newLargeReadFixture(t, 10<<30)
	start := int64(7 << 30)
	for offset := start; offset < start+(8<<20); offset += 128 << 10 {
		largeReadCheck(t, s, id, offset, 'a')
	}
	s.cancelReadAhead(id)
	waitLargeRead(t, func() bool { s.readAheadMu.Lock(); defer s.readAheadMu.Unlock(); return len(s.readAhead) == 0 })
	b.mu.Lock()
	defer b.mu.Unlock()
	if len(b.calls) != 1 || b.calls[0].offset != start || b.calls[0].length > 16<<20 || b.read > 16<<20 {
		t.Fatalf("nonzero sequential reopened/unbounded: calls=%+v read=%d", b.calls, b.read)
	}
}

func TestLargeReadKnownHashMismatchCannotComplete(t *testing.T) {
	for _, full := range []bool{false, true} {
		t.Run(map[bool]string{false: "progressive", true: "explicit-full"}[full], func(t *testing.T) {
			s, b, id := newLargeReadFixture(t, 32<<20)
			v := b.version
			v.Hash = "known-wrong-hash"
			s.mu.Lock()
			_, err := s.db.Exec(`UPDATE nodes SET base=? WHERE id=?`, encode(v), id)
			s.mu.Unlock()
			if err != nil {
				t.Fatal(err)
			}
			if full {
				err = s.ensureRange(id, 0, 32<<20)
			} else {
				for offset := int64(0); offset < 32<<20; offset += 1 << 20 {
					_, err = s.readAt(id, make([]byte, 4096), offset)
					if err != nil {
						break
					}
				}
			}
			if !errors.Is(err, remote.ErrConflict) {
				t.Fatalf("known hash ignored: %v", err)
			}
			s.mu.Lock()
			n, _ := s.nodeByID(id)
			s.mu.Unlock()
			if n.Complete {
				t.Fatal("wrong hash marked complete")
			}
		})
	}
}

func TestLargeReadDistantConcurrentForegroundDoesNotCancelWaiter(t *testing.T) {
	s, b, id := newLargeReadFixture(t, 10<<30)
	b.cutoff = 0
	b.gate = make(chan struct{})
	b.entered = make(chan struct{})
	prefix := make(chan error, 1)
	go func() { _, err := s.readAt(id, make([]byte, 4096), 0); prefix <- err }()
	select {
	case <-b.entered:
	case <-time.After(3 * time.Second):
		t.Fatal("not reading")
	}
	tail := make(chan error, 1)
	go func() { _, err := s.readAt(id, make([]byte, 4096), (10<<30)-4096); tail <- err }()
	// The tail must not kill a foreground request that has not obtained its
	// prefix yet. Once that request returns, it can preempt speculation.
	select {
	case err := <-prefix:
		t.Fatalf("foreground prefix cancelled: %v", err)
	case <-time.After(20 * time.Millisecond):
	}
	close(b.gate)
	for _, result := range []chan error{prefix, tail} {
		select {
		case err := <-result:
			if err != nil {
				t.Fatal(err)
			}
		case <-time.After(3 * time.Second):
			t.Fatal("foreground requests did not finish")
		}
	}
}
