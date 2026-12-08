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
	entries []remote.Entry
	files   map[string]string
}

func (f *archiveSlotFixture) List(context.Context, string) ([]remote.Entry, error) {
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
