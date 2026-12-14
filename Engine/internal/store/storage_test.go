package store

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func requireStorageFile(t *testing.T, s *Store, id int64, want bool) {
	t.Helper()
	_, err := os.Stat(s.content(id))
	if (want && err != nil) || (!want && !errors.Is(err, os.ErrNotExist)) {
		t.Fatalf("content %d present=%v want=%v err=%v", id, err == nil, want, err)
	}
}

func TestStorageSeparateCleanupWithInheritedOfflineRules(t *testing.T) {
	s := newMetadataTestStore(t)
	kept := trimTestCleanFile(t, s, "kept")
	ordinary := trimTestCleanFile(t, s, "ordinary")
	gone := trimTestCleanFile(t, s, "gone")
	nested := trimTestCleanFile(t, s, "nested")
	storageExec(t, s, `INSERT INTO nodes(parent,name,dir,mtime,complete,enumerated) VALUES(1,'except',1,1,1,1)`)
	storageExec(t, s, `UPDATE nodes SET parent=(SELECT id FROM nodes WHERE name='except') WHERE id IN (?,?)`, ordinary.Node, nested.Node)
	storageExec(t, s, `UPDATE nodes SET deleted=1 WHERE id=?`, gone.Node)
	for _, rule := range []struct {
		path string
		keep bool
	}{{"", true}, {"except", false}, {"except/nested", true}} {
		action := s.Unpin
		if rule.keep {
			action = s.Pin
		}
		if err := action(rule.path); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := s.EvictWithResult(""); !errors.Is(err, ErrEvictPinned) {
		t.Fatalf("fixture root isn't pinned: %v", err)
	}
	before := requireStorage(t, s, "storageReport")
	if !before.RootPinned || before.Exclusions != 1 || before.PinRules != 2 || before.CacheBytes == 0 || before.DeletedBytes == 0 || before.OfflineBytes == 0 {
		t.Fatalf("bad initial breakdown %+v", before)
	}
	for _, id := range []int64{kept.Node, ordinary.Node, gone.Node, nested.Node} {
		requireStorageFile(t, s, id, true)
	}
	cleaned := requireStorage(t, s, "reclaimStorage")
	requireStorageFile(t, s, gone.Node, false)
	requireStorageFile(t, s, ordinary.Node, true)
	if cleaned.DeletedBytes != 0 || cleaned.CacheBytes != before.CacheBytes {
		t.Fatalf("reclaim touched ordinary cache: %+v", cleaned)
	}
	released := requireStorage(t, s, "releaseCache")
	requireStorageFile(t, s, ordinary.Node, false)
	retry := requireStorage(t, s, "releaseCache")
	if released.CacheBytes != 0 || retry.ReleasedBytes != 0 {
		t.Fatalf("release/retry %+v %+v", released, retry)
	}
	for _, d := range []StorageReport{cleaned, released, retry} {
		if d.OfflineBytes != before.OfflineBytes || !d.RootPinned || d.PinRules != before.PinRules || d.Exclusions != before.Exclusions {
			t.Fatalf("offline changed: %+v", d)
		}
	}
	for _, item := range []*Operation{kept, nested} {
		if data, err := os.ReadFile(s.content(item.Node)); err != nil || string(data) != item.Path+" cached bytes" {
			t.Fatalf("lost offline content %q %v", data, err)
		}
	}
}

func TestStorageProtectsRecoveryDataAndUnknownFiles(t *testing.T) {
	s := newMetadataTestStore(t)
	var keep []*Operation
	for _, name := range []string{"journal", "pending", "conflict", "opened", "trash", "snapshot", "dependency", "transfer", "stream", "unpublished", "unknown-parent", "ancestor", "live-journal", "downloading", "upload-worker"} {
		o := trimTestCleanFile(t, s, name)
		keep = append(keep, o)
		if name != "live-journal" {
			storageExec(t, s, `UPDATE nodes SET deleted=1 WHERE id=?`, o.Node)
		}
		switch name {
		case "journal", "live-journal":
			storageExec(t, s, `INSERT INTO chunks(node,generation,offset,length,data) VALUES(?,2,1,4,'edit')`, o.Node)
		case "pending":
			storageExec(t, s, `UPDATE ops SET state='verify' WHERE id=?`, o.ID)
		case "conflict":
			storageExec(t, s, `UPDATE nodes SET conflict=1 WHERE id=?`, o.Node)
		case "opened":
			s.inuse[o.Node]++
		case "downloading":
			s.downloads.Store(o.Node, &downloadProgress{})
		case "upload-worker":
			s.active[o.ID] = true
		case "trash":
			storageExec(t, s, `INSERT INTO trash(id,node,original_path,trashed_path,deleted_at,size,is_directory) VALUES('trash',?,'old','new','now',1,0)`, o.Node)
			storageExec(t, s, `INSERT INTO trash_members VALUES('trash',?)`, o.Node)
		case "snapshot":
			if err := os.WriteFile(s.snapshotFile(o.ID), []byte("restore"), 0600); err != nil {
				t.Fatal(err)
			}
		case "dependency":
			storageExec(t, s, `UPDATE ops SET depends=? WHERE state='verify'`, encode([]string{o.ID}))
		case "transfer", "stream":
			key := o.Node
			if name == "stream" {
				key = -key
			}
			guard := s.nodeLock(key)
			guard.Lock()
			defer guard.Unlock()
		case "unpublished":
			storageExec(t, s, `UPDATE nodes SET base='{}' WHERE id=?`, o.Node)
		case "unknown-parent":
			storageExec(t, s, `UPDATE nodes SET parent=999999 WHERE id=?`, o.Node)
		case "ancestor":
			storageExec(t, s, `INSERT INTO nodes(parent,name,dir,deleted,mtime) VALUES(1,'old-directory',1,1,1)`)
			storageExec(t, s, `UPDATE nodes SET parent=(SELECT id FROM nodes WHERE name='old-directory') WHERE id=?`, o.Node)
			storageExec(t, s, `UPDATE ops SET node=(SELECT id FROM nodes WHERE name='old-directory'),kind='move',state='retry' WHERE id=?`, o.ID)
		}
	}
	unknown := filepath.Join(s.opts.Path, "content", "unclassified.bin")
	for _, p := range []string{unknown, s.content(77777)} {
		if err := os.WriteFile(p, []byte("unknown"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	trimTestLimit(t, s)
	s.trimCache()
	if err := s.Evict("live-journal"); !errors.Is(err, ErrEvictPending) {
		t.Fatalf("path eviction bypassed journal protection: %v", err)
	}
	for _, action := range []string{"storageReport", "reclaimStorage", "releaseCache"} {
		report := requireStorage(t, s, action)
		if report.ProtectedBytes == 0 || report.SnapshotBytes == 0 || report.SnapshotCount != 1 || report.DeletedBytes != 0 || report.CacheBytes != 0 {
			t.Fatalf("%s eligible recovery content: %+v", action, report)
		}
		for _, o := range keep {
			requireStorageFile(t, s, o.Node, true)
		}
		requireStorageFile(t, s, 77777, true)
		if _, err := os.Stat(unknown); err != nil {
			t.Fatal(err)
		}
	}
}

func TestStorageKeepsWritesThroughOpenUnlinkedHandle(t *testing.T) {
	s := newMetadataTestStore(t)
	o := trimTestCleanFile(t, s, "opened")
	file, err := s.OpenFile(o.Path, os.O_RDWR, 0600)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	if err := s.Remove(o.Path); err != nil {
		t.Fatal(err)
	}
	deletion, err := scanOp(s.db.QueryRow(`SELECT `+opCols+` FROM ops WHERE node=? AND kind='delete'`, o.Node))
	if err != nil {
		t.Fatal(err)
	}
	if err := s.finishDelete(deletion); err != nil {
		t.Fatal(err)
	}
	requireStorage(t, s, "reclaimStorage")
	requireStorageFile(t, s, o.Node, true)
	if _, err := file.Write([]byte("edit")); err != nil {
		t.Fatal(err)
	}
	if err := file.Close(); err != nil {
		t.Fatal(err)
	}
	s.trimCache()
	if d := requireStorage(t, s, "reclaimStorage"); d.ProtectedBytes == 0 || d.DeletedBytes != 0 {
		t.Fatalf("unlinked write lost its recovery base: %+v", d)
	}
	requireStorageFile(t, s, o.Node, true)
}

func TestStorageRechecksBeforeCommitAndRetriesAfterInterruption(t *testing.T) {
	s := newMetadataTestStore(t)
	stale := trimTestCleanFile(t, s, "old")
	storageExec(t, s, `UPDATE nodes SET deleted=1 WHERE id=?`, stale.Node)
	storageExec(t, s, `INSERT OR REPLACE INTO ranges(node,start,end) VALUES(?,0,?)`, stale.Node, stale.Size)
	replacement := trimTestCleanFile(t, s, "old")
	s.opts.Failpoint = func(name string) {
		if name == "before-storage-recheck" {
			s.inuse[stale.Node]++
		}
	}
	requireStorage(t, s, "reclaimStorage")
	requireStorageFile(t, s, stale.Node, true)
	delete(s.inuse, stale.Node)
	s.opts.Failpoint = nil
	backgroundTestCommitHook(t, s, func() int { return 1 })
	_, err := s.ManageStorage(t.Context(), "reclaimStorage")
	backgroundTestCommitHook(t, s, nil)
	if err == nil {
		t.Fatal("failed commit reported success")
	}
	requireStorageFile(t, s, stale.Node, true)
	interrupted := errors.New("stop after metadata commit")
	s.opts.Failpoint = func(name string) {
		if name == "after-storage-commit" {
			var safe bool
			if err := s.db.QueryRow(`SELECT complete=0 AND NOT EXISTS(SELECT 1 FROM ranges WHERE node=?) FROM nodes WHERE id=?`, stale.Node, stale.Node).Scan(&safe); err != nil || !safe {
				t.Fatalf("metadata not durable: %v", err)
			}
			requireStorageFile(t, s, stale.Node, true)
			panic(interrupted)
		}
	}
	func() {
		defer func() {
			if got := recover(); got != interrupted {
				t.Fatalf("missed crash boundary: %v", got)
			}
		}()
		s.ManageStorage(t.Context(), "reclaimStorage")
	}()
	s.opts.Failpoint = nil
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}
	reopened, err := Open(s.opts)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()
	reopened.trimCache()
	requireStorageFile(t, reopened, stale.Node, false)
	requireStorageFile(t, reopened, replacement.Node, true)
	if d := requireStorage(t, reopened, "storageReport"); d.DeletedBytes != 0 || d.CacheBytes == 0 {
		t.Fatalf("same-name replacement changed %+v", d)
	}
}

func TestStorageRefusesIdentityBlockedCleanup(t *testing.T) {
	s := newMetadataTestStore(t)
	o := trimTestCleanFile(t, s, "held")
	storageExec(t, s, `UPDATE nodes SET deleted=1 WHERE id=?`, o.Node)
	s.blocked.Store(true)
	s.trimCache()
	if d := requireStorage(t, s, "storageReport"); !d.IdentityBlocked {
		t.Fatal("blocked state omitted")
	}
	for _, action := range []string{"reclaimStorage", "releaseCache"} {
		if _, err := s.ManageStorage(t.Context(), action); !errors.Is(err, ErrIdentity) {
			t.Fatalf("%s identity error %v", action, err)
		}
	}
	requireStorageFile(t, s, o.Node, true)
}
