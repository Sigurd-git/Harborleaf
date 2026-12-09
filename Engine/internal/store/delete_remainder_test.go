package store_test

import (
	"context"
	"errors"
	"testing"

	"github.com/Sigurd-git/harborleaf/engine/internal/store"
)

// stageRefusedFolderDeletion deletes "bundle" while the server gains items in
// "bundle/nested" which this device has never listed.
func stageRefusedFolderDeletion(t *testing.T, additions map[string]string) (*memoryBackend, *storeHarness, string) {
	t.Helper()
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
	for name, contents := range additions {
		b.seed(name, contents, false)
	}
	h.replay()
	// The outer folder stays queued behind the refused inner deletion.
	status := waitStatus(t, h.store, "refused folder deletion", func(s store.Status) bool {
		return s.Online && s.Conflicts == 1 && s.Uploading == 0
	})
	for _, item := range status.Transfers {
		if item.Path == "bundle/nested" && item.State == "conflict" {
			if item.ReasonCode != "folder_not_empty" {
				t.Fatalf("reason code: %q", item.ReasonCode)
			}
			return b, h, item.ID
		}
	}
	t.Fatalf("expected a nested folder conflict: %+v", status.Transfers)
	return nil, nil, ""
}

func remainderPaths(remainder store.DeleteRemainder) []string {
	paths := make([]string, 0, len(remainder.Entries))
	for _, entry := range remainder.Entries {
		paths = append(paths, entry.Path)
	}
	return paths
}

func TestFolderDeleteRemainderIsDeletedAfterOneReview(t *testing.T) {
	b, h, folder := stageRefusedFolderDeletion(t, map[string]string{
		"bundle/nested/new":       "new server content",
		"bundle/nested/deep/more": "unlisted subtree",
	})
	// The plain decision can only reproduce the refusal, so it is not queued.
	if err := h.store.Resolve(folder, "keepLocal"); !errors.Is(err, store.ErrFolderNotEmpty) {
		t.Fatalf("blind retry: %v", err)
	}
	if status := requireStatus(t, h.store); status.Conflicts != 1 {
		t.Fatalf("conflict replaced by a blind retry: %+v", status.Transfers)
	}
	remainder, err := h.store.ReviewDeleteRemainder(context.Background(), folder)
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"bundle/nested/deep", "bundle/nested/deep/more", "bundle/nested/new"}
	if got := remainderPaths(remainder); len(got) != len(want) || got[0] != want[0] || got[1] != want[1] || got[2] != want[2] {
		t.Fatalf("remainder: %v", got)
	}
	if !remainder.Exists || remainder.Truncated || !remainder.Entries[0].IsDirectory {
		t.Fatalf("remainder: %+v", remainder)
	}
	requireRemote(t, b, "bundle/nested/new", "new server content")
	result, err := h.store.ConfirmDeleteRemainder(context.Background(), folder, remainder.Token, nil)
	if err != nil || result.Queued != 3 || result.Kept != 0 || !result.FolderQueued {
		t.Fatalf("confirm: %+v %v", result, err)
	}
	status := requireSettled(t, h.store)
	if status.Conflicts != 0 || status.Errors != 0 {
		t.Fatalf("deletion did not converge: %+v", status.Transfers)
	}
	for _, name := range []string{"bundle", "bundle/nested", "bundle/nested/new", "bundle/nested/deep/more"} {
		if _, exists := b.contents(name); exists {
			t.Fatalf("%s survives", name)
		}
	}
	if _, err := h.store.ReviewDeleteRemainder(context.Background(), folder); err == nil {
		t.Fatal("a settled decision can be reviewed again")
	}
}

func TestFolderDeleteRemainderKeepsExcludedItemsAndTheirFolders(t *testing.T) {
	b, h, folder := stageRefusedFolderDeletion(t, map[string]string{
		"bundle/nested/keep":      "wanted",
		"bundle/nested/deep/more": "unwanted",
	})
	remainder, err := h.store.ReviewDeleteRemainder(context.Background(), folder)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := h.store.ConfirmDeleteRemainder(context.Background(), folder, remainder.Token, []string{"bundle/unlisted"}); err == nil {
		t.Fatal("accepted an exclusion outside the reviewed listing")
	}
	result, err := h.store.ConfirmDeleteRemainder(context.Background(), folder, remainder.Token, []string{"bundle/nested/keep"})
	if err != nil || result.Queued != 2 || result.Kept != 1 || result.FolderQueued {
		t.Fatalf("confirm: %+v %v", result, err)
	}
	// The outer deletion now meets the kept item and stops with its own reason.
	status := waitConflictSettled(t, h.store, 1)
	requireRemote(t, b, "bundle/nested/keep", "wanted")
	if _, exists := b.contents("bundle/nested/deep"); exists {
		t.Fatal("confirmed subtree survives")
	}
	for _, item := range status.Transfers {
		if item.State == "conflict" && (item.Path != "bundle" || item.ReasonCode != "folder_not_empty" || item.ID == folder) {
			t.Fatalf("unexpected conflict: %+v", item)
		}
	}
	requireRead(t, h.store, "bundle/nested/keep", "wanted")
}

func TestFolderDeleteRemainderConfirmationOnlyCoversTheReviewedListing(t *testing.T) {
	b, h, folder := stageRefusedFolderDeletion(t, map[string]string{"bundle/nested/new": "first"})
	remainder, err := h.store.ReviewDeleteRemainder(context.Background(), folder)
	if err != nil {
		t.Fatal(err)
	}
	b.seed("bundle/nested/late", "arrived after the review", false)
	if _, err := h.store.ConfirmDeleteRemainder(context.Background(), folder, remainder.Token, nil); !errors.Is(err, store.ErrRemainderChanged) {
		t.Fatalf("stale confirmation: %v", err)
	}
	requireRemote(t, b, "bundle/nested/new", "first")
	requireRemote(t, b, "bundle/nested/late", "arrived after the review")

	// An item changed between the confirmation and its deletion is preserved.
	remainder, err = h.store.ReviewDeleteRemainder(context.Background(), folder)
	if err != nil {
		t.Fatal(err)
	}
	if err := h.store.Pause(true); err != nil {
		t.Fatal(err)
	}
	if _, err := h.store.ConfirmDeleteRemainder(context.Background(), folder, remainder.Token, nil); err != nil {
		t.Fatal(err)
	}
	b.seed("bundle/nested/new", "rewritten after the confirmation", false)
	if err := h.store.Pause(false); err != nil {
		t.Fatal(err)
	}
	status := waitStatus(t, h.store, "changed file preserved", func(s store.Status) bool {
		_, late := b.contents("bundle/nested/late")
		return s.Online && s.Conflicts == 1 && s.Uploading == 0 && !late
	})
	requireRemote(t, b, "bundle/nested/new", "rewritten after the confirmation")
	if _, exists := b.contents("bundle/nested/late"); exists {
		t.Fatal("confirmed file survives")
	}
	for _, item := range status.Transfers {
		if item.State == "conflict" && (item.Path != "bundle/nested/new" || item.ReasonCode != "remote_changed") {
			t.Fatalf("unexpected conflict: %+v", item)
		}
	}
}

func TestFolderDeleteRemainderNeedsTheServer(t *testing.T) {
	_, h, folder := stageRefusedFolderDeletion(t, map[string]string{"bundle/nested/new": "first"})
	h.offline()
	if _, err := h.store.ReviewDeleteRemainder(context.Background(), folder); !errors.Is(err, store.ErrNeedsNetwork) {
		t.Fatalf("offline review: %v", err)
	}
	if err := h.store.Resolve(folder, "keepLocal"); !errors.Is(err, store.ErrNeedsNetwork) {
		t.Fatalf("offline blind retry: %v", err)
	}
	if status := requireStatus(t, h.store); status.Conflicts != 1 {
		t.Fatalf("conflict lost offline: %+v", status.Transfers)
	}
}
