package store

import (
	"testing"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

func TestPinPassSkipsEnumerationOfExcludedDirectory(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	excluded := insertMetadataTestNode(t, s, 1, "excluded", true)
	s.mu.Unlock()
	watchSQL(t, s, `UPDATE nodes SET refreshed=? WHERE id=1`, time.Now().UnixNano())
	watchSQL(t, s, `UPDATE nodes SET enumerated=0 WHERE id=?`, excluded)
	if err := s.Pin(""); err != nil {
		t.Fatal(err)
	}
	if err := s.Unpin("excluded"); err != nil {
		t.Fatal(err)
	}

	b := &directorySyncBackend{sync: func(string) (remote.DirectoryDelta, error) {
		return remote.DirectoryDelta{Full: true}, nil
	}}
	s.backend = b
	s.online.Store(true)
	s.pinPass()
	if len(b.calls) != 0 {
		t.Fatalf("pin pass enumerated an excluded directory: %q", b.calls)
	}
	requireWatchedMatchesStatus(t, s, []string{"", "excluded"}, map[string]string{"": "ready", "excluded": "online"})

	if err := s.Pin("excluded"); err != nil {
		t.Fatal(err)
	}
	s.pinPass()
	if len(b.calls) != 1 {
		t.Fatalf("pin pass did not enumerate the retained directory: %q", b.calls)
	}
	requireWatchedMatchesStatus(t, s, []string{"", "excluded"}, map[string]string{"": "ready", "excluded": "ready"})
}
