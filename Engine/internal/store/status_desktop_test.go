package store

import (
	"maps"
	"testing"
)

func TestDesktopStatusKeepsGlobalCountsAndCurrentFolderBadges(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	dir := insertMetadataTestNode(t, s, 1, "dir", true)
	sub := insertMetadataTestNode(t, s, dir, "sub", true)
	missing := insertMetadataTestNode(t, s, sub, "missing", false)
	file := insertMetadataTestNode(t, s, dir, "file", false)
	insertMetadataTestNode(t, s, 1, "elsewhere", false)
	s.mu.Unlock()
	watchSQL(t, s, `UPDATE nodes SET complete=0 WHERE id=?`, missing)

	folder := "dir"
	check := func(want map[string]string, pinTotal, pinReady, conflicts int) {
		t.Helper()
		full, err := s.Status()
		if err != nil {
			t.Fatal(err)
		}
		visible, err := s.DesktopStatus(&folder, true)
		if err != nil {
			t.Fatal(err)
		}
		if !maps.Equal(visible.Badges, want) || len(visible.Cached) != 0 || visible.PinTotal != pinTotal || visible.PinReady != pinReady || visible.Conflicts != conflicts {
			t.Fatalf("folder status: badges=%v cached=%v pins=%d/%d conflicts=%d", visible.Badges, visible.Cached, visible.PinReady, visible.PinTotal, visible.Conflicts)
		}
		for name, badge := range visible.Badges {
			if full.Badges[name] != badge {
				t.Fatalf("full status has %s=%q, folder has %q", name, full.Badges[name], badge)
			}
		}
		summary, err := s.DesktopStatus(nil, false)
		if err != nil {
			t.Fatal(err)
		}
		if len(summary.Badges)+len(summary.Transfers) != 0 || summary.PinTotal != full.PinTotal || summary.PinReady != full.PinReady || summary.transferCounts != full.transferCounts || summary.Conflicts != full.Conflicts || len(visible.Transfers) != len(full.Transfers) {
			t.Fatalf("desktop summary or transfer page differs from full status: %+v", summary)
		}
	}
	check(map[string]string{"dir/sub": "online", "dir/file": "online"}, 0, 0, 0)
	watchSQL(t, s, `INSERT INTO pins(node) VALUES(?)`, dir)
	watchOperation(t, s, file, "dir/file", "conflict", "remote changed")
	check(map[string]string{"dir/sub": "downloading", "dir/file": "conflict"}, 4, 1, 1)
	watchSQL(t, s, `INSERT INTO pin_exclusions(node) VALUES(?)`, sub)
	check(map[string]string{"dir/sub": "online", "dir/file": "conflict"}, 2, 2, 1)
	watchSQL(t, s, `UPDATE nodes SET name='moved' WHERE id=?`, file)
	check(map[string]string{"dir/sub": "online", "dir/moved": "conflict"}, 2, 2, 1)
	folder = "dir/moved/deleted"
	check(nil, 2, 2, 1)
}
