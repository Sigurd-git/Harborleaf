package store

import "testing"

func TestCachedAvailabilityIndependentOfPinAndSyncState(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	ids := map[string]int64{}
	for _, name := range []string{"unpinned", "partial", "edited", "failed", "conflicted"} {
		ids[name] = insertMetadataTestNode(t, s, 1, name, false)
	}
	insertMetadataTestNode(t, s, 1, "directory", true)
	s.mu.Unlock()
	watchSQL(t, s, `UPDATE nodes SET complete=0 WHERE id=?`, ids["partial"])
	watchOperation(t, s, ids["edited"], "edited", "queued", "")
	watchOperation(t, s, ids["failed"], "failed", "retry", "temporary error")
	watchOperation(t, s, ids["conflicted"], "conflicted", "conflict", "remote changed")
	s.online.Store(false)
	status, err := s.Status()
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"unpinned", "edited", "failed", "conflicted"} {
		if !status.Cached[name] {
			t.Fatalf("complete local file %s unavailable: %+v", name, status.Cached)
		}
	}
	if complete, present := status.Cached["partial"]; !present || complete {
		t.Fatal("partial cache must be explicit false")
	}
	if _, present := status.Cached["directory"]; present {
		t.Fatal("directory is not a cached regular file")
	}
	if status.Badges["edited"] != "pending" || status.Badges["failed"] != "pending" || status.Badges["conflicted"] != "conflict" {
		t.Fatal("availability changed badges")
	}
}
