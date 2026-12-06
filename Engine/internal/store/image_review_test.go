package store_test

import (
	"bytes"
	"errors"
	"image"
	"image/color"
	"image/png"
	"testing"

	"github.com/Sigurd-git/harborleaf/engine/internal/store"
)

func conflictPNG(t *testing.T, value uint8) string {
	t.Helper()
	img := image.NewNRGBA(image.Rect(0, 0, 2, 2))
	img.SetNRGBA(0, 0, color.NRGBA{R: value, A: 255})
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatal(err)
	}
	return buf.String()
}

func TestImageReviewUsesConflictCopiesAndChecksBytesOnSelection(t *testing.T) {
	b := newMemoryBackend(true)
	base, local, server := conflictPNG(t, 1), conflictPNG(t, 2), conflictPNG(t, 3)
	b.seed("photo.png", base, false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "photo.png", base)
	requireWrite(t, h.store, "photo.png", local)
	op := requireStatus(t, h.store).Transfers[0]
	b.seed("photo.png", server, false)
	h.replay()
	waitConflictSettled(t, h.store, 1)
	review, err := h.store.ReviewImages(t.Context(), op.ID)
	if err != nil {
		t.Fatal(err)
	}
	if review.Local.SHA256 != digest(local) || review.Server.SHA256 != digest(server) {
		t.Fatal("wrong conflict versions")
	}
	// The memory backend preserves weak metadata and second-resolution mtime.
	changed := server[:len(server)-1] + "!"
	b.seed("photo.png", changed, false)
	if err := h.store.ResolveImages(op.ID, "keepLocal", digest(server), digest(local)); !errors.Is(err, store.ErrConflictChanged) {
		t.Fatalf("server changed: %v", err)
	}
	requireRemote(t, b, "photo.png", changed)
	b.seed("photo.png", server, false)
	requireRead(t, h.store, "photo.png", server)
	h.offline()
	review, err = h.store.ReviewImages(t.Context(), op.ID)
	if err != nil || review.Server.SHA256 != digest(server) {
		t.Fatalf("cached review: %v", err)
	}
	copyPath := conflictPathFor(op)
	requireWrite(t, h.store, copyPath, local[:len(local)-1]+"?")
	if err := h.store.ResolveImages(op.ID, "keepBoth", digest(server), digest(local)); !errors.Is(err, store.ErrConflictChanged) {
		t.Fatalf("local changed: %v", err)
	}
	requireWrite(t, h.store, copyPath, local)
	if err := h.store.ResolveImages(op.ID, "keepLocal", digest(server), digest(local)); err != nil {
		t.Fatal(err)
	}
	h.replay()
	requireSettled(t, h.store)
	requireRemote(t, b, "photo.png", local)
}

func TestImageReviewMoveUsesOccupiedDestination(t *testing.T) {
	b := newMemoryBackend(false)
	local, server := conflictPNG(t, 10), conflictPNG(t, 99)
	b.seed("source.png", local, false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "source.png", local)
	if err := h.store.Rename("source.png", "destination.png"); err != nil {
		t.Fatal(err)
	}
	op := requireStatus(t, h.store).Transfers[0]
	b.seed("destination.png", server, false)
	h.replay()
	waitConflictSettled(t, h.store, 1)
	review, err := h.store.ReviewImages(t.Context(), op.ID)
	if err != nil {
		t.Fatal(err)
	}
	if review.Server.SHA256 != digest(server) || review.Local.SHA256 != digest(local) {
		t.Fatal("move review did not use the occupied destination and preserved source")
	}
	if err := h.store.ResolveImages(op.ID, "keepRemote", review.Server.SHA256, review.Local.SHA256); err != nil {
		t.Fatal(err)
	}
	requireRemote(t, b, "destination.png", server)
	requireRemote(t, b, conflictPathFor(op), local)
}
