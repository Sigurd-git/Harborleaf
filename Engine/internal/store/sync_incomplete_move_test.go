package store_test

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/Sigurd-git/cloudmount/engine/internal/remote"
	"github.com/Sigurd-git/cloudmount/engine/internal/store"
)

// Reproduces a legacy backend which reports a vanished source as os.ErrNotExist
// after a successful Stat. Only the original move fails; preservation uploads
// use the shared backend unchanged.
type missingMoveBackend struct {
	*memoryBackend
	source   string
	attempts atomic.Int64
}

func (b *missingMoveBackend) Move(ctx context.Context, source, destination string, expected *remote.Version) error {
	if source == b.source {
		b.attempts.Add(1)
		return os.ErrNotExist
	}
	return b.memoryBackend.Move(ctx, source, destination, expected)
}

func TestStoreHistoricalUnlinkedMoveVerifyPreservesCompleteLocalContent(t *testing.T) {
	for _, size := range []int{49, 4096} {
		for _, sourceMissing := range []bool{false, true} {
			t.Run(fmt.Sprintf("size=%d/sourceMissing=%v", size, sourceMissing), func(t *testing.T) {
				baseline := strings.Repeat("x", size)
				b := newMemoryBackend(false)
				const source = "documents/original.txt"
				const destination = "documents/original.txt.sb-backup"
				b.seed(source, baseline, false)
				h := newStoreHarness(t, b)
				requireRead(t, h.store, source, baseline)
				// Keep acknowledged journal bytes as well as the complete base.
				f, err := h.store.OpenFile(source, os.O_RDWR, 0600)
				if err != nil {
					t.Fatal(err)
				}
				if _, err := f.Write([]byte("LOCAL!")); err != nil {
					f.Close()
					t.Fatal(err)
				}
				if err := f.Close(); err != nil {
					t.Fatal(err)
				}
				if err := h.store.Rename(source, destination); err != nil {
					t.Fatal(err)
				}
				if err := h.store.Remove(destination); err != nil {
					t.Fatal(err)
				}
				var move store.Operation
				for _, op := range requireStatus(t, h.store).Transfers {
					if op.Kind == "move" {
						move = op
					}
				}
				if move.ID == "" {
					t.Fatal("missing historical move fixture")
				}
				if err := h.store.Close(); err != nil {
					t.Fatal(err)
				}
				h.store = nil
				db, err := sql.Open("sqlite3", filepath.Join(h.opts.Path, "state.sqlite"))
				if err != nil {
					t.Fatal(err)
				}
				_, updateErr := db.Exec(`UPDATE ops SET state='verify',tries=16,error='file does not exist',available=0 WHERE id=?`, move.ID)
				closeErr := db.Close()
				if updateErr != nil || closeErr != nil {
					t.Fatalf("historical fixture: update=%v close=%v", updateErr, closeErr)
				}
				if sourceMissing {
					b.mu.Lock()
					delete(b.entries, source)
					b.mu.Unlock()
				}
				backend := &missingMoveBackend{memoryBackend: b, source: source}
				h.open()
				if err := h.store.Start(func(ctx context.Context) (remote.Backend, error) {
					if _, err := b.factory(ctx); err != nil {
						return nil, err
					}
					return backend, nil
				}); err != nil {
					t.Fatal(err)
				}
				h.replay()
				status := waitConflictSettled(t, h.store, 1)
				if op := status.Transfers[0]; op.ID != move.ID || op.State != "conflict" || !strings.Contains(op.Error, "完整本地内容已保留") {
					t.Fatalf("historical move still retries or loses explanation: %+v", op)
				}
				expectedAttempts := int64(1)
				if sourceMissing {
					expectedAttempts = 0
				}
				if count := backend.attempts.Load(); count != expectedAttempts {
					t.Fatalf("old move retried %d times; want %d", count, expectedAttempts)
				}
				copyPath := conflictPathFor(move)
				local := "LOCAL!" + baseline[6:]
				requireRead(t, h.store, copyPath, local)
				requireRemote(t, b, copyPath, local)
				if _, exists := b.contents(destination); exists {
					t.Fatal("recovery replayed an abandoned move/delete destination")
				}
				if !sourceMissing {
					requireRemote(t, b, source, baseline)
				}
				for _, call := range b.mutations() {
					if call.kind != "put" || call.source != copyPath {
						t.Fatalf("old chain mutated the remote namespace: %+v", call)
					}
				}
				if err := h.store.Resolve(move.ID, "keepRemote"); err != nil {
					t.Fatal(err)
				}
				if status := requireSettled(t, h.store); status.Conflicts != 0 {
					t.Fatalf("historical chain remains blocked: %+v", status)
				}
				if err := h.store.Pause(true); err != nil {
					t.Fatal(err)
				}
				h.offline()
				h.reopen()
				requireRead(t, h.store, copyPath, local)
			})
		}
	}
}

func TestStoreIncompleteMoveConflictKeepRemoteResumesRecreation(t *testing.T) {
	for _, fixture := range []struct {
		name    string
		weak    bool
		partial bool
	}{
		{"missing-hash-no-cache", true, false},
		{"missing-hash-partial-journal", true, true},
		{"changed-source-partial-journal", false, true},
	} {
		t.Run(fixture.name, func(t *testing.T) {
			baseline := strings.Repeat("baseline", 8)
			b := newMemoryBackend(fixture.weak)
			b.seed("source.bin", baseline, false)
			h := newStoreHarness(t, b)
			oldID, err := h.store.NodeID("source.bin")
			if err != nil {
				t.Fatal(err)
			}
			if err := h.store.Rename("source.bin", "destination.bin"); err != nil {
				t.Fatal(err)
			}
			move := requireStatus(t, h.store).Transfers[0]
			if err := h.store.Rename("destination.bin", "later.bin"); err != nil {
				t.Fatal(err)
			}
			requireWrite(t, h.store, "destination.bin", "new local recreation")
			var recreation store.Operation
			for _, op := range requireStatus(t, h.store).Transfers {
				if op.Kind == "upload" {
					recreation = op
				}
			}
			if recreation.ID == "" || !strings.Contains(recreation.Depends, move.ID) {
				t.Fatalf("recreation does not wait on the move: %+v", recreation)
			}
			// Install a durable unfinished download while Store is closed. This
			// exercises the restart state without bypassing its live update hook.
			if err := h.store.Close(); err != nil {
				t.Fatal(err)
			}
			h.store = nil
			if fixture.partial {
				db, err := sql.Open("sqlite3", filepath.Join(h.opts.Path, "state.sqlite"))
				if err != nil {
					t.Fatal(err)
				}
				tx, err := db.Begin()
				if err != nil {
					db.Close()
					t.Fatal(err)
				}
				for _, query := range []struct {
					statement string
					arguments []any
				}{
					{`UPDATE nodes SET generation=1 WHERE id=?`, []any{oldID}},
					{`INSERT INTO ranges(node,start,end) VALUES(?,0,16)`, []any{oldID}},
					{`INSERT INTO chunks(node,generation,offset,length,data) VALUES(?,1,2,5,?)`, []any{oldID, []byte("LOCAL")}},
				} {
					if _, err := tx.Exec(query.statement, query.arguments...); err != nil {
						tx.Rollback()
						db.Close()
						t.Fatal(err)
					}
				}
				if err := tx.Commit(); err != nil {
					db.Close()
					t.Fatal(err)
				}
				if err := db.Close(); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(filepath.Join(h.opts.Path, "content", fmt.Sprintf("%d.bin", oldID)), []byte(baseline[:16]), 0600); err != nil {
					t.Fatal(err)
				}
			}
			if !fixture.weak {
				b.seed("source.bin", strings.Repeat("external", 8), false)
			}
			b.seed("destination.bin", "external destination", false)
			if fixture.partial {
				// Even identical weak size/mtime at the deterministic copy name
				// cannot authorize filling holes with an unrelated remote version.
				b.seed(conflictPathFor(move), strings.Repeat("occupied", 8), false)
			}
			h.open()
			if err := h.store.Start(b.factory); err != nil {
				t.Fatal(err)
			}
			h.replay()
			status := waitStatus(t, h.store, "actionable incomplete move blocks recreation", func(s store.Status) bool {
				return s.Online && s.Conflicts == 1 && s.Queued == 1 && s.Uploading == 0
			})
			if op := status.Transfers[0]; op.ID != move.ID || op.State != "conflict" || !strings.Contains(op.Error, "尚未完整下载") {
				t.Fatalf("incomplete move is not actionable/explained: %+v", op)
			}
			if len(b.mutations()) != 0 {
				t.Fatalf("blocked recreation or partial copy reached remote: %+v", b.mutations())
			}
			if fixture.partial {
				f, err := h.store.Open(conflictPathFor(move))
				if err != nil {
					t.Fatal(err)
				}
				if _, err := f.Seek(16, io.SeekStart); err != nil {
					f.Close()
					t.Fatal(err)
				}
				_, readErr := f.Read(make([]byte, 1))
				f.Close()
				if !errors.Is(readErr, remote.ErrConflict) {
					t.Fatalf("unrelated remote bytes filled a hole in the partial copy: %v", readErr)
				}
			}
			if err := h.store.Pause(true); err != nil {
				t.Fatal(err)
			}
			h.offline()
			copyPath := conflictPathFor(move)
			checkPartial := func() {
				t.Helper()
				if !fixture.partial {
					if _, err := h.store.Stat(copyPath); !errors.Is(err, os.ErrNotExist) {
						t.Fatalf("uncached file produced a fabricated local copy: %v", err)
					}
					return
				}
				if id, err := h.store.NodeID(copyPath); err != nil || id != oldID {
					t.Fatalf("partial identity changed: id=%d err=%v want=%d", id, err, oldID)
				}
				f, err := h.store.Open(copyPath)
				if err != nil {
					t.Fatal(err)
				}
				defer f.Close()
				buf := make([]byte, 16)
				if _, err := io.ReadFull(f, buf); err != nil || string(buf) != baseline[:2]+"LOCAL"+baseline[7:16] {
					t.Fatalf("committed range/journal lost: bytes=%q err=%v", buf, err)
				}
				if _, err := f.Read(make([]byte, 1)); !errors.Is(err, store.ErrNeedsNetwork) {
					t.Fatalf("hole presented as complete bytes: %v", err)
				}
				if err := h.store.Evict(copyPath); err == nil {
					t.Fatal("preserved partial journal was evictable")
				}
			}
			checkPartial()
			h.reopen()
			checkPartial()
			if err := h.store.Resolve(move.ID, "keepLocal"); err == nil || !strings.Contains(err.Error(), "未完整下载") {
				t.Fatalf("incomplete local choice accepted or unexplained: %v", err)
			}
			if err := h.store.Resolve(move.ID, "keepRemote"); err != nil {
				t.Fatal(err)
			}
			checkPartial()
			h.replay()
			status = waitConflictSettled(t, h.store, 1)
			var replacementConflict store.Operation
			for _, op := range status.Transfers {
				if op.ID == recreation.ID && op.State == "conflict" {
					replacementConflict = op
				}
			}
			if replacementConflict.ID == "" {
				t.Fatalf("new local recreation did not resume safely: %+v", status)
			}
			requireRemote(t, b, "destination.bin", "external destination")
			source := baseline
			if !fixture.weak {
				source = strings.Repeat("external", 8)
			}
			requireRemote(t, b, "source.bin", source)
			if fixture.partial {
				requireRemote(t, b, copyPath, strings.Repeat("occupied", 8))
			}
			requireRead(t, h.store, "destination.bin", "external destination")
			requireRemote(t, b, conflictPathFor(recreation), "new local recreation")
			if err := h.store.Resolve(recreation.ID, "keepRemote"); err != nil {
				t.Fatal(err)
			}
			if status := requireSettled(t, h.store); status.Conflicts != 0 {
				t.Fatalf("resolved chain remains blocked: %+v", status)
			}
			for _, call := range b.mutations() {
				if call.kind != "put" || call.source != conflictPathFor(recreation) {
					t.Fatalf("partial identity mutated external bytes: %+v", call)
				}
			}
			h.offline()
			h.reopen()
			checkPartial()
			requireRead(t, h.store, conflictPathFor(recreation), "new local recreation")
		})
	}
}
