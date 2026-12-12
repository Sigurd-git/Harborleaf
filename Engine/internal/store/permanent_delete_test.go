package store_test

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/store"
)

const deleteTestID = "12345678-1234-4234-8234-123456789abd"
const deleteSecondID = "12345678-1234-4234-8234-123456789abe"

func TestPermanentDeleteOfflineRecursiveReceiptAndRecreation(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("bundle/nested/file", "old bytes", false)
	b.seed("bundle/other", "old other", false)
	h := newStoreHarness(t, b)
	for _, p := range []string{"bundle", "bundle/nested"} {
		if _, err := h.store.ReadDir(p); err != nil {
			t.Fatal(err)
		}
	}
	// Metadata alone is enough; permanent delete does not require cached bytes.
	h.offline()
	receipt, err := h.store.DeleteWithID("bundle", deleteTestID)
	if err != nil || !receipt.IsDirectory || receipt.OperationID != deleteTestID {
		t.Fatalf("receipt: %+v %v", receipt, err)
	}
	if _, err := h.store.Stat("bundle"); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("subtree visible: %v", err)
	}
	status := requireStatus(t, h.store)
	if len(status.Transfers) != 4 {
		t.Fatalf("queue: %+v", status.Transfers)
	}
	h.reopen()
	again, err := h.store.DeleteWithID("bundle", strings.ToUpper(deleteTestID))
	if err != nil || again != receipt {
		t.Fatalf("durable retry: %+v %v", again, err)
	}
	if _, err := h.store.DeleteWithID("other", deleteTestID); !errors.Is(err, syscall.EINVAL) {
		t.Fatalf("ID/path mismatch: %v", err)
	}
	h.replay()
	requireSettled(t, h.store)
	if _, exists := b.contents("bundle/nested/file"); exists {
		t.Fatal("remote child survives")
	}
	if err := h.store.Pause(true); err != nil {
		t.Fatal(err)
	}
	if err := h.store.MkdirAll("bundle", 0700); err != nil {
		t.Fatal(err)
	}
	requireWrite(t, h.store, "bundle/new", "new bytes")
	h.reopen()
	if again, err := h.store.DeleteWithID("bundle", deleteTestID); err != nil || again != receipt {
		t.Fatalf("retry after recreation: %+v %v", again, err)
	}
	requireRead(t, h.store, "bundle/new", "new bytes")
	if _, err := h.store.DeleteWithID("bundle", deleteSecondID); err != nil {
		t.Fatal(err)
	}
	h.replay()
	requireSettled(t, h.store)
	if _, exists := b.contents("bundle/new"); exists {
		t.Fatal("local-only creation was uploaded after cancellation")
	}
	items, err := h.store.ListTrash()
	if err != nil || len(items) != 0 {
		t.Fatalf("new trash created: %+v %v", items, err)
	}
}

func TestPermanentDeleteUnknownDirectoryRejectsWholeSubtree(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("bundle/known", "bytes", false)
	b.seed("bundle/unknown/child", "bytes", false)
	h := newStoreHarness(t, b)
	if _, err := h.store.ReadDir("bundle"); err != nil {
		t.Fatal(err)
	}
	h.offline()
	if _, err := h.store.DeleteWithID("bundle", deleteTestID); !errors.Is(err, store.ErrNeedsNetwork) {
		t.Fatalf("unknown subtree: %v", err)
	}
	if _, err := h.store.Stat("bundle/known"); err != nil {
		t.Fatal(err)
	}
	if status := requireStatus(t, h.store); len(status.Transfers) != 0 {
		t.Fatalf("partial staging: %+v", status.Transfers)
	}
	h.replay()
	requireSettled(t, h.store)
	if _, err := h.store.DeleteWithID("bundle", deleteTestID); err != nil {
		t.Fatal(err)
	}
	requireSettled(t, h.store)
}

func TestPermanentDeleteProtectsRemoteAdditionsAndChangedFiles(t *testing.T) {
	for _, addition := range []bool{false, true} {
		t.Run(fmt.Sprint(addition), func(t *testing.T) {
			b := newMemoryBackend(false)
			b.seed("bundle/old", "baseline", false)
			h := newStoreHarness(t, b)
			if _, err := h.store.ReadDir("bundle"); err != nil {
				t.Fatal(err)
			}
			h.offline()
			if _, err := h.store.DeleteWithID("bundle", deleteTestID); err != nil {
				t.Fatal(err)
			}
			protected := "bundle/old"
			if addition {
				protected = "bundle/new"
			}
			b.seed(protected, "external bytes", false)
			h.replay()
			waitStatus(t, h.store, "protected remote conflict", func(s store.Status) bool { return s.Conflicts > 0 && s.Uploading == 0 })
			requireRemote(t, b, protected, "external bytes")
			if _, exists := b.contents("bundle"); !exists {
				t.Fatal("nonempty directory removed")
			}
		})
	}
}

func TestPermanentDeleteRetriesReadOnlyPreflight(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("bundle/nested/example", "original", false)
	h := newStoreHarness(t, b)
	for _, pathname := range []string{"bundle", "bundle/nested"} {
		if _, err := h.store.ReadDir(pathname); err != nil {
			t.Fatal(err)
		}
	}
	h.offline()
	if _, err := h.store.DeleteWithID("bundle", deleteTestID); err != nil {
		t.Fatal(err)
	}
	b.mu.Lock()
	b.lost["list:bundle/nested"] = 1
	b.mu.Unlock()
	h.replay()
	waitStatus(t, h.store, "retry of read-only preflight", func(s store.Status) bool {
		return s.Conflicts > 0 || s.Queued+s.Uploading == 0
	})
	requireSettled(t, h.store)
	if _, exists := b.contents("bundle"); exists {
		t.Fatal("parent survived a temporary read-only failure")
	}
}

func TestConfirmEmptyFolderDeletionRetainsParentDependency(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("bundle/nested/example", "original", false)
	h := newStoreHarness(t, b)
	for _, pathname := range []string{"bundle", "bundle/nested"} {
		if _, err := h.store.ReadDir(pathname); err != nil {
			t.Fatal(err)
		}
	}
	h.offline()
	if _, err := h.store.DeleteWithID("bundle", deleteTestID); err != nil {
		t.Fatal(err)
	}
	b.seed("bundle/nested/new", "new server content", false)
	h.replay()
	status := waitStatus(t, h.store, "folder held for a new child", func(s store.Status) bool { return s.Conflicts != 0 })
	var folder string
	for _, item := range status.Transfers {
		if item.Path == "bundle/nested" && item.State == "conflict" {
			folder = item.ID
		}
	}
	if folder == "" {
		t.Fatalf("expected a nested folder conflict: %+v", status.Transfers)
	}
	requireRemote(t, b, "bundle/nested/new", "new server content")
	if err := b.Delete(context.Background(), "bundle/nested/new", nil); err != nil {
		t.Fatal(err)
	}
	if err := h.store.Resolve(folder, "keepLocal"); err != nil {
		t.Fatal(err)
	}
	requireSettled(t, h.store)
	if _, exists := b.contents("bundle"); exists {
		t.Fatal("parent ran before the replacement deletion had removed its child")
	}
}

func TestPermanentDeleteLostResultReopenPreservesIndistinguishableReplacement(t *testing.T) {
	for _, directory := range []bool{false, true} {
		t.Run(fmt.Sprint(directory), func(t *testing.T) {
			b := newMemoryBackend(false)
			b.seed("target", "", directory)
			h := newStoreHarness(t, b)
			if directory {
				if _, err := h.store.ReadDir("target"); err != nil {
					t.Fatal(err)
				}
			}
			b.mu.Lock()
			baseline := b.entries["target"]
			b.lost["delete:target"] = 1
			b.mu.Unlock()
			if _, err := h.store.DeleteWithID("target", deleteTestID); err != nil {
				t.Fatal(err)
			}
			h.replay()
			waitStatus(t, h.store, "lost delete result", func(s store.Status) bool { return !s.Online && s.Uploading == 0 })
			if err := h.store.Pause(true); err != nil {
				t.Fatal(err)
			}
			b.mu.Lock()
			b.entries["target"] = baseline // New object deliberately has identical metadata.
			b.mu.Unlock()
			h.reopen()
			if _, err := h.store.DeleteWithID("target", deleteTestID); err != nil {
				t.Fatal(err)
			}
			h.replay()
			waitConflictSettled(t, h.store, 1)
			if _, exists := b.contents("target"); !exists {
				t.Fatal("retry removed replacement")
			}
			calls := 0
			for _, call := range b.mutations() {
				if call.kind == "delete" && call.source == "target" {
					calls++
				}
			}
			if calls != 1 {
				t.Fatalf("destructive retry: %d calls", calls)
			}
		})
	}
}

func TestPermanentDeleteLostResultMissingTargetCompletes(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("target", "", false)
	h := newStoreHarness(t, b)
	b.mu.Lock()
	b.lost["delete:target"] = 1
	b.mu.Unlock()
	if _, err := h.store.DeleteWithID("target", deleteTestID); err != nil {
		t.Fatal(err)
	}
	h.replay()
	waitStatus(t, h.store, "lost response", func(s store.Status) bool { return !s.Online && s.Uploading == 0 })
	if err := h.store.Pause(true); err != nil {
		t.Fatal(err)
	}
	h.reopen()
	h.replay()
	requireSettled(t, h.store)
}

func TestPermanentDeleteValidationBusyAndHistoricalRestore(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("target", "bytes", false)
	h := newStoreHarness(t, b)
	for _, p := range []string{"", ".", "/", "/target", "../target", ".harborleaf-trash", "folder/.harborleaf-trash/item", ".harborleaf-delete-reserved"} {
		if _, err := h.store.DeleteWithID(p, deleteTestID); err == nil {
			t.Fatalf("accepted unsafe path %q", p)
		}
	}
	for _, id := range []string{"", "not-a-uuid", "12345678-1234-4234-8234-123456789abz"} {
		if _, err := h.store.DeleteWithID("target", id); !errors.Is(err, syscall.EINVAL) {
			t.Fatalf("ID %q: %v", id, err)
		}
	}
	opened, err := h.store.Open("target")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := h.store.DeleteWithID("target", deleteTestID); !errors.Is(err, syscall.EBUSY) {
		t.Fatalf("open handle: %v", err)
	}
	opened.Close()
	requireRead(t, h.store, "target", "bytes")
	// Seed a historical receipt using the old internal helper. The API rejects
	// new trash actions, while the migration must preserve these old records.
	item := requireTrash(t, h.store, "target")
	requireWrite(t, h.store, "disposable", "local")
	if _, err := h.store.DeleteWithID("disposable", deleteTestID); err != nil {
		t.Fatal(err)
	}
	h.reopen()
	items, err := h.store.ListTrash()
	if err != nil || len(items) != 1 || items[0].ID != item.ID {
		t.Fatalf("history lost: %+v %v", items, err)
	}
	if _, err := h.store.Restore(item.ID); err != nil {
		t.Fatal(err)
	}
	requireRead(t, h.store, "target", "bytes")
	if _, err := h.store.DeleteWithID("missing", deleteSecondID); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("missing target: %v", err)
	}
}

func TestPermanentDeleteReadOnly(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("target", "", false)
	h := newStoreHarness(t, b)
	h.opts.ReadOnly = true
	h.reopen()
	if _, err := h.store.DeleteWithID("target", deleteTestID); !errors.Is(err, syscall.EROFS) {
		t.Fatalf("read only: %v", err)
	}
}

func TestPermanentDeleteCrashHelper(t *testing.T) {
	directory := os.Getenv("HARBORLEAF_DELETE_TEST_DIR")
	if directory == "" {
		t.Skip("subprocess fixture")
	}
	stage := os.Getenv("HARBORLEAF_DELETE_TEST_STAGE")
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
	if err := s.Pause(true); err != nil {
		t.Fatal(err)
	}
	b := newMemoryBackend(false)
	b.seed("bundle/a", "", false)
	b.seed("bundle/sub/b", "", false)
	if err := s.Start(b.factory); err != nil {
		t.Fatal(err)
	}
	if _, err := s.ReadDir("bundle"); err != nil {
		t.Fatal(err)
	}
	if _, err := s.ReadDir("bundle/sub"); err != nil {
		t.Fatal(err)
	}
	if _, err := s.DeleteWithID("bundle", deleteTestID); err != nil {
		t.Fatal(err)
	}
	t.Fatalf("failpoint not reached: %s", stage)
}

func TestPermanentDeleteSQLiteAtomicCrashRecovery(t *testing.T) {
	for _, stage := range []string{"before-permanent-delete-commit", "after-permanent-delete-commit"} {
		t.Run(stage, func(t *testing.T) {
			directory := t.TempDir()
			ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
			defer cancel()
			command := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestPermanentDeleteCrashHelper$", "-test.count=1")
			for _, value := range os.Environ() {
				if !strings.HasPrefix(value, "HARBORLEAF_DELETE_TEST_") {
					command.Env = append(command.Env, value)
				}
			}
			command.Env = append(command.Env, "HARBORLEAF_DELETE_TEST_DIR="+directory, "HARBORLEAF_DELETE_TEST_STAGE="+stage)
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
			committed := strings.HasPrefix(stage, "after")
			for _, p := range []string{"bundle", "bundle/a", "bundle/sub", "bundle/sub/b"} {
				_, err := s.Stat(p)
				if committed && !errors.Is(err, os.ErrNotExist) || !committed && err != nil {
					t.Fatalf("torn namespace %s: %v", p, err)
				}
			}
			status := requireStatus(t, s)
			if committed && len(status.Transfers) != 4 || !committed && len(status.Transfers) != 0 {
				t.Fatalf("torn queue: %+v", status.Transfers)
			}
			// A result lost after commit must return its original receipt even when the
			// original namespace is gone. Before commit, the retry stages all four nodes.
			if _, err := s.DeleteWithID("bundle", deleteTestID); err != nil {
				t.Fatal(err)
			}
			if len(requireStatus(t, s).Transfers) != 4 {
				t.Fatal("receipt retry duplicated queue")
			}
		})
	}
}

func TestPermanentDeleteUnopenedSFTPFile(t *testing.T) {
	for _, scenario := range []string{"unchanged", "changed", "already absent", "offline without baseline"} {
		t.Run(scenario, func(t *testing.T) {
			b := newMemoryBackend(true)
			b.noETag = true
			b.seed("target.png", "original", false)
			h := newStoreHarness(t, b)
			if scenario == "offline without baseline" {
				h.offline()
			}
			if _, err := h.store.DeleteWithID("target.png", deleteTestID); err != nil {
				t.Fatal(err)
			}
			switch scenario {
			case "changed":
				b.seed("target.png", "replaced", false) // same size and mtime
			case "already absent":
				b.mu.Lock()
				delete(b.entries, "target.png")
				b.mu.Unlock()
			}
			h.replay()
			if scenario == "changed" || scenario == "offline without baseline" {
				waitConflictSettled(t, h.store, 1)
				want := "original"
				if scenario == "changed" {
					want = "replaced"
				}
				requireRemote(t, b, "target.png", want)
				if scenario == "offline without baseline" {
					// An old conflict outlives the server file. Explicit retry must settle it.
					b.mu.Lock()
					delete(b.entries, "target.png")
					b.mu.Unlock()
					for _, op := range requireStatus(t, h.store).Transfers {
						if op.State == "conflict" {
							if err := h.store.Resolve(op.ID, "keepLocal"); err != nil {
								t.Fatal(err)
							}
						}
					}
					waitStatus(t, h.store, "old deletion settled", func(s store.Status) bool { return s.Conflicts+s.Uploading+s.Queued == 0 })
				}
				return
			}
			requireSettled(t, h.store)
			if status := requireStatus(t, h.store); status.Conflicts != 0 {
				t.Fatalf("false conflict: %+v", status.Transfers)
			}
			if _, exists := b.contents("target.png"); exists {
				t.Fatal("file survived deletion")
			}
			if scenario == "already absent" {
				for _, call := range b.mutations() {
					if call.kind == "delete" {
						t.Fatal("sent an unnecessary delete")
					}
				}
			}
		})
	}
}
