package attachmentarchive

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"strings"
	"testing"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

type archiveSlotFixture struct {
	remote.Backend
	entries     []remote.Entry
	files       map[string]string
	directories map[string][]remote.Entry
	listErrors  map[string]error
}

func (f *archiveSlotFixture) List(_ context.Context, name string) ([]remote.Entry, error) {
	if f.directories != nil {
		return f.directories[name], f.listErrors[name]
	}
	return f.entries, nil
}

func (f *archiveSlotFixture) Open(_ context.Context, name string, _, _ int64) (io.ReadCloser, error) {
	data, ok := f.files[name]
	if !ok {
		return nil, remote.ErrNotFound
	}
	return io.NopCloser(strings.NewReader(data)), nil
}

func (f *archiveSlotFixture) add(body string, nonce string) {
	name := fmt.Sprintf("records/test/%x-%s", sha256.Sum256([]byte(body)), nonce)
	f.entries = append(f.entries, remote.Entry{Path: name, Version: remote.Version{Exists: true, Size: int64(len(body))}})
	f.files[name] = body
}

func TestArchiveSlotIgnoresPendingAndAcceptsOnlyEquivalentManifestVersions(t *testing.T) {
	ctx := context.Background()
	f := &archiveSlotFixture{files: make(map[string]string), entries: []remote.Entry{{Path: "records/test/pending-test"}}}
	if _, err := readArchiveSlot(ctx, f, "records/test", ""); !errors.Is(err, remote.ErrNotFound) {
		t.Fatalf("abandoned staging was visible: %v", err)
	}
	original := `{"path":"file.jsonl","archived":123}`
	f.add(original, strings.Repeat("0", 32))
	f.add(`{"path":"file.jsonl","archived":456}`, strings.Repeat("1", 32))
	commit, err := readArchiveSlot(ctx, f, "records/test", "")
	if err != nil || f.files[commit.entry.Path] != original {
		t.Fatalf("matching versions did not resolve to the same entry: %+v, %v", commit, err)
	}
	f.add(`{"path":"other.jsonl","archived":456}`, strings.Repeat("2", 32))
	if _, err := readArchiveSlot(ctx, f, "records/test", ""); !errors.Is(err, errArchiveChecksum) {
		t.Fatalf("different records were accepted as identical: %v", err)
	}
}

func TestListArchiveManifestsSkipsOnlyDamagedSlots(t *testing.T) {
	const base = "root"
	const broken = "10000000-0000-4000-8000-000000000001"
	const pending = "10000000-0000-4000-8000-000000000002"
	const valid = "10000000-0000-4000-8000-000000000003"
	object := strings.Repeat("a", 64) + "-" + strings.Repeat("b", 32)
	f := &archiveSlotFixture{
		directories: map[string][]remote.Entry{
			base + "/records": {
				{Path: base + "/records/" + broken, Version: remote.Version{IsDir: true}},
				{Path: base + "/records/" + pending, Version: remote.Version{IsDir: true}},
				{Path: base + "/records/" + valid, Version: remote.Version{IsDir: true}},
			},
			base + "/records/" + broken:  {{Path: object}}, // invalid committed size
			base + "/records/" + pending: {{Path: "pending-0000"}},
			base + "/records/" + valid:   {{Path: object, Version: remote.Version{Size: 50}}},
		},
		listErrors: make(map[string]error),
	}
	got, damaged, err := listArchiveManifests(t.Context(), f, base, true)
	if err != nil || len(damaged) != 1 || damaged[0].id != broken || len(got) != 1 || got[0].id != valid {
		t.Fatalf("list of valid records: %+v, damaged %+v, %v", got, damaged, err)
	}
	f.listErrors[base+"/records/"+pending] = remote.ErrOffline
	if _, _, err := listArchiveManifests(t.Context(), f, base, true); !errors.Is(err, remote.ErrOffline) {
		t.Fatalf("the offline error was hidden: %v", err)
	}
}

func TestArchiveInventoryRequiresCommittedRecordsAndObjects(t *testing.T) {
	const base = "root"
	const recordID = "10000000-0000-4000-8000-000000000001"
	const compressedID = "10000000-0000-4000-8000-000000000002.codex-zstd"
	const pendingID = "10000000-0000-4000-8000-000000000003"
	records := base + "/records"
	objects := base + "/objects"
	hash := strings.Repeat("a", 64)
	missing := strings.Repeat("a", 63) + "b"
	shard := objects + "/aa"
	directory := func(name string) remote.Entry {
		return remote.Entry{Path: name, Version: remote.Version{IsDir: true}}
	}
	commit := remote.Entry{Path: hash + "-" + strings.Repeat("b", 32), Version: remote.Version{Size: 128}}
	f := &archiveSlotFixture{
		directories: map[string][]remote.Entry{
			records:                      {directory(records + "/" + recordID), directory(records + "/" + compressedID), directory(records + "/" + pendingID)},
			records + "/" + recordID:     {commit},
			records + "/" + compressedID: {commit},
			records + "/" + pendingID:    {{Path: "pending-0000"}},
			objects:                      {directory(shard)},
			shard:                        {directory(shard + "/" + hash), directory(shard + "/" + missing)},
			shard + "/" + hash:           {commit},
			shard + "/" + missing:        {{Path: "pending-0000"}},
		},
	}
	got, err := archiveInventory(t.Context(), f, base)
	want := recordID + ".json," + compressedID + "," + hash + ".bin"
	if err != nil || strings.Join(got, ",") != want {
		t.Fatalf("inventory: got %v (%v), want %s", got, err, want)
	}
}
