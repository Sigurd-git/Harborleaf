package store

import (
	"io"
	"os"
	"testing"
)

func TestFailedAccessCheckpointPreservesCachedReadAndPendingOrder(t *testing.T) {
	s := newMetadataTestStore(t)
	f, err := s.OpenFile("cached", os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := f.Write([]byte("durable cached contents")); err != nil {
		t.Fatal(err)
	}
	_ = f.Close()
	id, err := s.NodeID("cached")
	if err != nil {
		t.Fatal(err)
	}
	_, err = s.db.Exec(`CREATE TRIGGER reject_access BEFORE UPDATE OF accessed ON nodes BEGIN SELECT RAISE(ABORT,'checkpoint failure'); END`)
	if err != nil {
		t.Fatal(err)
	}
	f, err = s.Open("cached")
	if err != nil {
		t.Fatal(err)
	}
	contents, err := io.ReadAll(f)
	_ = f.Close()
	if err != nil || string(contents) != "durable cached contents" {
		t.Fatalf("cache read depends on LRU persistence: %q %v", contents, err)
	}
	if err := s.Flush(); err == nil {
		t.Fatal("checkpoint failure not reported")
	}
	s.mu.Lock()
	accessed := s.accesses[int64(id)]
	nodes, err := s.descendants(1)
	s.mu.Unlock()
	if err != nil || accessed == 0 {
		t.Fatalf("pending access was lost: %d %v", accessed, err)
	}
	for _, node := range nodes {
		if node.ID == int64(id) && node.Accessed != accessed {
			t.Fatal("eviction does not see latest access before checkpoint")
		}
	}
	if _, err := s.db.Exec(`DROP TRIGGER reject_access`); err != nil {
		t.Fatal(err)
	}
	if err := s.Flush(); err != nil {
		t.Fatal(err)
	}
	var persisted int64
	if err := s.db.QueryRow(`SELECT accessed FROM nodes WHERE id=?`, id).Scan(&persisted); err != nil || persisted != accessed {
		t.Fatalf("checkpoint retry: got %d, want %d, err %v", persisted, accessed, err)
	}
}
