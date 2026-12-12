package store

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	sqlite3 "github.com/mattn/go-sqlite3"
)

func backgroundTestUpload(t *testing.T, s *Store, name, contents string) *Operation {
	t.Helper()
	f, err := s.Create(name)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = f.Write([]byte(contents)); err != nil {
		f.Close()
		t.Fatal(err)
	}
	if err = f.Close(); err != nil {
		t.Fatal(err)
	}
	s.mu.Lock()
	o, err := scanOp(s.db.QueryRow(`SELECT `+opCols+` FROM ops WHERE path=? AND kind='upload' ORDER BY rowid DESC LIMIT 1`, name))
	if err == nil {
		_, err = s.db.Exec(`UPDATE ops SET state='uploading' WHERE id=?`, o.ID)
	}
	s.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	o.State = "uploading"
	return o
}

func TestUploadRetryCoalescingRebuildsSnapshotForNewEdit(t *testing.T) {
	const name, before, after = "edited-during-retry", "initial", "updated"
	s := newMetadataTestStore(t)
	o := backgroundTestUpload(t, s, name, before)
	if err := s.prepareSnapshot(o); err != nil {
		t.Fatal(err)
	}
	s.retry(o, errors.New("preflight interrupted"), false)
	file, err := s.OpenFile(name, os.O_WRONLY, 0600)
	if err != nil {
		t.Fatal(err)
	}
	_, err = file.Write([]byte(after))
	if closeError := file.Close(); err != nil || closeError != nil {
		t.Fatalf("edit during retry: write=%v close=%v", err, closeError)
	}
	s.mu.Lock()
	retry, err := scanOp(s.db.QueryRow(`SELECT `+opCols+` FROM ops WHERE id=?`, o.ID))
	s.mu.Unlock()
	if err != nil || retry.State != "queued" || retry.Generation <= o.Generation {
		t.Fatalf("edit did not coalesce retry: operation=%+v err=%v", retry, err)
	}
	if err = s.prepareSnapshot(retry); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(s.snapshotFile(retry.ID))
	if err != nil || string(data) != after {
		t.Fatalf("snapshot must contain latest acknowledged edit: data=%q err=%v", data, err)
	}
	if err = s.finishUpload(retry, remote.Version{Exists: true, Size: retry.Size, Hash: retry.Hash}); err != nil {
		t.Fatal(err)
	}
	file, err = s.Open(name)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	if data, err = io.ReadAll(file); err != nil || string(data) != after {
		t.Fatalf("upload completion lost acknowledged edit: data=%q err=%v", data, err)
	}
}

func TestStoreReopenDiscardsStaleUncommittedUploadSnapshot(t *testing.T) {
	s := newMetadataTestStore(t)
	for _, state := range []string{"queued", "retry", "verify", "uploading"} {
		o := backgroundTestUpload(t, s, state, "initial")
		if err := s.prepareSnapshot(o); err != nil {
			t.Fatal(err)
		}
		if state == "queued" || state == "retry" {
			s.retry(o, errors.New("preflight interrupted"), false)
			if _, err := s.writeAt(o.Node, []byte("updated"), 0); err != nil {
				t.Fatal(err)
			}
		}
		s.mu.Lock()
		// Reproduce the old coalescer retaining a hash for the previous bytes.
		_, err := s.db.Exec(`UPDATE ops SET state=?,hash=? WHERE id=?`, state, o.Hash, o.ID)
		s.mu.Unlock()
		if err != nil {
			t.Fatal(err)
		}
	}
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}
	s, err := Open(s.opts)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	for _, initial := range []string{"queued", "retry", "verify", "uploading"} {
		s.mu.Lock()
		o, err := scanOp(s.db.QueryRow(`SELECT `+opCols+` FROM ops WHERE path=?`, initial))
		s.mu.Unlock()
		if err != nil {
			t.Fatal(err)
		}
		verify := initial == "verify" || initial == "uploading"
		if (o.Hash != "") != verify || (o.State == "verify") != verify {
			t.Fatalf("reopen mishandled %s snapshot: hash=%q state=%s", initial, o.Hash, o.State)
		}
		if !verify {
			if err := s.prepareSnapshot(o); err != nil {
				t.Fatal(err)
			}
			if data, err := os.ReadFile(s.snapshotFile(o.ID)); err != nil || string(data) != "updated" {
				t.Fatalf("%s reused stale bytes after restart: data=%q err=%v", initial, data, err)
			}
		}
	}
}

func TestStoreReopenKeepsRetrySnapshotBeforeDependentOperation(t *testing.T) {
	for _, action := range []string{"edit", "replace", "remove"} {
		t.Run(action, func(t *testing.T) {
			s := newMetadataTestStore(t)
			first := backgroundTestUpload(t, s, "file", "first")
			if err := s.prepareSnapshot(first); err != nil {
				t.Fatal(err)
			}
			// While the first upload is in preflight, a second operation
			// must wait for its original bytes and remote comparison baseline.
			switch action {
			case "edit":
				if _, err := s.writeAt(first.Node, []byte("F"), 0); err != nil {
					t.Fatal(err)
				}
			case "replace":
				f, err := s.Create("tmp")
				if err != nil {
					t.Fatal(err)
				}
				_, err = f.Write([]byte("replacement"))
				if err = errors.Join(err, f.Close()); err != nil {
					t.Fatal(err)
				}
				if err := s.Rename("tmp", "file"); err != nil {
					t.Fatal(err)
				}
			case "remove":
				if err := s.Remove("file"); err != nil {
					t.Fatal(err)
				}
			}
			s.retry(first, errors.New("preflight interrupted"), false)
			if err := s.Close(); err != nil {
				t.Fatal(err)
			}
			s, err := Open(s.opts)
			if err != nil {
				t.Fatal(err)
			}
			defer s.Close()
			retry, err := scanOp(s.db.QueryRow(`SELECT `+opCols+` FROM ops WHERE id=?`, first.ID))
			if err != nil {
				t.Fatal(err)
			}
			if err := s.prepareSnapshot(retry); err != nil {
				t.Fatal(err)
			}
			if retry.Hash != first.Hash || retry.Generation != first.Generation {
				t.Fatalf("retry absorbed a later edit: first=%+v retry=%+v", first, retry)
			}
			v := remote.Version{Exists: true, Size: retry.Size, Hash: retry.Hash}
			if err := s.finishUpload(retry, v); err != nil {
				t.Fatal(err)
			}
			next, err := scanOp(s.db.QueryRow(`SELECT `+opCols+` FROM ops WHERE state='queued' AND instr(depends,?)>0`, first.ID))
			if err != nil || next.Base != v {
				t.Fatalf("dependent operation did not inherit the first upload: next=%+v err=%v", next, err)
			}
			if action == "remove" {
				if next.Kind != "delete" {
					t.Fatalf("missing dependent deletion: %+v", next)
				}
				return
			}
			if err := s.prepareSnapshot(next); err != nil {
				t.Fatal(err)
			}
			want := "First"
			if action == "replace" {
				want = "replacement"
			}
			if data, err := os.ReadFile(s.snapshotFile(next.ID)); err != nil || string(data) != want {
				t.Fatalf("dependent upload: data=%q want=%q err=%v", data, want, err)
			}
		})
	}
}

func backgroundTestCommitHook(t *testing.T, s *Store, hook func() int) {
	t.Helper()
	s.mu.Lock()
	defer s.mu.Unlock()
	connection, err := s.db.Conn(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	defer connection.Close()
	if err := connection.Raw(func(raw any) error {
		raw.(*sqlite3.SQLiteConn).RegisterCommitHook(hook)
		return nil
	}); err != nil {
		t.Fatal(err)
	}
}

func backgroundTestResult(t *testing.T, result <-chan error) error {
	t.Helper()
	select {
	case err := <-result:
		return err
	case <-time.After(4 * time.Second):
		t.Fatal("background commit did not finish")
		return nil
	}
}

func TestBackgroundCommitQueueBatchesBoundedRequestsAndDrains(t *testing.T) {
	s := newMetadataTestStore(t)
	o := backgroundTestUpload(t, s, "queued", "acknowledged bytes")
	var commits atomic.Int64
	backgroundTestCommitHook(t, s, func() int { commits.Add(1); return 0 })
	entered, release := make(chan struct{}), make(chan struct{})
	var once sync.Once
	t.Cleanup(func() { once.Do(func() { close(release) }) })
	s.opts.Failpoint = func(name string) {
		if name == "before-snapshot-commit" && commits.Load() == 0 {
			close(entered)
			<-release
		}
	}
	first := &backgroundCommit{kind: commitSnapshot, operation: *o, result: make(chan error, 1)}
	if err := s.backgroundCommits.enqueue(first); err != nil {
		t.Fatal(err)
	}
	select {
	case <-entered:
	case <-time.After(4 * time.Second):
		t.Fatal("first transaction did not reach its commit boundary")
	}
	// Hold one in-flight batch, fill the bounded channel, and then close it.
	// The remaining 128 requests must drain in two batches of at most 64.
	requests := make([]*backgroundCommit, backgroundCommitCapacity)
	for i := range requests {
		operation := *o
		operation.Hash = fmt.Sprintf("snapshot-%03d", i)
		requests[i] = &backgroundCommit{kind: commitSnapshot, operation: operation, result: make(chan error, 1)}
		if err := s.backgroundCommits.enqueue(requests[i]); err != nil {
			t.Fatal(err)
		}
	}
	select {
	case err := <-first.result:
		t.Fatalf("request returned before FULL commit: %v", err)
	default:
	}
	closed := make(chan struct{})
	go func() { s.backgroundCommits.close(); close(closed) }()
	once.Do(func() { close(release) })
	if err := backgroundTestResult(t, first.result); err != nil {
		t.Fatal(err)
	}
	for _, request := range requests {
		if err := backgroundTestResult(t, request.result); err != nil {
			t.Fatal(err)
		}
	}
	select {
	case <-closed:
	case <-time.After(4 * time.Second):
		t.Fatal("closed queue failed to drain")
	}
	if commits.Load() != 3 {
		t.Fatalf("129 requests used %d FULL commits; want 1+64+64", commits.Load())
	}
	if err := s.backgroundCommits.enqueue(first); err == nil {
		t.Fatal("closed committer accepted a new request")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	var hash string
	if err := s.db.QueryRow(`SELECT hash FROM ops WHERE id=?`, o.ID).Scan(&hash); err != nil || hash != "snapshot-127" {
		t.Fatalf("drain lost request order: hash=%q err=%v", hash, err)
	}
}

func TestBackgroundSnapshotCommitFailureRetriesMetadataBeforeReuse(t *testing.T) {
	s := newMetadataTestStore(t)
	o := backgroundTestUpload(t, s, "snapshot", "durable acknowledged journal")
	var after atomic.Int64
	s.opts.Failpoint = func(name string) {
		if name == "after-snapshot-commit" {
			after.Add(1)
		}
	}
	backgroundTestCommitHook(t, s, func() int { return 1 })
	if err := s.prepareSnapshot(o); err == nil {
		t.Fatal("rejected snapshot commit succeeded")
	}
	if o.Hash != "" || after.Load() != 0 {
		t.Fatalf("failed commit published reusable hash or after-commit fault: hash=%q after=%d", o.Hash, after.Load())
	}
	if data, err := os.ReadFile(s.snapshotFile(o.ID)); err != nil || string(data) != "durable acknowledged journal" {
		t.Fatalf("failed SQL lost durable snapshot: data=%q err=%v", data, err)
	}
	var commits atomic.Int64
	backgroundTestCommitHook(t, s, func() int { commits.Add(1); return 0 })
	if err := s.prepareSnapshot(o); err != nil {
		t.Fatal(err)
	}
	s.mu.Lock()
	persisted, err := scanOp(s.db.QueryRow(`SELECT `+opCols+` FROM ops WHERE id=?`, o.ID))
	s.mu.Unlock()
	if err != nil || o.Hash == "" || persisted.Hash != o.Hash || commits.Load() != 1 || after.Load() != 1 {
		t.Fatalf("retry bypassed metadata commit: op=%+v persisted=%+v commits=%d after=%d err=%v", o, persisted, commits.Load(), after.Load(), err)
	}
	if err := s.prepareSnapshot(o); err != nil || commits.Load() != 1 {
		t.Fatalf("committed snapshot was not reusable: err=%v commits=%d", err, commits.Load())
	}
}

func TestBackgroundMixedBatchRollbackAndNewerGeneration(t *testing.T) {
	for _, failure := range []string{"statement", "commit"} {
		t.Run(failure, func(t *testing.T) {
			s := newMetadataTestStore(t)
			first := backgroundTestUpload(t, s, "first", "first snapshot")
			second := backgroundTestUpload(t, s, "second", "second snapshot")
			if err := s.prepareSnapshot(first); err != nil {
				t.Fatal(err)
			}
			if err := s.prepareSnapshot(second); err != nil {
				t.Fatal(err)
			}
			f, err := s.OpenFile("first", os.O_WRONLY, 0600)
			if err != nil {
				t.Fatal(err)
			}
			if _, err := f.Write([]byte("newer")); err != nil {
				f.Close()
				t.Fatal(err)
			}
			f.Close()
			if err := os.Rename(s.snapshotFile(first.ID), s.content(first.Node)); err != nil {
				t.Fatal(err)
			}
			if err := syncDirectory(filepath.Dir(s.content(first.Node))); err != nil {
				t.Fatal(err)
			}
			v := remote.Version{Exists: true, Size: first.Size, Hash: first.Hash, ETag: "uploaded"}
			batch := []*backgroundCommit{{kind: commitSnapshot, operation: *second}, {kind: commitUpload, operation: *first, version: v}}
			s.mu.Lock()
			// The second immutable file is ready, but its SQL is still pending.
			_, err = s.db.Exec(`UPDATE ops SET hash='' WHERE id=?`, second.ID)
			if err == nil {
				_, err = s.db.Exec(`INSERT INTO ranges(node,start,end) VALUES(?,0,?)`, first.Node, first.Size)
			}
			if err == nil && failure == "statement" {
				_, err = s.db.Exec(`CREATE TEMP TRIGGER reject_finish BEFORE UPDATE OF state ON ops WHEN NEW.state='done' BEGIN SELECT RAISE(ABORT,'controlled finish failure'); END`)
			}
			s.mu.Unlock()
			if err != nil {
				t.Fatal(err)
			}
			if failure == "commit" {
				backgroundTestCommitHook(t, s, func() int { return 1 })
			}
			if err := s.commitBackgroundBatch(batch); err == nil {
				t.Fatal("failed mixed batch succeeded")
			}
			s.mu.Lock()
			var hash, state string
			var oldChunks, ranges int
			err = s.db.QueryRow(`SELECT hash FROM ops WHERE id=?`, second.ID).Scan(&hash)
			if err == nil {
				err = s.db.QueryRow(`SELECT state FROM ops WHERE id=?`, first.ID).Scan(&state)
			}
			if err == nil {
				err = s.db.QueryRow(`SELECT count(*) FROM chunks WHERE node=? AND generation<=?`, first.Node, first.Generation).Scan(&oldChunks)
			}
			if err == nil {
				err = s.db.QueryRow(`SELECT count(*) FROM ranges WHERE node=?`, first.Node).Scan(&ranges)
			}
			n, nodeErr := s.nodeByID(first.Node)
			s.mu.Unlock()
			if err != nil || nodeErr != nil || hash != "" || state != "uploading" || oldChunks == 0 || ranges != 1 || n.Base.Exists {
				t.Fatalf("failed batch partially committed: hash=%q state=%s oldChunks=%d ranges=%d node=%+v err=%v nodeErr=%v", hash, state, oldChunks, ranges, n, err, nodeErr)
			}
			if failure == "statement" {
				s.mu.Lock()
				_, err = s.db.Exec(`DROP TRIGGER reject_finish`)
				s.mu.Unlock()
				if err != nil {
					t.Fatal(err)
				}
			}
			var commits atomic.Int64
			backgroundTestCommitHook(t, s, func() int { commits.Add(1); return 0 })
			if err := s.commitBackgroundBatch(batch); err != nil {
				t.Fatal(err)
			}
			s.mu.Lock()
			var newerChunks int
			err = s.db.QueryRow(`SELECT count(*) FROM chunks WHERE node=? AND generation>?`, first.Node, first.Generation).Scan(&newerChunks)
			pending, pendingErr := scanOp(s.db.QueryRow(`SELECT `+opCols+` FROM ops WHERE node=? AND state='queued'`, first.Node))
			s.mu.Unlock()
			if err != nil || pendingErr != nil || newerChunks == 0 || pending.Generation <= first.Generation || pending.Base != v || commits.Load() != 1 {
				t.Fatalf("batch lost newer generation or did not share commit: chunks=%d pending=%+v commits=%d err=%v pendingErr=%v", newerChunks, pending, commits.Load(), err, pendingErr)
			}
			reader, err := s.Open("first")
			if err != nil {
				t.Fatal(err)
			}
			data, err := io.ReadAll(reader)
			reader.Close()
			if err != nil || string(data) != "newer snapshot" {
				t.Fatalf("batch completion lost acknowledged newer bytes: data=%q err=%v", data, err)
			}
		})
	}
}

func TestBackgroundSnapshotFailedRebuildDoesNotReuseStaleStoredHash(t *testing.T) {
	s := newMetadataTestStore(t)
	o := backgroundTestUpload(t, s, "rebuild", "initial snapshot")
	if err := s.prepareSnapshot(o); err != nil {
		t.Fatal(err)
	}
	originalHash, originalGeneration := o.Hash, o.Generation
	if err := os.Remove(s.snapshotFile(o.ID)); err != nil {
		t.Fatal(err)
	}
	f, err := s.OpenFile("rebuild", os.O_WRONLY, 0600)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := f.Write([]byte("changed")); err != nil {
		f.Close()
		t.Fatal(err)
	}
	f.Close()
	backgroundTestCommitHook(t, s, func() int { return 1 })
	if err := s.prepareSnapshot(o); err == nil {
		t.Fatal("failed snapshot rebuild succeeded")
	}
	s.mu.Lock()
	retry, err := scanOp(s.db.QueryRow(`SELECT `+opCols+` FROM ops WHERE id=?`, o.ID))
	s.mu.Unlock()
	if err != nil || retry.Hash != originalHash || retry.Generation != originalGeneration {
		t.Fatalf("fixture did not retain older committed metadata: retry=%+v err=%v", retry, err)
	}
	var commits atomic.Int64
	backgroundTestCommitHook(t, s, func() int { commits.Add(1); return 0 })
	if err := s.prepareSnapshot(retry); err != nil {
		t.Fatal(err)
	}
	if retry.Hash == originalHash || retry.Generation <= originalGeneration || commits.Load() != 1 {
		t.Fatalf("SQLite-loaded retry trusted a mismatching file: retry=%+v originalHash=%s generation=%d commits=%d", retry, originalHash, originalGeneration, commits.Load())
	}
}

func TestBackgroundFinishCommitFailureRetriesAfterBaseRename(t *testing.T) {
	s := newMetadataTestStore(t)
	o := backgroundTestUpload(t, s, "finish", "uploaded bytes")
	if err := s.prepareSnapshot(o); err != nil {
		t.Fatal(err)
	}
	var before, after atomic.Int64
	s.opts.Failpoint = func(name string) {
		if name == "before-upload-commit" {
			before.Add(1)
		}
		if name == "after-upload-commit" {
			after.Add(1)
		}
	}
	backgroundTestCommitHook(t, s, func() int { return 1 })
	v := remote.Version{Exists: true, Size: o.Size, Hash: o.Hash}
	if err := s.finishUpload(o, v); err == nil {
		t.Fatal("rejected finish commit succeeded")
	}
	if _, err := os.Stat(s.snapshotFile(o.ID)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("fixture did not pass the base rename: %v", err)
	}
	if before.Load() != 1 || after.Load() != 0 {
		t.Fatalf("failed finish fault order: before=%d after=%d", before.Load(), after.Load())
	}
	backgroundTestCommitHook(t, s, nil)
	if err := s.finishUpload(o, v); err != nil {
		t.Fatal(err)
	}
	s.mu.Lock()
	var state string
	err := s.db.QueryRow(`SELECT state FROM ops WHERE id=?`, o.ID).Scan(&state)
	s.mu.Unlock()
	if err != nil || state != "done" || before.Load() != 2 || after.Load() != 1 {
		t.Fatalf("finish retry failed: state=%s before=%d after=%d err=%v", state, before.Load(), after.Load(), err)
	}
}

func TestBackgroundCloseWaitsForLateWorkerCommit(t *testing.T) {
	s := newMetadataTestStore(t)
	o := backgroundTestUpload(t, s, "close", "uploaded before shutdown")
	if err := s.prepareSnapshot(o); err != nil {
		t.Fatal(err)
	}
	entered, release := make(chan struct{}), make(chan struct{})
	var once sync.Once
	t.Cleanup(func() { once.Do(func() { close(release) }) })
	s.opts.Failpoint = func(name string) {
		if name == "after-base-rename" {
			close(entered)
			<-release
		}
	}
	result := make(chan error, 1)
	s.wg.Add(1)
	go func() {
		defer s.wg.Done()
		result <- s.finishUpload(o, remote.Version{Exists: true, Size: o.Size, Hash: o.Hash})
	}()
	select {
	case <-entered:
	case <-time.After(4 * time.Second):
		t.Fatal("worker did not reach base rename")
	}
	closed := make(chan error, 1)
	go func() { closed <- s.Close() }()
	select {
	case <-s.ctx.Done():
	case <-time.After(4 * time.Second):
		t.Fatal("Close did not cancel network workers")
	}
	select {
	case err := <-closed:
		t.Fatalf("Close returned before the worker committed: %v", err)
	default:
	}
	once.Do(func() { close(release) })
	if err := backgroundTestResult(t, result); err != nil {
		t.Fatal(err)
	}
	if err := backgroundTestResult(t, closed); err != nil {
		t.Fatal(err)
	}
	reopened, err := Open(s.opts)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()
	reopened.mu.Lock()
	var state string
	err = reopened.db.QueryRow(`SELECT state FROM ops WHERE id=?`, o.ID).Scan(&state)
	reopened.mu.Unlock()
	if err != nil || state != "done" {
		t.Fatalf("Close lost the late finish: state=%s err=%v", state, err)
	}
}

const backgroundCrashExit = 79

func TestBackgroundCommitCrashHelper(t *testing.T) {
	directory := os.Getenv("HARBORLEAF_BACKGROUND_CRASH_DIR")
	if directory == "" {
		t.Skip("subprocess crash fixture")
	}
	s, err := Open(Options{Path: directory, Volume: "00112233-4455-4677-8899-aabbccddeeff", Identity: "background-crash", MinFreeBytes: 1})
	if err != nil {
		t.Fatal(err)
	}
	s.mu.Lock()
	_, err = s.db.Exec(`UPDATE nodes SET enumerated=1 WHERE id=1`)
	s.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	o := backgroundTestUpload(t, s, "crash", "acknowledged content")
	stage := os.Getenv("HARBORLEAF_BACKGROUND_CRASH_STAGE")
	failpoint := func(name string) {
		if name == stage {
			os.Exit(backgroundCrashExit)
		}
	}
	if strings.Contains(stage, "snapshot") {
		s.opts.Failpoint = failpoint
	}
	if err := s.prepareSnapshot(o); err != nil {
		t.Fatal(err)
	}
	s.opts.Failpoint = failpoint
	if err := s.finishUpload(o, remote.Version{Exists: true, Size: o.Size, Hash: o.Hash}); err != nil {
		t.Fatal(err)
	}
	t.Fatalf("fault boundary %q not reached", stage)
}

func TestBackgroundCommitCrashBoundariesPreserveAcknowledgedBytes(t *testing.T) {
	for _, stage := range []string{"before-snapshot-commit", "after-snapshot-commit", "after-base-rename", "before-upload-commit", "after-upload-commit"} {
		t.Run(stage, func(t *testing.T) {
			directory := t.TempDir()
			command := exec.Command(os.Args[0], "-test.run=^TestBackgroundCommitCrashHelper$", "-test.timeout=10s")
			command.Env = append(os.Environ(), "HARBORLEAF_BACKGROUND_CRASH_DIR="+directory, "HARBORLEAF_BACKGROUND_CRASH_STAGE="+stage)
			output, err := command.CombinedOutput()
			var exit *exec.ExitError
			if !errors.As(err, &exit) || exit.ExitCode() != backgroundCrashExit {
				t.Fatalf("crash helper failed: err=%v output=%s", err, output)
			}
			s, err := Open(Options{Path: directory, Volume: "00112233-4455-4677-8899-aabbccddeeff", Identity: "background-crash", MinFreeBytes: 1})
			if err != nil {
				t.Fatal(err)
			}
			defer s.Close()
			f, err := s.Open("crash")
			if err != nil {
				t.Fatal(err)
			}
			data, err := io.ReadAll(f)
			f.Close()
			if err != nil || string(data) != "acknowledged content" {
				t.Fatalf("acknowledged bytes lost across %s: data=%q err=%v", stage, data, err)
			}
			s.mu.Lock()
			o, err := scanOp(s.db.QueryRow(`SELECT ` + opCols + ` FROM ops WHERE path='crash'`))
			var chunks int
			var chunkErr error
			if err == nil {
				chunkErr = s.db.QueryRow(`SELECT count(*) FROM chunks WHERE node=?`, o.Node).Scan(&chunks)
			}
			s.mu.Unlock()
			if err != nil || chunkErr != nil {
				t.Fatalf("recovered queue: %v chunks: %v", err, chunkErr)
			}
			if stage == "before-snapshot-commit" {
				if o.Hash != "" {
					t.Fatalf("uncommitted snapshot hash survived: %q", o.Hash)
				}
			} else if o.Hash == "" {
				t.Fatal("committed snapshot hash disappeared")
			}
			if stage == "after-upload-commit" {
				if o.State != "done" || chunks != 0 {
					t.Fatalf("completed upload not durable: op=%+v chunks=%d", o, chunks)
				}
			} else if o.State != "verify" || chunks == 0 {
				t.Fatalf("unfinished upload lost recovery data: op=%+v chunks=%d", o, chunks)
			}
		})
	}
}
