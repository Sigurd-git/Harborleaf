package store_test

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	"github.com/Sigurd-git/harborleaf/engine/internal/store"
)

func TestStoreWeakMoveDeletePreservesVerifiedHash(t *testing.T) {
	for _, noETag := range []bool{false, true} {
		for _, lostResponse := range []bool{false, true} {
			t.Run(fmt.Sprintf("noETag=%v/lostResponse=%v", noETag, lostResponse), func(t *testing.T) {
				b := newMemoryBackend(true)
				b.noETag = noETag
				files := map[string]string{"document-1.txt": strings.Repeat("d", 41), "._document-1.txt": strings.Repeat("a", 4096)}
				for name, contents := range files {
					b.seed("documents/"+name, contents, false)
				}
				h := newStoreHarness(t, b)
				for name, contents := range files {
					source := "documents/" + name
					requireRead(t, h.store, source, contents)
					backup := source + ".sb-test"
					if err := h.store.Rename(source, backup); err != nil {
						t.Fatal(err)
					}
					if err := h.store.Remove(backup); err != nil {
						t.Fatal(err)
					}
				}
				status := requireStatus(t, h.store)
				for _, operation := range status.Transfers {
					if operation.Base.Hash != digest(files[strings.TrimSuffix(path.Base(operation.Path), ".sb-test")]) {
						t.Fatalf("move/delete lacks downloaded baseline hash: %+v", operation)
					}
					if operation.Kind == "delete" && operation.Depends == "[]" {
						t.Fatalf("delete does not wait on move: %+v", operation)
					}
				}
				if lostResponse {
					b.mu.Lock()
					b.lost["move:documents/document-1.txt"] = 1
					b.mu.Unlock()
				}
				h.replay()
				if lostResponse {
					waitStatus(t, h.store, "move lost response", func(status store.Status) bool {
						for _, operation := range status.Transfers {
							if operation.Kind == "move" && operation.State == "verify" {
								return true
							}
						}
						return false
					})
					h.replay()
				}
				status = requireSettled(t, h.store)
				if status.Conflicts != 0 {
					t.Fatalf("temporary-backup cleanup produced false conflict: %+v", status)
				}
				deletes := 0
				for _, mutation := range b.mutations() {
					if mutation.kind == "delete" {
						deletes++
						original := strings.TrimSuffix(path.Base(mutation.source), ".sb-test")
						if mutation.expected == nil || mutation.expected.Hash != digest(files[original]) {
							t.Fatalf("dependent delete lost verified hash: %+v", mutation)
						}
					}
				}
				if deletes != 2 {
					t.Fatalf("remote backup deletions=%d; want 2", deletes)
				}
			})
		}
	}
}

func TestStoreReplacementSavePreservesVisibleMtimeThroughUploadRefreshAndRestart(t *testing.T) {
	b := newMemoryBackend(true)
	b.noETag = true
	b.seed("documents/document.txt", "original bytes", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "documents/document.txt", "original bytes")
	requireWrite(t, h.store, "documents/save.tmp", "saved replacement bytes")
	if err := h.store.Rename("documents/document.txt", "documents/document.txt.sb-backup"); err != nil {
		t.Fatal(err)
	}
	if err := h.store.Rename("documents/save.tmp", "documents/document.txt"); err != nil {
		t.Fatal(err)
	}
	if err := h.store.Remove("documents/document.txt.sb-backup"); err != nil {
		t.Fatal(err)
	}
	before, err := h.store.Stat("documents/document.txt")
	if err != nil {
		t.Fatal(err)
	}
	h.replay()
	if status := requireSettled(t, h.store); status.Conflicts != 0 {
		t.Fatalf("replacement save produced conflict: %+v", status)
	}
	requireRemote(t, b, "documents/document.txt", "saved replacement bytes")
	checkMtime := func(stage string) {
		t.Helper()
		info, err := h.store.Stat("documents/document.txt")
		if err != nil || !info.ModTime().Equal(before.ModTime()) {
			t.Fatalf("%s changed visible local mtime: before=%v info=%v err=%v", stage, before.ModTime(), info, err)
		}
	}
	checkMtime("finishUpload")
	if err := h.store.Sync("documents"); err != nil {
		t.Fatal(err)
	}
	checkMtime("same-baseline refresh")
	h.offline()
	h.reopen()
	checkMtime("offline restart")
	requireWrite(t, h.store, "documents/document.txt", "offline save")
	requireRead(t, h.store, "documents/document.txt", "offline save")
	h.replay()
	if status := requireSettled(t, h.store); status.Conflicts != 0 {
		t.Fatalf("offline save after restart produced conflict: %+v", status)
	}
	b.seed("documents/document.txt", "external remote content with a different length", false)
	if err := h.store.Sync("documents"); err != nil {
		t.Fatal(err)
	}
	changed, err := h.store.Stat("documents/document.txt")
	if err != nil {
		t.Fatal(err)
	}
	remoteVersion, err := b.Stat(context.Background(), "documents/document.txt")
	if err != nil || changed.ModTime().UnixNano() != remoteVersion.ModTime || changed.ModTime().Equal(before.ModTime()) {
		t.Fatalf("actual remote change did not adopt remote mtime: info=%v version=%+v err=%v", changed, remoteVersion, err)
	}
}

type lazySession struct {
	*memoryBackend
	closed *atomic.Int64
}

func (b *lazySession) Close() error { b.closed.Add(1); return nil }

func TestStoreLazyReconnectRequiresSuccessfulRootProbe(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("cached.txt", "offline bytes", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "cached.txt", "offline bytes")
	h.offline()
	if err := h.store.Close(); err != nil {
		t.Fatal(err)
	}
	h.store = nil
	h.open()
	var closed atomic.Int64
	if err := h.store.Start(func(context.Context) (remote.Backend, error) {
		return &lazySession{memoryBackend: b, closed: &closed}, nil
	}); err != nil {
		t.Fatal(err)
	}
	requireRead(t, h.store, "cached.txt", "offline bytes")
	deadline := time.After(3 * time.Second)
	ticker := time.NewTicker(10 * time.Millisecond)
	defer ticker.Stop()
	for closed.Load() < 2 {
		if status := requireStatus(t, h.store); status.Online {
			t.Fatalf("lazy factory reported offline server online: %+v", status)
		}
		select {
		case <-deadline:
			t.Fatal("failed probe was not closed/retried")
		case <-ticker.C:
		}
	}
	b.setOnline(true)
	waitStatus(t, h.store, "successful reconnect probe", func(s store.Status) bool { return s.Online })
}

func TestStoreInitializedStartDoesNotWaitForFactory(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("cached.txt", "offline bytes", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "cached.txt", "offline bytes")
	if err := h.store.Close(); err != nil {
		t.Fatal(err)
	}
	h.store = nil
	h.open()
	entered := make(chan struct{}, 1)
	start := time.Now()
	if err := h.store.Start(func(ctx context.Context) (remote.Backend, error) {
		entered <- struct{}{}
		<-ctx.Done()
		return nil, ctx.Err()
	}); err != nil {
		t.Fatal(err)
	}
	if elapsed := time.Since(start); elapsed > time.Second {
		t.Fatalf("local Start waited for remote factory: %v", elapsed)
	}
	requireRead(t, h.store, "cached.txt", "offline bytes")
	select {
	case <-entered:
	case <-time.After(time.Second):
		t.Fatal("reconnect worker did not dial")
	}
}

func conflictPathFor(o store.Operation) string {
	target := o.Path
	if o.Kind == "move" {
		target = o.Dest
	}
	ext := path.Ext(target)
	return path.Join(path.Dir(target), strings.TrimSuffix(path.Base(target), ext)+" (Harborleaf 冲突 "+o.ID[:12]+")"+ext)
}

func waitConflictSettled(t *testing.T, s *store.Store, count int) store.Status {
	t.Helper()
	return waitStatus(t, s, "preserved conflict and resumed dependencies", func(status store.Status) bool {
		return status.Online && status.Conflicts == count && status.Queued == 0 && status.Uploading == 0
	})
}

func TestStoreDirectoryMoveConflictRedirectsDescendantsAndRecoversLostResponse(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("源目录/child.txt", "baseline", false)
	b.seed("源目录/uncached.txt", "not cached", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "源目录/child.txt", "baseline")
	rootID, err := h.store.NodeID("源目录")
	if err != nil {
		t.Fatal(err)
	}
	h.offline()
	requireWrite(t, h.store, "源目录/child.txt", "local child edit")
	if err := h.store.Rename("源目录", "目标目录"); err != nil {
		t.Fatal(err)
	}
	if err := h.store.MkdirAll("目标目录/new/sub", 0700); err != nil {
		t.Fatal(err)
	}
	requireWrite(t, h.store, "目标目录/new/sub/local.txt", "new descendant")
	var move store.Operation
	for _, o := range requireStatus(t, h.store).Transfers {
		if o.Kind == "move" {
			move = o
		}
	}
	copyPath := conflictPathFor(move)
	b.seed("目标目录/remote.txt", "keep occupied target", false)
	b.mu.Lock()
	b.lost["move:源目录"] = 1
	b.mu.Unlock()
	h.replay()
	waitStatus(t, h.store, "conflict recovery move with lost response", func(s store.Status) bool {
		if s.Online || s.Uploading != 0 || s.Conflicts != 1 {
			return false
		}
		for _, o := range s.Transfers {
			if o.Kind == "move" && o.Dest == copyPath && o.State == "verify" {
				return true
			}
		}
		return false
	})
	h.reopen()
	h.replay()
	waitConflictSettled(t, h.store, 1)
	requireRemote(t, b, "目标目录/remote.txt", "keep occupied target")
	requireRead(t, h.store, "目标目录/remote.txt", "keep occupied target")
	for suffix, contents := range map[string]string{"child.txt": "local child edit", "uncached.txt": "not cached", "new/sub/local.txt": "new descendant"} {
		requireRemote(t, b, copyPath+"/"+suffix, contents)
		requireRead(t, h.store, copyPath+"/"+suffix, contents)
	}
	if id, err := h.store.NodeID(copyPath); err != nil || id != rootID {
		t.Fatalf("local subtree identity changed: %d -> %d, %v", rootID, id, err)
	}
	if _, err := b.Stat(context.Background(), "源目录"); !errors.Is(err, remote.ErrNotFound) {
		t.Fatalf("recovery did not move intact source: %v", err)
	}
	for _, call := range b.mutations() {
		if strings.HasPrefix(call.source, "目标目录/") || call.destination == "目标目录" {
			t.Fatalf("mutated occupied target: %+v", call)
		}
	}
	if err := h.store.Retry(); err != nil {
		t.Fatal(err)
	}
	if err := h.store.Resolve(move.ID, "keepBoth"); err != nil {
		t.Fatal(err)
	}
	requireSettled(t, h.store)
	if len(b.conflictPaths()) != 6 {
		t.Fatalf("duplicated or missing conflict subtree: %v", b.conflictPaths())
	}
}

func TestStoreUncachedFileMoveConflictPreservesBytesWithoutSnapshot(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("source.bin", "source bytes never downloaded", false)
	h := newStoreHarness(t, b)
	if err := h.store.Rename("source.bin", "destination.bin"); err != nil {
		t.Fatal(err)
	}
	move := requireStatus(t, h.store).Transfers[0]
	b.seed("destination.bin", "occupied target", false)
	h.replay()
	waitConflictSettled(t, h.store, 1)
	copyPath := conflictPathFor(move)
	requireRemote(t, b, copyPath, "source bytes never downloaded")
	requireRead(t, h.store, copyPath, "source bytes never downloaded")
	requireRead(t, h.store, "destination.bin", "occupied target")
	if calls := b.mutations(); len(calls) != 1 || calls[0].kind != "move" {
		t.Fatalf("uncached move created synthetic bytes: %+v", calls)
	}
}

func TestStoreConflictedMkdirResumesLocalSubtree(t *testing.T) {
	for _, directory := range []bool{false, true} {
		t.Run(map[bool]string{false: "remote-file", true: "remote-directory"}[directory], func(t *testing.T) {
			b := newMemoryBackend(false)
			h := newStoreHarness(t, b)
			h.offline()
			if err := h.store.MkdirAll("本地/sub", 0700); err != nil {
				t.Fatal(err)
			}
			requireWrite(t, h.store, "本地/sub/local.txt", "preserve local creation")
			var creation store.Operation
			for _, o := range requireStatus(t, h.store).Transfers {
				if o.Path == "本地" {
					creation = o
				}
			}
			b.seed("本地", "external file", directory)
			if directory {
				b.seed("本地/remote.txt", "external child", false)
			}
			h.replay()
			waitConflictSettled(t, h.store, 1)
			copyPath := conflictPathFor(creation)
			requireRemote(t, b, copyPath+"/sub/local.txt", "preserve local creation")
			requireRead(t, h.store, copyPath+"/sub/local.txt", "preserve local creation")
			if directory {
				requireRead(t, h.store, "本地/remote.txt", "external child")
			} else {
				requireRead(t, h.store, "本地", "external file")
			}
			if err := h.store.Resolve(creation.ID, "keepRemote"); err != nil {
				t.Fatal(err)
			}
			requireSettled(t, h.store)
			requireRead(t, h.store, copyPath+"/sub/local.txt", "preserve local creation")
		})
	}
}

func TestStoreKeepLocalRestoresOriginalIdentityAndLeavesCopyBaseline(t *testing.T) {
	for _, kind := range []string{"upload", "move"} {
		t.Run(kind, func(t *testing.T) {
			b := newMemoryBackend(false)
			b.seed("original.txt", "baseline", false)
			h := newStoreHarness(t, b)
			requireRead(t, h.store, "original.txt", "baseline")
			h.offline()
			target := "original.txt"
			if kind == "upload" {
				requireWrite(t, h.store, target, "local choice")
			} else {
				target = "moved.txt"
				if err := h.store.Rename("original.txt", target); err != nil {
					t.Fatal(err)
				}
				requireWrite(t, h.store, target, "local choice")
			}
			var originalOp store.Operation
			for _, o := range requireStatus(t, h.store).Transfers {
				if o.Kind == kind {
					originalOp = o
					break
				}
			}
			b.seed(target, "external choice", false)
			h.replay()
			waitConflictSettled(t, h.store, 1)
			copyPath := conflictPathFor(originalOp)
			copyBase, err := b.Stat(context.Background(), copyPath)
			if err != nil {
				t.Fatal(err)
			}
			originalID, err := h.store.NodeID(target)
			if err != nil {
				t.Fatal(err)
			}
			if err := h.store.Pause(true); err != nil {
				t.Fatal(err)
			}
			if err := h.store.Resolve(originalOp.ID, "keepLocal"); err != nil {
				t.Fatal(err)
			}
			requireRead(t, h.store, target, "local choice")
			h.reopen()
			requireRead(t, h.store, target, "local choice")
			h.replay()
			if status := requireSettled(t, h.store); status.Conflicts != 0 {
				t.Fatalf("keepLocal re-conflicted: %+v", status)
			}
			requireRemote(t, b, target, "local choice")
			if id, err := h.store.NodeID(target); err != nil || id != originalID {
				t.Fatalf("restored original identity changed: %d -> %d, %v", originalID, id, err)
			}
			if err := h.store.Pause(true); err != nil {
				t.Fatal(err)
			}
			requireWrite(t, h.store, copyPath, "independent later edit")
			status := requireStatus(t, h.store)
			if len(status.Transfers) != 1 || status.Transfers[0].Path != copyPath || status.Transfers[0].Base.ETag != copyBase.ETag {
				t.Fatalf("copy inherited original-path baseline: %+v; want %+v", status.Transfers, copyBase)
			}
			h.replay()
			requireSettled(t, h.store)
			requireRemote(t, b, copyPath, "independent later edit")
			requireRemote(t, b, target, "local choice")
		})
	}
}

func TestStoreKeepLocalChecksExternalChangesAfterChoice(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("original.txt", "baseline", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "original.txt", "baseline")
	requireWrite(t, h.store, "original.txt", "local choice")
	op := requireStatus(t, h.store).Transfers[0]
	b.seed("original.txt", "external one", false)
	h.replay()
	waitConflictSettled(t, h.store, 1)
	if err := h.store.Pause(true); err != nil {
		t.Fatal(err)
	}
	if err := h.store.Resolve(op.ID, "keepLocal"); err != nil {
		t.Fatal(err)
	}
	b.seed("original.txt", "external two", false)
	h.replay()
	waitConflictSettled(t, h.store, 1)
	requireRemote(t, b, "original.txt", "external two")
	requireRead(t, h.store, "original.txt", "external two")
	for _, p := range b.conflictPaths() {
		requireRemote(t, b, p, "local choice")
	}
	if len(b.conflictPaths()) != 2 {
		t.Fatalf("local choice was lost or duplicated: %v", b.conflictPaths())
	}
}

func TestStoreDeleteConflictWithDependentRecreationPreservesExternal(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("original.txt", "baseline", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "original.txt", "baseline")
	h.offline()
	if err := h.store.Remove("original.txt"); err != nil {
		t.Fatal(err)
	}
	requireWrite(t, h.store, "original.txt", "new local file")
	var deletion store.Operation
	for _, o := range requireStatus(t, h.store).Transfers {
		if o.Kind == "delete" {
			deletion = o
		}
	}
	b.seed("original.txt", "new external file", false)
	h.replay()
	waitConflictSettled(t, h.store, 2)
	if err := h.store.Resolve(deletion.ID, "keepBoth"); err != nil {
		t.Fatal(err)
	}
	waitConflictSettled(t, h.store, 1)
	requireRead(t, h.store, "original.txt", "new external file")
	requireRemote(t, b, "original.txt", "new external file")
	if copies := b.conflictPaths(); len(copies) != 1 {
		t.Fatalf("dependent recreation not preserved: %v", copies)
	} else {
		requireRead(t, h.store, copies[0], "new local file")
	}
}

func TestStoreFileMoveWithChangedSourceRestoresSourceView(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("source.txt", "baseline", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "source.txt", "baseline")
	h.offline()
	if err := h.store.Rename("source.txt", "destination.txt"); err != nil {
		t.Fatal(err)
	}
	op := requireStatus(t, h.store).Transfers[0]
	b.seed("source.txt", "source external edit", false)
	b.seed("destination.txt", "occupied target", false)
	h.replay()
	waitConflictSettled(t, h.store, 1)
	requireRead(t, h.store, "source.txt", "source external edit")
	requireRead(t, h.store, "destination.txt", "occupied target")
	requireRemote(t, b, conflictPathFor(op), "baseline")
	if _, err := h.store.Stat("source.txt"); errors.Is(err, os.ErrNotExist) {
		t.Fatal("source requires a later maintenance refresh")
	}
}

func TestStoreConflictedMoveAllowsRestoredSourceRefresh(t *testing.T) {
	for _, weak := range []bool{false, true} {
		t.Run(fmt.Sprintf("weak=%v", weak), func(t *testing.T) {
			b := newMemoryBackend(weak)
			b.seed("source.txt", "baseline", false)
			h := newStoreHarness(t, b)
			requireRead(t, h.store, "source.txt", "baseline")
			h.offline()
			if err := h.store.Rename("source.txt", "destination.txt"); err != nil {
				t.Fatal(err)
			}
			move := requireStatus(t, h.store).Transfers[0]
			b.seed("source.txt", "first external source edit", false)
			b.seed("destination.txt", "occupied target", false)
			h.replay()
			waitConflictSettled(t, h.store, 1)
			if err := h.store.Pause(true); err != nil {
				t.Fatal(err)
			}
			requireRead(t, h.store, "source.txt", "first external source edit")
			sourceID, err := h.store.NodeID("source.txt")
			if err != nil {
				t.Fatal(err)
			}

			// The restored remote source has its own clean identity. An unresolved
			// move must not hide subsequent server changes behind its old path.
			latest := "second external source edit with a different size"
			b.seed("source.txt", latest, false)
			if err := h.store.Sync(""); err != nil {
				t.Fatal(err)
			}
			requireRead(t, h.store, "source.txt", latest)
			refreshedID, err := h.store.NodeID("source.txt")
			if err != nil || refreshedID != sourceID {
				t.Fatalf("refresh replaced restored source identity: before=%d after=%d err=%v", sourceID, refreshedID, err)
			}
			requireRead(t, h.store, "destination.txt", "occupied target")
			requireRemote(t, b, conflictPathFor(move), "baseline")
			status := requireStatus(t, h.store)
			if status.Conflicts != 1 || len(status.Transfers) != 1 || status.Transfers[0].ID != move.ID || status.Transfers[0].State != "conflict" {
				t.Fatalf("source refresh changed unresolved move: %+v", status)
			}
		})
	}
}

func TestStoreConflictRecoveryIsNotHiddenBeyondDispatchBatch(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("source", "", true)
	h := newStoreHarness(t, b)
	if _, err := h.store.ReadDir("source"); err != nil {
		t.Fatal(err)
	}
	if err := h.store.Rename("source", "target"); err != nil {
		t.Fatal(err)
	}
	move := requireStatus(t, h.store).Transfers[0]
	for i := 0; i < 260; i++ {
		requireWrite(t, h.store, fmt.Sprintf("target/file-%03d", i), "local")
	}
	b.seed("target/external", "remote", false)
	h.replay()
	// This fixture exceeds the dispatch batch and fsyncs 260 snapshots. Give
	// real disk work a larger bound and avoid polling all paths every 10 ms.
	deadline := time.NewTimer(30 * time.Second)
	defer deadline.Stop()
	ticker := time.NewTicker(100 * time.Millisecond)
	defer ticker.Stop()
	for {
		status := requireStatus(t, h.store)
		if status.Online && status.Conflicts == 1 && status.Queued == 0 && status.Uploading == 0 {
			break
		}
		select {
		case <-deadline.C:
			t.Fatalf("large subtree did not settle: queued=%d uploading=%d conflicts=%d error=%q", status.Queued, status.Uploading, status.Conflicts, status.LastError)
		case <-ticker.C:
		}
	}
	entries, err := b.List(context.Background(), conflictPathFor(move))
	if err != nil || len(entries) != 260 {
		t.Fatalf("recovery operation starved behind blocked batch: %d, %v", len(entries), err)
	}
	requireRemote(t, b, "target/external", "remote")
}

func TestStoreDeleteConflictClearsOldJournalAndProtectsLaterChanges(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("original.txt", "baseline", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "original.txt", "baseline")
	h.offline()
	requireWrite(t, h.store, "original.txt", "abandoned edit")
	if err := h.store.Remove("original.txt"); err != nil {
		t.Fatal(err)
	}
	var deletion store.Operation
	for _, o := range requireStatus(t, h.store).Transfers {
		if o.Kind == "delete" {
			deletion = o
		}
	}
	b.seed("original.txt", "external restored bytes", false)
	h.replay()
	waitConflictSettled(t, h.store, 1)
	requireRead(t, h.store, "original.txt", "external restored bytes")
	if err := h.store.Pause(true); err != nil {
		t.Fatal(err)
	}
	if err := h.store.Resolve(deletion.ID, "keepLocal"); err != nil {
		t.Fatal(err)
	}
	b.seed("original.txt", "external after approval", false)
	h.replay()
	waitConflictSettled(t, h.store, 1)
	requireRead(t, h.store, "original.txt", "external after approval")
	requireRemote(t, b, "original.txt", "external after approval")
}

func TestStoreKeepLocalUsesWeakVersionHash(t *testing.T) {
	b := newMemoryBackend(true)
	b.seed("original.txt", "base", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "original.txt", "base")
	requireWrite(t, h.store, "original.txt", "mine")
	op := requireStatus(t, h.store).Transfers[0]
	b.seed("original.txt", "else", false)
	h.replay()
	waitConflictSettled(t, h.store, 1)
	if err := h.store.Pause(true); err != nil {
		t.Fatal(err)
	}
	if err := h.store.Resolve(op.ID, "keepLocal"); err != nil {
		t.Fatal(err)
	}
	h.replay()
	status := requireSettled(t, h.store)
	if status.Conflicts != 0 {
		t.Fatalf("keepLocal lacks weak-server comparison hash: %+v", status)
	}
	requireRemote(t, b, "original.txt", "mine")
	requireRead(t, h.store, "original.txt", "mine")
}

func TestStoreConflictCrashHelper(t *testing.T) {
	directory := os.Getenv("HARBORLEAF_CONFLICT_CRASH_DIR")
	if directory == "" {
		t.Skip("subprocess conflict crash fixture")
	}
	stage := os.Getenv("HARBORLEAF_CONFLICT_CRASH_STAGE")
	opts := recoveryOptions(directory)
	opts.Failpoint = func(name string) {
		if name == stage {
			os.Exit(crashExitCode)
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
	b := newMemoryBackend(false)
	b.seed("source/child.txt", "baseline", false)
	if err := s.Start(b.factory); err != nil {
		t.Fatal(err)
	}
	requireRead(t, s, "source/child.txt", "baseline")
	requireWrite(t, s, "source/child.txt", "local acknowledged bytes")
	if strings.Contains(stage, "namespace") {
		if err := s.Rename("source", "target"); err != nil {
			t.Fatal(err)
		}
		b.seed("target/external.txt", "external destination", false)
	} else {
		b.seed("source/child.txt", "external edit", false)
	}
	if err := s.Pause(false); err != nil {
		t.Fatal(err)
	}
	if err := s.Retry(); err != nil {
		t.Fatal(err)
	}
	// A reached failpoint exits the process. Settlement without exit is a
	// fixture failure, not evidence of a recovered crash.
	requireSettled(t, s)
	t.Fatalf("conflict failpoint %q was not reached", stage)
}

func TestStoreConflictTransactionsSurviveCrashWithoutDuplicateCopies(t *testing.T) {
	for _, stage := range []string{"before-upload-conflict-commit", "after-upload-conflict-commit", "before-namespace-conflict-commit", "after-namespace-conflict-commit"} {
		t.Run(stage, func(t *testing.T) {
			directory := t.TempDir()
			ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
			defer cancel()
			cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestStoreConflictCrashHelper$", "-test.count=1")
			for _, value := range os.Environ() {
				if !strings.HasPrefix(value, "HARBORLEAF_CONFLICT_CRASH_") {
					cmd.Env = append(cmd.Env, value)
				}
			}
			cmd.Env = append(cmd.Env, "HARBORLEAF_CONFLICT_CRASH_DIR="+directory, "HARBORLEAF_CONFLICT_CRASH_STAGE="+stage)
			output, err := cmd.CombinedOutput()
			var exited *exec.ExitError
			if !errors.As(err, &exited) || exited.ExitCode() != crashExitCode {
				t.Fatalf("crash helper %s: %v\n%s", stage, err, output)
			}
			b := newMemoryBackend(false)
			b.seed("source/child.txt", "baseline", false)
			target := "source/child.txt"
			if strings.Contains(stage, "namespace") {
				target = "target"
				b.seed("target/external.txt", "external destination", false)
			} else {
				b.seed(target, "external edit", false)
			}
			s, err := store.Open(recoveryOptions(directory))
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
			status := requireStatus(t, s)
			var conflict store.Operation
			for _, o := range status.Transfers {
				if (o.Kind == "move" && o.Dest == target) || (o.Kind == "upload" && o.Path == target) {
					conflict = o
					break
				}
			}
			if conflict.ID == "" {
				t.Fatalf("original conflict operation lost: %+v", status)
			}
			copyPath := conflictPathFor(conflict)
			localPath := copyPath
			if strings.Contains(stage, "namespace") {
				localPath += "/child.txt"
			}
			if strings.HasPrefix(stage, "after-") {
				requireRead(t, s, localPath, "local acknowledged bytes")
			}
			if err := s.Pause(false); err != nil {
				t.Fatal(err)
			}
			if err := s.Retry(); err != nil {
				t.Fatal(err)
			}
			waitConflictSettled(t, s, 1)
			requireRead(t, s, localPath, "local acknowledged bytes")
			requireRemote(t, b, localPath, "local acknowledged bytes")
			if strings.Contains(stage, "namespace") {
				requireRemote(t, b, "target/external.txt", "external destination")
				if len(b.conflictPaths()) != 2 {
					t.Fatalf("duplicate namespace copy after crash: %v", b.conflictPaths())
				}
			} else {
				requireRemote(t, b, target, "external edit")
				if len(b.conflictPaths()) != 1 {
					t.Fatalf("duplicate file copy after crash: %v", b.conflictPaths())
				}
			}
		})
	}
}

func TestStoreDeleteConflictKeepsUnlinkedHandlesIndependent(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("original.txt", "baseline", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "original.txt", "baseline")
	h.offline()
	oldID, err := h.store.NodeID("original.txt")
	if err != nil {
		t.Fatal(err)
	}
	f, err := h.store.OpenFile("original.txt", os.O_RDWR, 0600)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if err := h.store.Remove("original.txt"); err != nil {
		t.Fatal(err)
	}
	if _, err := f.Write([]byte("unlinked handle bytes")); err != nil {
		t.Fatal(err)
	}
	b.seed("original.txt", "new remote version", false)
	h.replay()
	waitConflictSettled(t, h.store, 1)
	requireRead(t, h.store, "original.txt", "new remote version")
	if _, err := h.store.PathForID(oldID); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("unlinked identity resurrected: %v", err)
	}
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		t.Fatal(err)
	}
	data, err := io.ReadAll(f)
	if err != nil || string(data) != "unlinked handle bytes" {
		t.Fatalf("remote restoration changed old open handle: %q, %v", data, err)
	}
}

func TestStoreParentDeleteResumesAfterChildConflictWithoutRemovingExternal(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("directory/child.txt", "baseline", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "directory/child.txt", "baseline")
	h.offline()
	if err := h.store.Remove("directory/child.txt"); err != nil {
		t.Fatal(err)
	}
	childDelete := requireStatus(t, h.store).Transfers[0]
	if err := h.store.Remove("directory"); err != nil {
		t.Fatal(err)
	}
	b.seed("directory/child.txt", "external child", false)
	h.replay()
	waitStatus(t, h.store, "child conflict blocks parent removal", func(s store.Status) bool { return s.Conflicts == 1 && s.Uploading == 0 && s.Queued == 1 })
	if err := h.store.Resolve(childDelete.ID, "keepRemote"); err != nil {
		t.Fatal(err)
	}
	waitConflictSettled(t, h.store, 1)
	requireRead(t, h.store, "directory/child.txt", "external child")
	requireRemote(t, b, "directory/child.txt", "external child")
	for _, call := range b.mutations() {
		if call.kind == "delete" {
			t.Fatalf("conflicted child/parent deleted external content: %+v", call)
		}
	}
}

func TestStoreUploadConflictCancelsDependentMoveAndRestoresSourceNamespace(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("source.txt", "baseline", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "source.txt", "baseline")
	h.offline()
	requireWrite(t, h.store, "source.txt", "local edit before rename")
	upload := requireStatus(t, h.store).Transfers[0]
	if err := h.store.Rename("source.txt", "destination.txt"); err != nil {
		t.Fatal(err)
	}
	b.seed("source.txt", "external changed source", false)
	h.replay()
	waitConflictSettled(t, h.store, 1)
	requireRead(t, h.store, "source.txt", "external changed source")
	requireRemote(t, b, "source.txt", "external changed source")
	requireRead(t, h.store, conflictPathFor(upload), "local edit before rename")
	if _, err := h.store.Stat("destination.txt"); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("cancelled dependent move left a ghost destination: %v", err)
	}
	if _, exists := b.contents("destination.txt"); exists {
		t.Fatal("dependent move relocated external changed source")
	}
}

func TestStoreUncachedChangedMoveSourceCannotBecomeZeroFilledCopy(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("source.bin", "uncached baseline bytes", false)
	h := newStoreHarness(t, b)
	if err := h.store.Rename("source.bin", "destination.bin"); err != nil {
		t.Fatal(err)
	}
	b.seed("source.bin", "source external change", false)
	b.seed("destination.bin", "destination external content", false)
	h.replay()
	status := waitConflictSettled(t, h.store, 1)
	if !status.Online {
		t.Fatal("missing local bytes incorrectly made reachable server offline")
	}
	if err := h.store.Pause(true); err != nil {
		t.Fatal(err)
	}
	requireRead(t, h.store, "source.bin", "source external change")
	requireRemote(t, b, "source.bin", "source external change")
	requireRemote(t, b, "destination.bin", "destination external content")
	if len(b.mutations()) != 0 || len(b.conflictPaths()) != 0 {
		t.Fatalf("fabricated conflict bytes: calls=%+v paths=%v", b.mutations(), b.conflictPaths())
	}
	if _, err := h.store.Stat(conflictPathFor(status.Transfers[0])); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("uncached move produced a fabricated local copy: %v", err)
	}
	if err := h.store.Resolve(status.Transfers[0].ID, "keepRemote"); err != nil {
		t.Fatal(err)
	}
	if status := requireStatus(t, h.store); status.Conflicts != 0 || status.Queued != 0 {
		t.Fatalf("adopting remote did not clear the uncached move: %+v", status)
	}
}
