package store_test

import (
	"errors"
	"syscall"
	"testing"
)

// The app's follow-ups to a settled conflict use only ordinary store calls.
// These tests pin the behaviour those follow-ups rely on.

// Clearing a redundant conflict copy: the decision is recorded first, then the
// copy is deleted like any other file. The original is never touched.
func TestStoreResolvedConflictCopyCanBeDeletedWithoutTouchingOriginal(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("notes.txt", "baseline", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "notes.txt", "baseline")
	requireWrite(t, h.store, "notes.txt", "same text")
	op := requireStatus(t, h.store).Transfers[0]
	// Someone else saved the very same bytes on the server in the meantime.
	b.seed("notes.txt", "same text", false)
	h.replay()
	waitConflictSettled(t, h.store, 1)
	copyPath := conflictPathFor(op)
	requireRead(t, h.store, "notes.txt", "same text")
	requireRead(t, h.store, copyPath, "same text")
	requireRemote(t, b, copyPath, "same text")

	if err := h.store.Resolve(op.ID, "keepRemote"); err != nil {
		t.Fatal(err)
	}
	// The control action for "delete permanently" refuses conflict copies, so
	// a selection that happens to contain one can never drop it. Removing the
	// copy by its own name, as Finder does, is the supported way.
	if _, err := h.store.DeleteWithID(copyPath, "0f0e0d0c-0b0a-4908-8706-050403020100"); !errors.Is(err, syscall.EBUSY) {
		t.Fatalf("permanent delete of a conflict copy: %v", err)
	}
	if err := h.store.Remove(copyPath); err != nil {
		t.Fatal(err)
	}
	h.replay()
	if status := requireSettled(t, h.store); status.Conflicts != 0 {
		t.Fatalf("conflict returned: %+v", status)
	}
	requireRemote(t, b, "notes.txt", "same text")
	requireRead(t, h.store, "notes.txt", "same text")
	if left := b.conflictPaths(); len(left) != 0 {
		t.Fatalf("copy still on the server: %v", left)
	}
	if _, err := h.store.Stat(copyPath); err == nil {
		t.Fatal("copy still listed locally")
	}
}

// Saving a merged text over the original while its conflict is still open:
// the save is an ordinary edit of the server's version, the conflict copy
// keeps the Mac's own version, and a server change after the merge was
// prepared is caught instead of overwritten.
func TestStoreMergedSaveOverConflictedOriginalUploadsAndKeepsCopy(t *testing.T) {
	b := newMemoryBackend(false)
	b.seed("notes.txt", "baseline", false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "notes.txt", "baseline")
	requireWrite(t, h.store, "notes.txt", "mine")
	op := requireStatus(t, h.store).Transfers[0]
	b.seed("notes.txt", "theirs", false)
	h.replay()
	waitConflictSettled(t, h.store, 1)
	copyPath := conflictPathFor(op)
	requireRead(t, h.store, "notes.txt", "theirs")

	if err := h.store.Pause(true); err != nil {
		t.Fatal(err)
	}
	requireWrite(t, h.store, "notes.txt", "theirs + mine")
	if err := h.store.Resolve(op.ID, "keepRemote"); err != nil {
		t.Fatal(err)
	}
	h.replay()
	if status := requireSettled(t, h.store); status.Conflicts != 0 {
		t.Fatalf("merged save conflicted: %+v", status)
	}
	requireRemote(t, b, "notes.txt", "theirs + mine")
	requireRemote(t, b, copyPath, "mine")
	requireRead(t, h.store, copyPath, "mine")

	// A later server change that the next merged save did not see is preserved.
	if err := h.store.Pause(true); err != nil {
		t.Fatal(err)
	}
	requireWrite(t, h.store, "notes.txt", "second merge")
	b.seed("notes.txt", "changed again on the server", false)
	h.replay()
	waitConflictSettled(t, h.store, 1)
	requireRemote(t, b, "notes.txt", "changed again on the server")
}
