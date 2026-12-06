package store_test

import (
	"bytes"
	"encoding/binary"
	"errors"
	"hash/crc32"
	"strings"
	"syscall"
	"testing"

	"github.com/Sigurd-git/harborleaf/engine/internal/store"
)

func TestImageReviewStreamsLargeOriginals(t *testing.T) {
	// A valid ancillary chunk adds bytes without changing the two-by-two image.
	const paddingSize = 25 << 20
	png := conflictPNG(t, 10)
	var original bytes.Buffer
	original.WriteString(png[:len(png)-12])
	binary.Write(&original, binary.BigEndian, uint32(paddingSize))
	crc := crc32.NewIEEE()
	original.WriteString("paDd")
	crc.Write([]byte("paDd"))
	pad := make([]byte, 64<<10)
	for n := 0; n < paddingSize; n += len(pad) {
		original.Write(pad)
		crc.Write(pad)
	}
	binary.Write(&original, binary.BigEndian, crc.Sum32())
	original.WriteString(png[len(png)-12:])
	server := original.String()
	local := conflictPNG(t, 42)
	b := newMemoryBackend(false)
	b.seed("large.png", png, false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "large.png", png)
	requireWrite(t, h.store, "large.png", local)
	op := requireStatus(t, h.store).Transfers[0]
	b.seed("large.png", server, false)
	h.replay()
	waitConflictSettled(t, h.store, 1)
	review, err := h.store.ReviewImages(t.Context(), op.ID)
	if err != nil {
		t.Fatal(err)
	}
	if review.Server.SHA256 != digest(server) || review.Local.SHA256 != digest(local) {
		t.Fatal("incomplete source digest")
	}
	if err = h.store.ResolveImages(op.ID, "keepBoth", review.Server.SHA256, review.Local.SHA256); err != nil {
		t.Fatal(err)
	}
}

func TestLargeTextMergeChecksFullSourcesAndJournalsDraft(t *testing.T) {
	b := newMemoryBackend(false)
	base := strings.Repeat("abc", 400000)
	local, server := base+"L", base+"S"
	b.seed("large.txt", base, false)
	h := newStoreHarness(t, b)
	requireRead(t, h.store, "large.txt", base)
	requireWrite(t, h.store, "large.txt", local)
	op := requireStatus(t, h.store).Transfers[0]
	b.seed("large.txt", server, false)
	h.replay()
	waitConflictSettled(t, h.store, 1)
	requireRead(t, h.store, "large.txt", server)
	draft := strings.Repeat("中文与 UTF-8\n", 140000)
	apply := func(input, serverSum, localSum string) error {
		return h.store.ApplyTextMergeReader(t.Context(), op.ID, serverSum, localSum, strings.NewReader(input))
	}
	for _, blank := range []string{"", " \t\n", strings.Repeat("　", 100000)} {
		if err := h.store.ApplyTextMerge(op.ID, store.TextMerge{ServerSHA256: digest(server), LocalSHA256: digest(local), Text: blank}); !errors.Is(err, syscall.EINVAL) {
			t.Fatalf("empty legacy merge: %v", err)
		}
		if err := apply(blank, digest(server), digest(local)); !errors.Is(err, syscall.EINVAL) {
			t.Fatalf("empty streamed merge: %v", err)
		}
	}
	for _, bad := range []string{draft + "\x00", draft + "\xff"} {
		if err := apply(bad, digest(server), digest(local)); !errors.Is(err, syscall.EINVAL) {
			t.Fatalf("invalid bytes: %v", err)
		}
	}
	if err := apply(draft, digest(base+"T"), digest(local)); !errors.Is(err, store.ErrConflictChanged) {
		t.Fatalf("bad server hash: %v", err)
	}
	if err := apply(draft, digest(server), digest(base+"T")); !errors.Is(err, store.ErrConflictChanged) {
		t.Fatalf("bad local hash: %v", err)
	}
	if err := apply(draft, digest(server), digest(local)); err != nil {
		t.Fatal(err)
	}
	h.replay()
	requireSettled(t, h.store)
	requireRemote(t, b, "large.txt", draft)
	requireRemote(t, b, conflictPathFor(op), local)
}
