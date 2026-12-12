package store

import (
	"fmt"
	"io"
	"os"
	"reflect"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

func seedAccessBatchNodes(t *testing.T, s *Store, count int) []int64 {
	t.Helper()
	s.mu.Lock()
	defer s.mu.Unlock()
	tx, err := s.db.Begin()
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	ids := make([]int64, count)
	for i := range ids {
		result, err := tx.Exec(`INSERT INTO nodes(parent,name,dir,size,mtime,complete,base) VALUES(1,?,0,0,1,1,'{}')`, fmt.Sprintf("access-%04d", i))
		if err != nil {
			t.Fatal(err)
		}
		ids[i], err = result.LastInsertId()
		if err != nil {
			t.Fatal(err)
		}
	}
	if err := tx.Commit(); err != nil {
		t.Fatal(err)
	}
	for i, id := range ids {
		s.recordAccess(id, time.Unix(1000, int64(i)))
	}
	return ids
}

func rejectAccessCheckpoints(t *testing.T, s *Store) {
	t.Helper()
	s.mu.Lock()
	_, err := s.db.Exec(`CREATE TEMP TRIGGER reject_access_batch BEFORE UPDATE OF accessed ON nodes BEGIN SELECT RAISE(ABORT,'advisory checkpoint failed'); END`)
	s.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.db != nil {
			if _, err := s.db.Exec(`DROP TRIGGER IF EXISTS reject_access_batch`); err != nil {
				t.Errorf("remove access failpoint: %v", err)
			}
		}
	})
}

func TestAccessPendingHardLimitDropsOldestAdvisoryRecord(t *testing.T) {
	s := &Store{accesses: make(map[int64]int64)}
	for id := int64(1); id <= accessPendingLimit; id++ {
		s.recordAccess(id, time.Unix(1000, id))
	}
	s.recordAccess(1, time.Unix(2000, 0))
	s.recordAccess(accessPendingLimit+1, time.Unix(2001, 0))
	if _, present := s.accesses[2]; present {
		t.Fatal("oldest pending advisory record was not dropped")
	}
	if s.accesses[1] != time.Unix(2000, 0).UnixNano() {
		t.Fatal("recently used record was dropped or lost its timestamp")
	}
	for id := int64(accessPendingLimit + 2); id < 3*accessPendingLimit; id++ {
		s.recordAccess(id, time.Unix(3000, id))
		if len(s.accesses) > accessPendingLimit || len(s.accessLRU.positions) > accessPendingLimit || s.accessLRU.order.Len() > accessPendingLimit {
			t.Fatal("pending LRU exceeded its hard bound")
		}
	}
	if len(s.accesses) != accessPendingLimit || len(s.accessLRU.positions) != accessPendingLimit || s.accessLRU.order.Len() != accessPendingLimit {
		t.Fatal("pending timestamps, positions and order diverged")
	}
	for position := s.accessLRU.order.Front(); position != nil; position = position.Next() {
		id := position.Value.(int64)
		if s.accesses[id] == 0 || s.accessLRU.positions[id] != position {
			t.Fatalf("stale or duplicate LRU entry %d", id)
		}
	}
}

func TestAccessCheckpointBatchesAndExplicitDrain(t *testing.T) {
	for _, drain := range []string{"Flush", "Close"} {
		t.Run(drain, func(t *testing.T) {
			s := newMetadataTestStore(t)
			count := 2*accessBatchLimit + 17
			seedAccessBatchNodes(t, s, count)
			var commits atomic.Int64
			backgroundTestCommitHook(t, s, func() int { commits.Add(1); return 0 })
			s.mu.Lock()
			err := s.flushAccesses()
			var persisted int
			queryErr := s.db.QueryRow(`SELECT count(*) FROM nodes WHERE accessed>0`).Scan(&persisted)
			pending := len(s.accesses)
			// Explicit draining must bypass a maintenance backoff too.
			s.accessLRU.retryAfter = time.Now().Add(accessRetryDelay)
			s.mu.Unlock()
			if err != nil || queryErr != nil || persisted != accessBatchLimit || pending != count-accessBatchLimit || commits.Load() != 1 {
				t.Fatalf("unbounded maintenance checkpoint: persisted=%d pending=%d commits=%d err=%v query=%v", persisted, pending, commits.Load(), err, queryErr)
			}
			if drain == "Flush" {
				err = s.Flush()
			} else {
				err = s.Close()
			}
			if err != nil || commits.Load() != 3 {
				t.Fatalf("explicit %s did not drain bounded batches: commits=%d err=%v", drain, commits.Load(), err)
			}
			if len(s.accesses) != 0 || len(s.accessLRU.positions) != 0 || s.accessLRU.order.Len() != 0 {
				t.Fatal("successful drain retained pending advisory records")
			}
			if drain == "Close" {
				reopened, err := Open(s.opts)
				if err != nil {
					t.Fatal(err)
				}
				defer reopened.Close()
				s = reopened
			}
			s.mu.Lock()
			queryErr = s.db.QueryRow(`SELECT count(*) FROM nodes WHERE accessed>0`).Scan(&persisted)
			s.mu.Unlock()
			if queryErr != nil || persisted != count {
				t.Fatalf("explicit %s lost pending timestamps: persisted=%d want=%d err=%v", drain, persisted, count, queryErr)
			}
		})
	}
}

func TestAccessCheckpointFailureBackoffAndReadsStayLocalAtCapacity(t *testing.T) {
	s := newMetadataTestStore(t)
	o := backgroundTestUpload(t, s, "cached-access", "cached acknowledged bytes")
	s.mu.Lock()
	s.recordAccess(o.Node, time.Now())
	s.mu.Unlock()
	rejectAccessCheckpoints(t, s)
	failureStart := time.Now()
	s.mu.Lock()
	err := s.flushAccesses()
	retryAfter := s.accessLRU.retryAfter
	_, dropErr := s.db.Exec(`DROP TRIGGER reject_access_batch`)
	for id := int64(1_000_000); id < 1_000_000+accessPendingLimit-1; id++ {
		s.recordAccess(id, time.Now())
	}
	s.mu.Unlock()
	if err == nil || dropErr != nil || retryAfter.Before(failureStart.Add(5*time.Second)) {
		t.Fatalf("failed checkpoint did not set five-second backoff: err=%v drop=%v deadline=%v", err, dropErr, retryAfter)
	}
	var commits atomic.Int64
	backgroundTestCommitHook(t, s, func() int { commits.Add(1); return 0 })
	for range 3 {
		f, err := s.Open("cached-access")
		if err != nil {
			t.Fatal(err)
		}
		data, err := io.ReadAll(f)
		f.Close()
		if err != nil || string(data) != "cached acknowledged bytes" {
			t.Fatalf("cached read failed during LRU backoff: data=%q err=%v", data, err)
		}
		s.mu.Lock()
		err = s.flushAccesses()
		pending := len(s.accesses)
		s.mu.Unlock()
		if err != nil || pending != accessPendingLimit || commits.Load() != 0 {
			t.Fatalf("read or maintenance retried checkpoint during backoff: pending=%d commits=%d err=%v", pending, commits.Load(), err)
		}
	}
	s.mu.Lock()
	for id := range s.accesses {
		if id != o.Node {
			s.forgetAccess(id)
		}
	}
	s.accessLRU.retryAfter = time.Now().Add(-time.Second)
	err = s.flushAccesses()
	remaining := len(s.accesses)
	s.mu.Unlock()
	if err != nil || remaining != 0 || commits.Load() != 1 {
		t.Fatalf("expired backoff did not resume checkpoints: pending=%d commits=%d err=%v", remaining, commits.Load(), err)
	}
}

func TestAccessCheckpointCommitFailureRetainsPendingEntries(t *testing.T) {
	s := newMetadataTestStore(t)
	seedAccessBatchNodes(t, s, accessBatchLimit+1)
	backgroundTestCommitHook(t, s, func() int { return 1 })
	s.mu.Lock()
	err := s.flushAccesses()
	var persisted int
	queryErr := s.db.QueryRow(`SELECT count(*) FROM nodes WHERE accessed>0`).Scan(&persisted)
	pending, ordered := len(s.accesses), s.accessLRU.order.Len()
	s.mu.Unlock()
	if err == nil || queryErr != nil || persisted != 0 || pending != accessBatchLimit+1 || ordered != pending {
		t.Fatalf("failed commit discarded or partially persisted accesses: pending=%d order=%d persisted=%d err=%v query=%v", pending, ordered, persisted, err, queryErr)
	}
	backgroundTestCommitHook(t, s, nil)
	if err := s.Flush(); err != nil {
		t.Fatal(err)
	}
}

func TestAccessCheckpointFailureDoesNotStopTrimOrWeakenProtection(t *testing.T) {
	s := newMetadataTestStore(t)
	operations := make(map[string]*Operation)
	for _, name := range []string{"cold", "hot", "pinned", "conflict", "inuse", "dirty"} {
		o := backgroundTestUpload(t, s, name, name+" acknowledged content")
		operations[name] = o
		if name != "dirty" {
			if err := s.prepareSnapshot(o); err != nil {
				t.Fatal(err)
			}
			if err := s.finishUpload(o, remote.Version{Exists: true, Size: o.Size, Hash: o.Hash}); err != nil {
				t.Fatal(err)
			}
		}
	}
	if err := s.Pin("pinned"); err != nil {
		t.Fatal(err)
	}
	inuse, err := s.Open("inuse")
	if err != nil {
		t.Fatal(err)
	}
	defer inuse.Close()
	s.mu.Lock()
	s.opts.CacheBytes = 1
	_, err = s.db.Exec(`UPDATE nodes SET conflict=1 WHERE id=?`, operations["conflict"].Node)
	if err == nil {
		_, err = s.db.Exec(`CREATE TEMP TABLE access_evictions(sequence INTEGER PRIMARY KEY,id INTEGER); CREATE TEMP TRIGGER record_access_eviction AFTER UPDATE OF complete ON nodes WHEN OLD.complete=1 AND NEW.complete=0 BEGIN INSERT INTO access_evictions(id) VALUES(NEW.id); END`)
	}
	s.recordAccess(operations["hot"].Node, time.Unix(3000, 0))
	s.recordAccess(operations["cold"].Node, time.Unix(2000, 0))
	s.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	rejectAccessCheckpoints(t, s)
	s.trimCache()
	s.mu.Lock()
	var firstEvicted int64
	err = s.db.QueryRow(`SELECT id FROM access_evictions ORDER BY sequence LIMIT 1`).Scan(&firstEvicted)
	pending := len(s.accesses)
	s.mu.Unlock()
	if err != nil || firstEvicted != operations["cold"].Node || pending != 2 {
		t.Fatalf("failed checkpoint blocked trim or lost in-memory LRU order: first=%d pending=%d err=%v", firstEvicted, pending, err)
	}
	for _, name := range []string{"cold", "hot"} {
		if _, err := os.Stat(s.content(operations[name].Node)); !os.IsNotExist(err) {
			t.Fatalf("clean cache %s was not evicted: %v", name, err)
		}
	}
	for _, name := range []string{"pinned", "conflict", "inuse", "dirty"} {
		f, err := s.Open(name)
		if err != nil {
			t.Fatal(err)
		}
		data, err := io.ReadAll(f)
		f.Close()
		if err != nil || string(data) != name+" acknowledged content" {
			t.Fatalf("LRU failure weakened %s protection: data=%q err=%v", name, data, err)
		}
	}
}

func TestAccessOnlyCheckpointKeepsValidDirectorySnapshots(t *testing.T) {
	s := newMetadataTestStore(t)
	o := backgroundTestUpload(t, s, "visible", "visible file bytes")
	before, err := s.ReadDir("")
	if err != nil || len(before) != 1 {
		t.Fatalf("directory fixture: entries=%v err=%v", before, err)
	}
	s.mu.Lock()
	epoch := s.metadata.epoch.Load()
	s.recordAccess(o.Node, time.Unix(4000, 0))
	s.mu.Unlock()
	if err := s.Flush(); err != nil {
		t.Fatal(err)
	}
	s.mu.Lock()
	_, valid := s.metadata.directory(1)
	pendingDirectoryMutations := len(s.metadata.pending)
	currentEpoch := s.metadata.epoch.Load()
	n, nodeErr := s.nodeByID(o.Node)
	s.mu.Unlock()
	if pendingDirectoryMutations != 0 {
		t.Fatalf("access-only checkpoint left %d mutations for directory lookups to reconcile", pendingDirectoryMutations)
	}
	if !valid || currentEpoch <= epoch || nodeErr != nil || n.Accessed != time.Unix(4000, 0).UnixNano() {
		t.Fatalf("safe checkpoint discarded directory or bypassed node hook: valid=%v epoch=%d->%d node=%+v err=%v", valid, epoch, currentEpoch, n, nodeErr)
	}
	after, err := s.ReadDir("")
	if err != nil || len(after) != 1 {
		t.Fatalf("directory after checkpoint: entries=%v err=%v", after, err)
	}
	a, b := before[0], after[0]
	if a.Name() != b.Name() || a.Size() != b.Size() || a.Mode() != b.Mode() || a.ModTime() != b.ModTime() || a.IsDir() != b.IsDir() || !reflect.DeepEqual(a.Sys(), b.Sys()) || a.(fileInfo).PersistentNodeID() != b.(fileInfo).PersistentNodeID() {
		t.Fatal("Accessed affected externally visible fileInfo")
	}
	// An unrelated mutation before the checkpoint must stay invalid, even
	// though the checkpoint itself writes only access time.
	s.mu.Lock()
	_, err = s.db.Exec(`UPDATE nodes SET name='renamed' WHERE id=?`, o.Node)
	s.recordAccess(o.Node, time.Unix(5000, 0))
	checkpointErr := s.flushAccesses()
	_, valid = s.metadata.directory(1)
	s.mu.Unlock()
	if err != nil || checkpointErr != nil || valid {
		t.Fatalf("access checkpoint revived stale namespace snapshot: valid=%v update=%v checkpoint=%v", valid, err, checkpointErr)
	}
	entries, err := s.ReadDir("")
	if err != nil || len(entries) != 1 || entries[0].Name() != "renamed" {
		t.Fatalf("renamed namespace was hidden by checkpoint: entries=%v err=%v", entries, err)
	}
}

func TestAccessCheckpointKeepsTriggerMutationsVisible(t *testing.T) {
	for _, schema := range []string{"", "TEMP "} {
		t.Run(schema+"trigger", func(t *testing.T) {
			s := newMetadataTestStore(t)
			o := backgroundTestUpload(t, s, "triggered", "content")
			before, err := s.ReadDir("")
			if err != nil || len(before) != 1 {
				t.Fatalf("warm directory: entries=%v err=%v", before, err)
			}
			s.mu.Lock()
			_, err = s.db.Exec(`CREATE ` + schema + `TRIGGER mutate_visible_time AFTER UPDATE OF accessed ON nodes BEGIN UPDATE nodes SET mtime=mtime+7 WHERE id=NEW.id; END`)
			s.recordAccess(o.Node, time.Now())
			s.mu.Unlock()
			if err != nil {
				t.Fatal(err)
			}
			if err := s.Flush(); err != nil {
				t.Fatal(err)
			}
			s.mu.Lock()
			_, valid := s.metadata.directory(1)
			s.mu.Unlock()
			if valid {
				t.Fatal("access checkpoint suppressed a trigger's visible mutation")
			}
			after, err := s.ReadDir("")
			if err != nil || len(after) != 1 || !after[0].ModTime().Equal(before[0].ModTime().Add(7*time.Nanosecond)) {
				t.Fatalf("trigger change hidden: before=%v after=%v err=%v", before, after, err)
			}
		})
	}
}
