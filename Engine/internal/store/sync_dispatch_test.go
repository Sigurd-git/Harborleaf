package store

import (
	"context"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	sqlite3 "github.com/mattn/go-sqlite3"
)

func TestQueueHotPathsUseOrderedIndexes(t *testing.T) {
	s := newMetadataTestStore(t)
	for _, query := range []string{
		`SELECT id FROM ops INDEXED BY runnable_ops WHERE state IN ('queued','retry','verify') AND available<=0 ORDER BY available,rowid LIMIT 256`,
		`SELECT id FROM ops WHERE state NOT IN ('done','cancelled','resolved') ORDER BY (state='conflict') DESC,rowid LIMIT 500`,
	} {
		rows, err := s.db.Query("EXPLAIN QUERY PLAN " + query)
		if err != nil {
			t.Fatal(err)
		}
		for rows.Next() {
			var id, parent, auxiliary int
			var detail string
			if err = rows.Scan(&id, &parent, &auxiliary, &detail); err != nil {
				t.Fatal(err)
			}
			if strings.Contains(detail, "TEMP B-TREE") {
				t.Errorf("hot queue query sorts its full input: %s: %s", query, detail)
			}
		}
		if err = rows.Err(); err != nil {
			t.Fatal(err)
		}
		rows.Close()
	}
}

// Hold workers at their first remote request. Dispatch tests can inspect the
// committed batch and concurrency without simulating unrelated remote methods.
type dispatchGateBackend struct {
	remote.Backend
	entered chan string
}

func (b *dispatchGateBackend) Stat(ctx context.Context, p string) (remote.Version, error) {
	select {
	case b.entered <- p:
	case <-ctx.Done():
		return remote.Version{}, ctx.Err()
	}
	<-ctx.Done()
	return remote.Version{}, ctx.Err()
}
func (*dispatchGateBackend) Close() error { return nil }

func newDispatchTestStore(t *testing.T, transfers int) (*Store, *dispatchGateBackend) {
	t.Helper()
	s := newMetadataTestStore(t)
	b := &dispatchGateBackend{entered: make(chan string, transfers+1)}
	s.mu.Lock()
	s.opts.Transfers, s.backend = transfers, b
	s.online.Store(true)
	s.mu.Unlock()
	return s, b
}

func insertDispatchOperation(t *testing.T, s *Store, kind, p, dest, state, depends string) string {
	t.Helper()
	id := uuid()
	if _, err := s.db.Exec(`INSERT INTO ops(id,node,kind,path,dest,base,generation,size,mtime,state,depends) VALUES(?,1,?,?,?,'{}',0,0,1,?,?)`, id, kind, p, dest, state, depends); err != nil {
		t.Fatal(err)
	}
	return id
}

func dispatchEntered(t *testing.T, b *dispatchGateBackend, count int) map[string]bool {
	t.Helper()
	paths := make(map[string]bool)
	for len(paths) < count {
		select {
		case p := <-b.entered:
			if paths[p] {
				t.Fatalf("overlapping path %q dispatched more than once", p)
			}
			paths[p] = true
		case <-time.After(2 * time.Second):
			t.Fatalf("only %d/%d workers reached the backend: %v", len(paths), count, paths)
		}
	}
	return paths
}

func TestDispatchBatchCommitsOnceAndStreamsOnlyNeededSlots(t *testing.T) {
	s, b := newDispatchTestStore(t, 3)
	s.mu.Lock()
	ids := make([]string, 4)
	for index := range ids {
		ids[index] = insertDispatchOperation(t, s, "delete", fmt.Sprintf("file-%d", index), "", "queued", "[]")
	}
	// Decoding this unused fourth candidate would fail. With three slots the
	// dispatcher must stop reading after selecting the first three rows.
	if _, err := s.db.Exec(`UPDATE ops SET base='malformed' WHERE id=?`, ids[3]); err != nil {
		s.mu.Unlock()
		t.Fatal(err)
	}
	commits := 0
	connection, err := s.db.Conn(context.Background())
	if err == nil {
		err = connection.Raw(func(driverConnection any) error {
			driverConnection.(*sqlite3.SQLiteConn).RegisterCommitHook(func() int { commits++; return 0 })
			return nil
		})
		connection.Close()
	}
	s.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	s.dispatch()
	paths := dispatchEntered(t, b, 3)
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.active) != 3 || commits != 1 {
		t.Fatalf("batch active=%d commits=%d; want 3 workers and one FULL commit", len(s.active), commits)
	}
	for index, id := range ids {
		var state string
		var tries int
		if err := s.db.QueryRow(`SELECT state,tries FROM ops WHERE id=?`, id).Scan(&state, &tries); err != nil {
			t.Fatal(err)
		}
		if index < 3 && (state != "uploading" || tries != 1 || !paths[fmt.Sprintf("file-%d", index)]) {
			t.Fatalf("selected op %d not durably dispatched: state=%s tries=%d paths=%v", index, state, tries, paths)
		}
		if index == 3 && (state != "queued" || tries != 0) {
			t.Fatalf("unneeded candidate changed: state=%s tries=%d", state, tries)
		}
	}
}

func TestDispatchAvoidsActiveAndSameBatchPathOverlap(t *testing.T) {
	s, b := newDispatchTestStore(t, 4)
	s.mu.Lock()
	first := insertDispatchOperation(t, s, "move", "原件", "目标", "queued", "[]")
	insertDispatchOperation(t, s, "delete", "目标/子项", "", "queued", "[]")
	insertDispatchOperation(t, s, "delete", "原件", "", "queued", "[]")
	insertDispatchOperation(t, s, "move", "different-source", "目标", "queued", "[]")
	insertDispatchOperation(t, s, "delete", "independent", "", "queued", "[]")
	s.mu.Unlock()
	s.dispatch()
	paths := dispatchEntered(t, b, 2)
	s.mu.Lock()
	if len(s.active) != 2 || !s.active[first] || !paths["原件"] || !paths["independent"] {
		s.mu.Unlock()
		t.Fatalf("same-batch path overlap was not excluded: active=%v paths=%v", s.active, paths)
	}
	insertDispatchOperation(t, s, "delete", "another-independent", "", "queued", "[]")
	s.mu.Unlock()
	s.dispatch()
	paths = dispatchEntered(t, b, 1)
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.active) != 3 || !paths["another-independent"] {
		t.Fatalf("active path snapshot permitted overlap or blocked unrelated work: active=%v paths=%v", s.active, paths)
	}
}

func TestDispatchDependencyReadinessBeforeLimitAndAncestorCompletion(t *testing.T) {
	s, b := newDispatchTestStore(t, 1)
	s.mu.Lock()
	ancestor := insertDispatchOperation(t, s, "mkdir", "tree", "", "conflict", "[]")
	tx, err := s.db.Begin()
	if err != nil {
		s.mu.Unlock()
		t.Fatal(err)
	}
	for index := 0; index < 257; index++ {
		if _, err := tx.Exec(`INSERT INTO ops(id,node,kind,path,base,generation,size,mtime,state,depends) VALUES(?,1,'delete',?,'{}',0,0,1,'queued',?)`, uuid(), fmt.Sprintf("tree/child-%03d", index), encode([]string{ancestor})); err != nil {
			tx.Rollback()
			s.mu.Unlock()
			t.Fatal(err)
		}
	}
	if err := tx.Commit(); err != nil {
		s.mu.Unlock()
		t.Fatal(err)
	}
	insertDispatchOperation(t, s, "delete", "invalid-dependencies", "", "queued", `{"dependency":"unknown"}`)
	insertDispatchOperation(t, s, "delete", "recovery", "", "queued", "[]")
	s.mu.Unlock()
	s.dispatch()
	if paths := dispatchEntered(t, b, 1); !paths["recovery"] {
		t.Fatalf("blocked subtree hid recovery beyond the first 256 rows: %v", paths)
	}
	// A separate store demonstrates that completing the ancestor makes its
	// child eligible; dependency state is checked by SQL, before LIMIT.
	ready, readyBackend := newDispatchTestStore(t, 1)
	ready.mu.Lock()
	parent := insertDispatchOperation(t, ready, "mkdir", "parent", "", "done", "[]")
	insertDispatchOperation(t, ready, "delete", "parent/child", "", "queued", encode([]string{parent}))
	ready.mu.Unlock()
	ready.dispatch()
	if paths := dispatchEntered(t, readyBackend, 1); !paths["parent/child"] {
		t.Fatalf("completed ancestor did not unblock child: %v", paths)
	}
}

func TestDispatchFailedCommitDoesNotLaunch(t *testing.T) {
	s, b := newDispatchTestStore(t, 2)
	s.mu.Lock()
	id := insertDispatchOperation(t, s, "delete", "file", "", "queued", "[]")
	connection, err := s.db.Conn(context.Background())
	if err == nil {
		err = connection.Raw(func(driverConnection any) error {
			driverConnection.(*sqlite3.SQLiteConn).RegisterCommitHook(func() int { return 1 })
			return nil
		})
		connection.Close()
	}
	s.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	s.dispatch()
	s.mu.Lock()
	active, lastError := len(s.active), s.lastError
	var state string
	var tries int
	err = s.db.QueryRow(`SELECT state,tries FROM ops WHERE id=?`, id).Scan(&state, &tries)
	s.mu.Unlock()
	if err != nil || active != 0 || lastError == "" || state != "queued" || tries != 0 {
		t.Fatalf("failed commit dispatched or retained changes: active=%d error=%q state=%s tries=%d query=%v", active, lastError, state, tries, err)
	}
	s.wg.Wait()
	select {
	case p := <-b.entered:
		t.Fatalf("remote worker launched after failed commit: %q", p)
	default:
	}
}
