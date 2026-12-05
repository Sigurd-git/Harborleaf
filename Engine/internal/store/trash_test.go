package store_test

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/store"
)

const trashTestID = "12345678-1234-4234-8234-123456789abc"

func requireTrash(t *testing.T, s *store.Store, p string) store.TrashItem {
	t.Helper()
	item, err := s.Trash(p)
	if err != nil {
		t.Fatalf("Trash(%q): %v", p, err)
	}
	if !canonicalOperationID(item.ID) || item.OriginalPath != p || item.State != "trashed" || item.TrashedPath != path.Join(".harborleaf-trash", item.ID, path.Base(p)) {
		t.Fatalf("invalid receipt: %+v", item)
	}
	if _, err := time.Parse(time.RFC3339Nano, item.DeletedAt); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Stat(p); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("trashed source still present: %v", err)
	}
	return item
}

func TestStoreTrashOfflineReopenSameBasenameAndRestoreCollision(t *testing.T) {
	b := newMemoryBackend(false)
	files := map[string]string{"alpha/same.txt": "alpha bytes", "beta/same.txt": "beta bytes", "bundle/nested/child.bin": "nested bytes\x00\x01"}
	for p, data := range files {
		b.seed(p, data, false)
	}
	h := newStoreHarness(t, b)
	for p, data := range files {
		requireRead(t, h.store, p, data)
	}
	h.offline()
	items := []store.TrashItem{requireTrash(t, h.store, "alpha/same.txt"), requireTrash(t, h.store, "beta/same.txt"), requireTrash(t, h.store, "bundle")}
	if items[0].ID == items[1].ID || items[0].TrashedPath == items[1].TrashedPath {
		t.Fatal("same basename collided")
	}
	if items[2].Size != int64(len(files["bundle/nested/child.bin"])) || !items[2].IsDirectory {
		t.Fatalf("bad directory receipt: %+v", items[2])
	}
	h.reopen()
	listed, err := h.store.ListTrash()
	if err != nil || len(listed) != 3 {
		t.Fatalf("persistent list: %+v, %v", listed, err)
	}
	requireRead(t, h.store, items[0].TrashedPath, files["alpha/same.txt"])
	requireRead(t, h.store, items[1].TrashedPath, files["beta/same.txt"])
	requireRead(t, h.store, path.Join(items[2].TrashedPath, "nested/child.bin"), files["bundle/nested/child.bin"])
	requireWrite(t, h.store, items[0].OriginalPath, "new version preserved")
	if _, err = h.store.Restore(items[0].ID); !errors.Is(err, syscall.EEXIST) {
		t.Fatalf("collision did not return EEXIST: %v", err)
	}
	requireRead(t, h.store, items[0].OriginalPath, "new version preserved")
	requireRead(t, h.store, items[0].TrashedPath, files["alpha/same.txt"])
	if err = h.store.Rename(items[0].OriginalPath, "alpha/new-version-kept.txt"); err != nil {
		t.Fatal(err)
	}
	for _, item := range items {
		if _, err = h.store.Restore(item.ID); err != nil {
			t.Fatal(err)
		}
		if again, err := h.store.Restore(item.ID); err != nil || again.State != "restored" {
			t.Fatalf("restore retry: %+v %v", again, err)
		}
	}
	for p, data := range files {
		requireRead(t, h.store, p, data)
	}
	listed, err = h.store.ListTrash()
	if err != nil || len(listed) != 0 {
		t.Fatalf("restored entries remain: %+v %v", listed, err)
	}
	h.reopen()
	for p, data := range files {
		requireRead(t, h.store, p, data)
	}
	h.replay()
	requireSettled(t, h.store)
	for p, data := range files {
		requireRemote(t, b, p, data)
	}
	requireRemote(t, b, "alpha/new-version-kept.txt", "new version preserved")
	for _, call := range b.mutations() {
		if call.kind == "delete" {
			t.Fatalf("trash/restore enqueued a delete: %+v", call)
		}
	}
}

func TestStoreTrashDownloadsOnlineAndRejectsIncompleteOffline(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("cold.txt", "not cached", false)
	b.seed("unknown/child.txt", "child bytes", false)
	h := newStoreHarness(t, b)
	h.offline()
	for _, p := range []string{"cold.txt", "unknown"} {
		if _, err := h.store.Trash(p); !errors.Is(err, store.ErrNeedsNetwork) {
			t.Fatalf("incomplete offline Trash(%q): %v", p, err)
		}
		if _, err := h.store.Stat(p); err != nil {
			t.Fatalf("rejected trash removed source: %v", err)
		}
	}
	items, err := h.store.ListTrash()
	if err != nil || len(items) != 0 {
		t.Fatalf("failed preparation created receipt: %+v %v", items, err)
	}
	b.setOnline(true)
	if err = h.store.Retry(); err != nil {
		t.Fatal(err)
	}
	waitStatus(t, h.store, "online preparation", func(status store.Status) bool { return status.Online })
	file := requireTrash(t, h.store, "cold.txt")
	directory := requireTrash(t, h.store, "unknown")
	h.offline()
	h.reopen()
	requireRead(t, h.store, file.TrashedPath, "not cached")
	requireRead(t, h.store, path.Join(directory.TrashedPath, "child.txt"), "child bytes")
}

func TestStoreTrashStableRequestIDAndProtectedNamespace(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("file.txt", "recover me", false)
	h := newStoreHarness(t, b)
	opened, err := h.store.Open("file.txt")
	if err != nil {
		t.Fatal(err)
	}
	if _, err = h.store.TrashWithID("file.txt", trashTestID); !errors.Is(err, syscall.EBUSY) {
		t.Fatalf("open source: %v", err)
	}
	if err = opened.Close(); err != nil {
		t.Fatal(err)
	}
	item, err := h.store.TrashWithID("file.txt", trashTestID)
	if err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 3; i++ {
		again, err := h.store.TrashWithID("file.txt", strings.ToUpper(trashTestID))
		if err != nil || again != item {
			t.Fatalf("unstable retry: %+v %v", again, err)
		}
	}
	if _, err = h.store.TrashWithID("different.txt", trashTestID); !errors.Is(err, syscall.EINVAL) {
		t.Fatalf("reused id accepted different path: %v", err)
	}
	for _, p := range []string{"", ".harborleaf-trash", item.TrashedPath} {
		if _, err = h.store.Trash(p); !errors.Is(err, syscall.EPERM) {
			t.Fatalf("reserved Trash(%q): %v", p, err)
		}
	}
	for label, mutate := range map[string]func() error{
		"remove":     func() error { return h.store.Remove(item.TrashedPath) },
		"rename-out": func() error { return h.store.Rename(item.TrashedPath, "stolen.txt") },
		"rename-in":  func() error { return h.store.Rename("file.txt", item.TrashedPath) },
		"mkdir":      func() error { return h.store.MkdirAll(path.Join(item.TrashedPath, "new"), 0700) },
		"write": func() error {
			f, e := h.store.OpenFile(item.TrashedPath, os.O_RDWR|os.O_TRUNC, 0600)
			if f != nil {
				f.Close()
			}
			return e
		},
		"mtime": func() error { return h.store.Chtimes(item.TrashedPath, time.Now(), time.Now()) },
	} {
		err = mutate()
		if !errors.Is(err, syscall.EPERM) {
			t.Fatalf("%s can mutate trash: %v", label, err)
		}
	}
	requireRead(t, h.store, item.TrashedPath, "recover me")
	items, err := h.store.ListTrash()
	if err != nil || len(items) != 1 {
		t.Fatalf("duplicate receipts: %+v %v", items, err)
	}
	h.reopen()
	again, err := h.store.TrashWithID("file.txt", trashTestID)
	if err != nil || again != item {
		t.Fatalf("restart retry changed receipt: %+v %v", again, err)
	}
}

func TestStoreTrashRejectsForeignInternalDirectory(t *testing.T) {
	for _, late := range []bool{false, true} {
		t.Run(map[bool]string{false: "initial", true: "after-initial-enumeration"}[late], func(t *testing.T) {
			b := newMemoryBackend(false)
			b.seed("source.txt", "source", false)
			if !late {
				b.seed(".harborleaf-trash/foreign.txt", "foreign", false)
			}
			h := newStoreHarness(t, b)
			if late {
				b.seed(".harborleaf-trash/foreign.txt", "foreign", false)
			}
			if _, err := h.store.Trash("source.txt"); !errors.Is(err, syscall.EEXIST) {
				t.Fatalf("foreign root adopted: %v", err)
			}
			requireRead(t, h.store, "source.txt", "source")
			requireRemote(t, b, ".harborleaf-trash/foreign.txt", "foreign")
			if items, err := h.store.ListTrash(); err != nil || len(items) != 0 {
				t.Fatalf("foreign collision receipt: %+v %v", items, err)
			}
		})
	}
}

func TestStoreTrashProtectionSurvivesSyncRestartAndUserUnpin(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("kept.txt", "kept bytes", false)
	b.seed("unpinned.txt", "unpinned bytes", false)
	h := newStoreHarness(t, b)
	if err := h.store.Pin("kept.txt"); err != nil {
		t.Fatal(err)
	}
	kept := requireTrash(t, h.store, "kept.txt")
	unpinned := requireTrash(t, h.store, "unpinned.txt")
	if status := requireStatus(t, h.store); status.PinTotal != 1 {
		t.Fatalf("trash changed user pin rules: %+v", status)
	}
	h.replay()
	requireSettled(t, h.store)
	for _, item := range []store.TrashItem{kept, unpinned} {
		if err := h.store.Evict(item.TrashedPath); err == nil {
			t.Fatal("evicted active trash")
		}
	}
	if err := h.store.Unpin(unpinned.TrashedPath); err != nil {
		t.Fatal(err)
	}
	h.offline()
	h.reopen()
	for _, item := range []store.TrashItem{kept, unpinned} {
		if err := h.store.Evict(item.TrashedPath); err == nil {
			t.Fatal("trash protection lost after reopen")
		}
	}
	for _, item := range []store.TrashItem{kept, unpinned} {
		if _, err := h.store.Restore(item.ID); err != nil {
			t.Fatal(err)
		}
	}
	requireRead(t, h.store, "kept.txt", "kept bytes")
	requireRead(t, h.store, "unpinned.txt", "unpinned bytes")
	h.replay()
	requireSettled(t, h.store)
	if status := requireStatus(t, h.store); status.PinTotal != 1 {
		t.Fatalf("restore changed user pins: %+v", status)
	}
	if err := h.store.Evict("unpinned.txt"); err != nil {
		t.Fatalf("restored unpinned file retained trash protection: %v", err)
	}
	if err := h.store.Evict("kept.txt"); err == nil {
		t.Fatal("restore removed original pin")
	}
}

func TestStoreTrashSyncedMoveLostResponseAndRestoreBytes(t *testing.T) {
	for _, directory := range []bool{false, true} {
		t.Run(map[bool]string{false: "file", true: "directory"}[directory], func(t *testing.T) {
			b := newMemoryBackend(false)
			source, child := "original.txt", "original.txt"
			if directory {
				source = "folder"
				child = "folder/nested/child.bin"
			}
			data := strings.Repeat("byte content\x00", 400)
			b.seed(child, data, false)
			h := newStoreHarness(t, b)
			b.mu.Lock()
			b.lost["move:"+source] = 1
			b.mu.Unlock()
			item := requireTrash(t, h.store, source)
			h.replay()
			waitStatus(t, h.store, "lost successful move response", func(status store.Status) bool { return !status.Online })
			h.reopen()
			if retry, err := h.store.TrashWithID(source, item.ID); err != nil || retry != item {
				t.Fatalf("receipt after lost response: %+v %v", retry, err)
			}
			h.replay()
			requireSettled(t, h.store)
			if _, exists := b.contents(child); exists {
				t.Fatal("synced original still present")
			}
			trashedChild := item.TrashedPath + strings.TrimPrefix(child, source)
			requireRemote(t, b, trashedChild, data)
			if _, err := h.store.Restore(item.ID); err != nil {
				t.Fatal(err)
			}
			requireSettled(t, h.store)
			requireRemote(t, b, child, data)
			if _, exists := b.contents(trashedChild); exists {
				t.Fatal("restored trash path still present remotely")
			}
			h.offline()
			h.reopen()
			requireRead(t, h.store, child, data)
			for _, call := range b.mutations() {
				if call.kind == "delete" {
					t.Fatalf("permanent delete in trash flow: %+v", call)
				}
			}
		})
	}
}

func TestStoreTrashNeverUploadedDirectoryRestoresBeforeReplay(t *testing.T) {
	b := newMemoryBackend(false)
	h := newStoreHarness(t, b)
	if err := h.store.MkdirAll("local/nested", 0700); err != nil {
		t.Fatal(err)
	}
	requireWrite(t, h.store, "local/nested/child.txt", "new bytes")
	h.offline()
	item := requireTrash(t, h.store, "local")
	h.reopen()
	if _, err := h.store.Restore(item.ID); err != nil {
		t.Fatal(err)
	}
	h.replay()
	requireSettled(t, h.store)
	requireRemote(t, b, "local/nested/child.txt", "new bytes")
}

func TestStoreTrashRefreshesKnownDirectoryBeforeOnlinePreparation(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("known/initial.txt", "initial", false)
	h := newStoreHarness(t, b)
	if _, err := h.store.ReadDir("known"); err != nil {
		t.Fatal(err)
	}
	b.seed("known/added.txt", "added later", false)
	item := requireTrash(t, h.store, "known")
	h.offline()
	h.reopen()
	requireRead(t, h.store, path.Join(item.TrashedPath, "initial.txt"), "initial")
	requireRead(t, h.store, path.Join(item.TrashedPath, "added.txt"), "added later")
}

func TestStoreTrashOnlineLocalAndPendingRenamedDirectories(t *testing.T) {
	for _, renamed := range []bool{false, true} {
		t.Run(fmt.Sprintf("pending-rename=%v", renamed), func(t *testing.T) {
			b := newMemoryBackend(false)
			if renamed {
				b.seed("source/child.txt", "child", false)
			}
			h := newStoreHarness(t, b)
			if renamed {
				requireRead(t, h.store, "source/child.txt", "child")
				if err := h.store.Rename("source", "local"); err != nil {
					t.Fatal(err)
				}
			} else {
				if err := h.store.MkdirAll("local", 0700); err != nil {
					t.Fatal(err)
				}
				requireWrite(t, h.store, "local/child.txt", "child")
			}
			item := requireTrash(t, h.store, "local")
			h.replay()
			requireSettled(t, h.store)
			requireRemote(t, b, path.Join(item.TrashedPath, "child.txt"), "child")
		})
	}
}

func TestStoreTrashAutomaticTrimKeepsCompleteBytesAfterRestart(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("victim.txt", "ordinary cache", false)
	b.seed("recover.txt", "must remain cached", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "victim.txt", "ordinary cache")
	victimID, err := h.store.NodeID("victim.txt")
	if err != nil {
		t.Fatal(err)
	}
	item := requireTrash(t, h.store, "recover.txt")
	recoverID, err := h.store.NodeID(item.TrashedPath)
	if err != nil {
		t.Fatal(err)
	}
	h.replay()
	requireSettled(t, h.store)
	if err = h.store.Pause(true); err != nil {
		t.Fatal(err)
	}
	h.offline()
	h.opts.CacheBytes = 1
	h.reopen()
	deadline := time.Now().Add(5 * time.Second)
	for {
		_, err = os.Stat(filepath.Join(h.opts.Path, "content", fmt.Sprintf("%d.bin", victimID)))
		if errors.Is(err, os.ErrNotExist) {
			break
		}
		if err != nil || time.Now().After(deadline) {
			t.Fatalf("automatic trim did not evict clean control: %v", err)
		}
		time.Sleep(25 * time.Millisecond)
	}
	data, err := os.ReadFile(filepath.Join(h.opts.Path, "content", fmt.Sprintf("%d.bin", recoverID)))
	if err != nil || string(data) != "must remain cached" {
		t.Fatalf("trim lost trash bytes: %q %v", data, err)
	}
	if _, err = h.store.Restore(item.ID); err != nil {
		t.Fatal(err)
	}
	requireRead(t, h.store, "recover.txt", "must remain cached")
}

func TestStoreTrashRestoreRefusesNewRemoteNamesake(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("source.txt", "original bytes", false)
	h := newStoreHarness(t, b)
	item := requireTrash(t, h.store, "source.txt")
	h.replay()
	requireSettled(t, h.store)
	if err := h.store.Pause(true); err != nil {
		t.Fatal(err)
	}
	b.seed("source.txt", "external replacement", false)
	if _, err := h.store.Restore(item.ID); !errors.Is(err, syscall.EEXIST) {
		t.Fatalf("remote namesake not refused: %v", err)
	}
	requireRemote(t, b, "source.txt", "external replacement")
	requireRead(t, h.store, item.TrashedPath, "original bytes")
	if items, err := h.store.ListTrash(); err != nil || len(items) != 1 {
		t.Fatalf("failed restore lost receipt: %+v %v", items, err)
	}
}

func TestStoreTrashCrashHelper(t *testing.T) {
	directory := os.Getenv("HARBORLEAF_TRASH_TEST_DIR")
	if directory == "" {
		t.Skip("subprocess fixture")
	}
	stage := os.Getenv("HARBORLEAF_TRASH_TEST_STAGE")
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
	if err = s.Pause(true); err != nil {
		t.Fatal(err)
	}
	b := newMemoryBackend(false)
	b.seed("source.txt", "crash durable bytes", false)
	if err = s.Start(b.factory); err != nil {
		t.Fatal(err)
	}
	requireRead(t, s, "source.txt", "crash durable bytes")
	if _, err = s.TrashWithID("source.txt", trashTestID); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(stage, "restore") {
		if _, err = s.Restore(trashTestID); err != nil {
			t.Fatal(err)
		}
	}
	t.Fatalf("failpoint not reached: %s", stage)
}

func TestStoreTrashSQLiteAtomicCrashRecovery(t *testing.T) {
	for _, stage := range []string{"before-trash-commit", "after-trash-commit", "before-restore-commit", "after-restore-commit"} {
		t.Run(stage, func(t *testing.T) {
			directory := t.TempDir()
			ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
			defer cancel()
			command := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestStoreTrashCrashHelper$", "-test.count=1")
			for _, value := range os.Environ() {
				if !strings.HasPrefix(value, "HARBORLEAF_TRASH_TEST_") {
					command.Env = append(command.Env, value)
				}
			}
			command.Env = append(command.Env, "HARBORLEAF_TRASH_TEST_DIR="+directory, "HARBORLEAF_TRASH_TEST_STAGE="+stage)
			output, err := command.CombinedOutput()
			var exited *exec.ExitError
			if !errors.As(err, &exited) || exited.ExitCode() != crashExitCode {
				t.Fatalf("crash: %v\n%s", err, output)
			}
			s, err := store.Open(recoveryOptions(directory))
			if err != nil {
				t.Fatal(err)
			}
			defer s.Close()
			b := newMemoryBackend(false)
			b.setOnline(false)
			if err = s.Start(b.factory); err != nil {
				t.Fatal(err)
			}
			items, err := s.ListTrash()
			if err != nil {
				t.Fatal(err)
			}
			wantTrash := stage == "after-trash-commit" || stage == "before-restore-commit"
			if wantTrash {
				if len(items) != 1 || items[0].ID != trashTestID {
					t.Fatalf("torn receipt: %+v", items)
				}
				requireRead(t, s, items[0].TrashedPath, "crash durable bytes")
				if _, err = s.Stat("source.txt"); !errors.Is(err, os.ErrNotExist) {
					t.Fatalf("torn namespace: %v", err)
				}
				if _, err = s.Restore(trashTestID); err != nil {
					t.Fatal(err)
				}
			} else if len(items) != 0 {
				t.Fatalf("torn rollback/restore: %+v", items)
			}
			requireRead(t, s, "source.txt", "crash durable bytes")
		})
	}
}

func TestStoreTrashConflictProbeKeepsReceiptAndBytes(t *testing.T) {
	for _, occupied := range []bool{false, true} {
		label := "source-changed"
		if occupied {
			label = "destination-occupied"
		}
		t.Run(label, func(t *testing.T) {
			b := newMemoryBackend(false)
			b.seed("source.txt", "original durable bytes", false)
			h := newStoreHarness(t, b)
			item := requireTrash(t, h.store, "source.txt")
			if occupied {
				b.seed(item.TrashedPath, "foreign destination bytes", false)
			} else {
				b.seed("source.txt", "external new bytes", false)
			}
			h.replay()
			waitStatus(t, h.store, "trash conflict preserved", func(status store.Status) bool { return status.Conflicts == 1 })
			if err := h.store.Pause(true); err != nil {
				t.Fatal(err)
			}
			items, err := h.store.ListTrash()
			if err != nil || len(items) != 1 || items[0] != item {
				t.Fatalf("receipt changed: %+v %v", items, err)
			}
			requireRead(t, h.store, item.TrashedPath, "original durable bytes")
			status := requireStatus(t, h.store)
			for _, operation := range status.Transfers {
				if operation.State == "conflict" {
					if !strings.Contains(operation.Error, "恢复记录已保留") {
						t.Fatalf("wrong conflict: %+v", operation)
					}
					for _, choice := range []string{"keepLocal", "keepRemote", "keepBoth"} {
						if err := h.store.Resolve(operation.ID, choice); err == nil {
							t.Fatal("generic resolver accepted active trash")
						}
					}
				}
			}
			h.offline()
			h.reopen()
			requireRead(t, h.store, item.TrashedPath, "original durable bytes")
			if _, err = h.store.Restore(item.ID); err != nil {
				t.Fatal(err)
			}
			requireRead(t, h.store, "source.txt", "original durable bytes")
			for _, call := range b.mutations() {
				if call.kind == "delete" {
					t.Fatalf("delete issued: %+v", call)
				}
			}
		})
	}
}
