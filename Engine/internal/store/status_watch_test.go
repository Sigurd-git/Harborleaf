package store

import (
	"fmt"
	"os"
	"reflect"
	"strings"
	"testing"
	"time"
)

func requireWatchedMatchesStatus(t *testing.T, s *Store, paths []string, want map[string]string) {
	t.Helper()
	full, err := s.Status()
	if err != nil {
		t.Fatal(err)
	}
	watched, err := s.WatchedStatus(paths)
	if err != nil {
		t.Fatal(err)
	}
	selected := map[string]string{}
	for _, p := range paths {
		if badge, ok := full.Badges[p]; ok {
			selected[p] = badge
		}
	}
	if !reflect.DeepEqual(watched.Badges, selected) || !reflect.DeepEqual(watched.Badges, want) {
		t.Fatalf("badge mismatch: watched=%v full-selected=%v want=%v", watched.Badges, selected, want)
	}
	if watched.Version != full.Version || watched.PID != full.PID || watched.VolumeID != full.VolumeID || watched.Online != full.Online || watched.Paused != full.Paused || watched.Initialized != full.Initialized || watched.IdentityBlocked != full.IdentityBlocked || watched.OutOfSpace != full.OutOfSpace || watched.Queued != full.Queued || watched.Uploading != full.Uploading || watched.Errors != full.Errors || watched.Conflicts != full.Conflicts {
		t.Fatalf("global watch flags/counts diverged: watched=%+v full=%+v", watched, full)
	}
}
func watchSQL(t *testing.T, s *Store, query string, args ...any) {
	t.Helper()
	s.mu.Lock()
	_, err := s.db.Exec(query, args...)
	s.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
}
func watchOperation(t *testing.T, s *Store, node int64, p, state, message string) {
	t.Helper()
	watchSQL(t, s, `INSERT INTO ops(id,node,kind,path,base,generation,size,mtime,state,error,depends) VALUES(?,?,'upload',?,'{}',0,17,1,?,?,'[]')`, uuid(), node, p, state, message)
}
func TestWatchedStatusMatchesAllSixStates(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	ids := map[string]int64{}
	for _, name := range []string{"online", "ready", "downloading", "pending", "error", "conflict"} {
		ids[name] = insertMetadataTestNode(t, s, 1, name, false)
	}
	s.mu.Unlock()
	watchSQL(t, s, `INSERT INTO pins(node) VALUES(?),(?)`, ids["ready"], ids["downloading"])
	watchSQL(t, s, `UPDATE nodes SET complete=0 WHERE id=?`, ids["downloading"])
	watchOperation(t, s, ids["pending"], "pending", "queued", "")
	watchOperation(t, s, ids["error"], "error", "retry", "isolated failure")
	watchSQL(t, s, `UPDATE ops SET tries=2,reason_code='permission_denied' WHERE node=?`, ids["error"])
	watchOperation(t, s, ids["conflict"], "conflict", "conflict", "remote changed")
	paths := []string{"online", "ready", "downloading", "pending", "error", "conflict", "missing", "pending"}
	want := map[string]string{"online": "online", "ready": "ready", "downloading": "downloading", "pending": "pending", "error": "error", "conflict": "conflict"}
	requireWatchedMatchesStatus(t, s, paths, want)
	// Flags and global counts must remain independent of the chosen badge subset.
	s.online.Store(true)
	s.initialized.Store(true)
	s.paused.Store(true)
	s.space.Store(true)
	s.blocked.Store(true)
	requireWatchedMatchesStatus(t, s, []string{"online"}, map[string]string{"online": "online"})
	status, err := s.WatchedStatus(paths)
	if err != nil {
		t.Fatal(err)
	}
	if status.Online || status.Queued != 2 || status.Errors != 1 || status.Conflicts != 1 {
		t.Fatalf("blocked/global counts: %+v", status)
	}
}
func TestWatchedStatusDirtyWritesOverridePinnedReady(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	id := insertMetadataTestNode(t, s, 1, "edited", false)
	s.mu.Unlock()
	if err := s.Pin("edited"); err != nil {
		t.Fatal(err)
	}
	requireWatchedMatchesStatus(t, s, []string{"edited"}, map[string]string{"edited": "ready"})
	notification := s.StatusEvents()
	file, err := s.OpenFile("edited", os.O_RDWR, 0600)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = file.Write([]byte("local write")); err != nil {
		t.Fatal(err)
	}
	if err = file.Close(); err != nil {
		t.Fatal(err)
	}
	select {
	case <-notification:
	case <-time.After(time.Second):
		t.Fatal("durable write did not notify watchers")
	}
	requireWatchedMatchesStatus(t, s, []string{"edited"}, map[string]string{"edited": "pending"})
	// Automatic retry remains pending; a node conflict overrides every
	// operation state, even if the conflict operation was already resolved.
	watchSQL(t, s, `UPDATE ops SET state='retry',error='retry error' WHERE node=?`, id)
	requireWatchedMatchesStatus(t, s, []string{"edited"}, map[string]string{"edited": "pending"})
	watchSQL(t, s, `UPDATE nodes SET conflict=1 WHERE id=?`, id)
	requireWatchedMatchesStatus(t, s, []string{"edited"}, map[string]string{"edited": "conflict"})
	watchSQL(t, s, `UPDATE ops SET state='resolved' WHERE node=?`, id)
	requireWatchedMatchesStatus(t, s, []string{"edited"}, map[string]string{"edited": "conflict"})
}
func TestWatchedStatusConflictAndUploadingPrecedence(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	id := insertMetadataTestNode(t, s, 1, "file", false)
	s.mu.Unlock()
	watchOperation(t, s, id, "file", "uploading", "old retry message")
	requireWatchedMatchesStatus(t, s, []string{"file"}, map[string]string{"file": "pending"})
	watchOperation(t, s, id, "file", "conflict", "remote conflict")
	requireWatchedMatchesStatus(t, s, []string{"file"}, map[string]string{"file": "conflict"})
	watchSQL(t, s, `UPDATE ops SET state='cancelled' WHERE state='conflict'`)
	requireWatchedMatchesStatus(t, s, []string{"file"}, map[string]string{"file": "pending"})
	watchSQL(t, s, `UPDATE ops SET state='done' WHERE state='uploading'`)
	requireWatchedMatchesStatus(t, s, []string{"file"}, map[string]string{"file": "online"})
}
func TestWatchedStatusDirectoryPinUsesRecursiveAvailability(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	dir := insertMetadataTestNode(t, s, 1, "dir", true)
	insertMetadataTestNode(t, s, dir, "ready", false)
	sub := insertMetadataTestNode(t, s, dir, "sub", true)
	incomplete := insertMetadataTestNode(t, s, sub, "incomplete", false)
	deleted := insertMetadataTestNode(t, s, dir, "deleted", false)
	s.mu.Unlock()
	watchSQL(t, s, `UPDATE nodes SET complete=0 WHERE id IN (?,?)`, incomplete, deleted)
	watchSQL(t, s, `UPDATE nodes SET deleted=1 WHERE id=?`, deleted)
	if err := s.Pin("dir"); err != nil {
		t.Fatal(err)
	}
	paths := []string{"dir", "dir/ready", "dir/sub", "dir/sub/incomplete", "dir/deleted", "missing"}
	want := map[string]string{"dir": "downloading", "dir/ready": "ready", "dir/sub": "downloading", "dir/sub/incomplete": "downloading"}
	requireWatchedMatchesStatus(t, s, paths, want)
	watchSQL(t, s, `UPDATE nodes SET complete=1 WHERE id=?`, incomplete)
	for _, p := range []string{"dir", "dir/sub", "dir/sub/incomplete"} {
		want[p] = "ready"
	}
	requireWatchedMatchesStatus(t, s, paths, want)
	// A directory with all known file bytes cached remains downloading until
	// every nested collection has actually been enumerated.
	watchSQL(t, s, `UPDATE nodes SET enumerated=0 WHERE id=?`, sub)
	want["dir"], want["dir/sub"] = "downloading", "downloading"
	requireWatchedMatchesStatus(t, s, paths, want)
	// Explicit child pin survives removing the inherited parent rule.
	if err := s.Pin("dir/ready"); err != nil {
		t.Fatal(err)
	}
	if err := s.Unpin("dir"); err != nil {
		t.Fatal(err)
	}
	want = map[string]string{"dir": "online", "dir/ready": "ready", "dir/sub": "online", "dir/sub/incomplete": "online"}
	requireWatchedMatchesStatus(t, s, paths, want)
}
func TestWatchedStatusSelectionValidationAndRemoved(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	insertMetadataTestNode(t, s, 1, "visible 空%", false)
	insertMetadataTestNode(t, s, 1, "unselected", false)
	s.mu.Unlock()
	paths := []string{"", "visible 空%", "missing", "visible 空%"}
	requireWatchedMatchesStatus(t, s, paths, map[string]string{"": "online", "visible 空%": "online"})
	old := s.StatusEvents()
	if err := s.Remove("visible 空%"); err != nil {
		t.Fatal(err)
	}
	select {
	case <-old:
	case <-time.After(time.Second):
		t.Fatal("remove did not publish status change")
	}
	requireWatchedMatchesStatus(t, s, paths, map[string]string{"": "online"})
	current := s.StatusEvents()
	if current == old {
		t.Fatal("StatusEvents reused closed generation")
	}
	select {
	case <-current:
		t.Fatal("new status generation already closed")
	default:
	}
	for _, p := range []string{"/file", "./file", "file/", "a//b", "a/../b", "a\x00b"} {
		if _, err := s.WatchedStatus([]string{p}); err == nil {
			t.Errorf("invalid path accepted: %q", p)
		}
	}
	many := make([]string, 257)
	for i := range many {
		many[i] = fmt.Sprint(i)
	}
	if _, err := s.WatchedStatus(many); err == nil {
		t.Fatal("257 paths accepted")
	}
	if empty, err := s.WatchedStatus(nil); err != nil || len(empty.Badges) != 0 {
		t.Fatalf("local empty selection: %+v %v", empty, err)
	}
	// A long but canonical missing name is local-only; it must not cause a remote
	// lookup or be confused with a selected namespace node.
	if status, err := s.WatchedStatus([]string{strings.Repeat("x", 1024)}); err != nil || len(status.Badges) != 0 {
		t.Fatalf("missing path: %+v %v", status, err)
	}
}

func TestWatchedStatusRejectsControlCharacterPaths(t *testing.T) {
	s := newMetadataTestStore(t)
	for _, test := range []struct{ name, path string }{{"CR", "a\rb"}, {"LF", "a\nb"}} {
		t.Run(test.name, func(t *testing.T) {
			if _, err := s.WatchedStatus([]string{test.path}); err == nil {
				t.Errorf("control-character path accepted: %q", test.path)
			}
		})
	}
}
func TestWatchedStatusAccepts256SelectedPaths(t *testing.T) {
	s := newMetadataTestStore(t)
	paths := make([]string, 256)
	want := make(map[string]string, len(paths))
	s.mu.Lock()
	for index := range paths {
		paths[index] = fmt.Sprintf("selected-%03d 空%%", index)
		insertMetadataTestNode(t, s, 1, paths[index], false)
		want[paths[index]] = "online"
	}
	s.mu.Unlock()
	requireWatchedMatchesStatus(t, s, paths, want)
}

func TestWatchedStatusInvalidSelectionIsRejectedAtomically(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	insertMetadataTestNode(t, s, 1, "valid", false)
	s.mu.Unlock()
	for _, invalid := range []string{"../outside", "a\x00b", "a\rb", "a\nb"} {
		status, err := s.WatchedStatus([]string{"valid", invalid})
		if err == nil || len(status.Badges) != 0 {
			t.Errorf("invalid selection exposed partial result: path=%q status=%+v err=%v", invalid, status, err)
		}
	}
}
