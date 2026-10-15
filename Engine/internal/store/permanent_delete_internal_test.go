package store

import (
	"context"
	"errors"
	"os"
	"syscall"
	"testing"

	"github.com/Sigurd-git/cloudmount/engine/internal/remote"
)

const permanentInternalID = "12345678-1234-4234-8234-123456789abc"

func TestPermanentDeleteAtomicRollbackOnQueueFailure(t *testing.T) {
	s := newMetadataTestStore(t)
	if err := s.MkdirAll("bundle/sub", 0700); err != nil {
		t.Fatal(err)
	}
	s.mu.Lock()
	parent, err := s.lookup("bundle/sub")
	if err != nil {
		s.mu.Unlock()
		t.Fatal(err)
	}
	insertMetadataTestNode(t, s, parent.ID, "first", false)
	insertMetadataTestNode(t, s, parent.ID, "last", false)
	_, err = s.db.Exec(`CREATE TRIGGER fail_delete BEFORE INSERT ON ops WHEN NEW.kind='delete' AND NEW.path='bundle/sub/last' BEGIN SELECT RAISE(ABORT,'fixture queue failure'); END`)
	s.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.DeleteWithID("bundle", permanentInternalID); err == nil {
		t.Fatal("accepted failed transaction")
	}
	for _, p := range []string{"bundle", "bundle/sub", "bundle/sub/first", "bundle/sub/last"} {
		if _, err := s.Stat(p); err != nil {
			t.Fatalf("partial namespace %s: %v", p, err)
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	var receipts, deletes, cancelled int
	if err := s.db.QueryRow(`SELECT count(*) FROM permanent_deletes`).Scan(&receipts); err != nil {
		t.Fatal(err)
	}
	if err := s.db.QueryRow(`SELECT count(*) FROM ops WHERE kind='delete'`).Scan(&deletes); err != nil {
		t.Fatal(err)
	}
	if err := s.db.QueryRow(`SELECT count(*) FROM ops WHERE state='cancelled'`).Scan(&cancelled); err != nil {
		t.Fatal(err)
	}
	if receipts != 0 || deletes != 0 || cancelled != 0 {
		t.Fatalf("partial receipt/queue: %d %d %d", receipts, deletes, cancelled)
	}
}

func TestPermanentDeleteRejectsOverlappingOperations(t *testing.T) {
	for _, state := range []string{"uploading", "verify", "conflict", "queued-move", "active-retry"} {
		t.Run(state, func(t *testing.T) {
			s := newMetadataTestStore(t)
			if err := s.MkdirAll("parent/target", 0700); err != nil {
				t.Fatal(err)
			}
			s.mu.Lock()
			root, err := s.lookup("parent")
			if err != nil {
				s.mu.Unlock()
				t.Fatal(err)
			}
			operationState, kind, source, dest := state, "upload", "parent", ""
			if state == "queued-move" {
				operationState, kind, source, dest = "queued", "move", "source", "parent"
			}
			if state == "active-retry" {
				operationState = "retry"
				s.active["fixture-op"] = true
			}
			_, err = s.db.Exec(`INSERT INTO ops(id,node,kind,path,dest,base,generation,size,mtime,state,depends) VALUES('fixture-op',?,?,?,?, '{}',0,0,1,?,'[]')`, root.ID, kind, source, dest, operationState)
			s.mu.Unlock()
			if err != nil {
				t.Fatal(err)
			}
			if _, err := s.DeleteWithID("parent/target", permanentInternalID); !errors.Is(err, syscall.EBUSY) {
				t.Fatalf("overlap %s: %v", state, err)
			}
			if _, err := s.Stat("parent/target"); err != nil {
				t.Fatal(err)
			}
		})
	}
}

func TestPermanentDeleteRejectsReservedDescendants(t *testing.T) {
	for _, reserved := range []string{".cloudmount-trash", ".cloudmount-delete-fixture"} {
		t.Run(reserved, func(t *testing.T) {
			s := newMetadataTestStore(t)
			if err := s.MkdirAll("bundle/"+reserved, 0700); err != nil {
				t.Fatal(err)
			}
			if _, err := s.DeleteWithID("bundle", permanentInternalID); !errors.Is(err, syscall.EPERM) {
				t.Fatalf("reserved child: %v", err)
			}
			if _, err := s.Stat("bundle/" + reserved); err != nil {
				t.Fatal(err)
			}
		})
	}
}

func TestPermanentDeleteNFSRemoveCreatesNoReceiptOrTrash(t *testing.T) {
	s := newMetadataTestStore(t)
	if err := s.MkdirAll("empty", 0700); err != nil {
		t.Fatal(err)
	}
	file, err := s.Create("file")
	if err != nil {
		t.Fatal(err)
	}
	file.Close()
	for _, p := range []string{"file", "empty"} {
		if err := s.Remove(p); err != nil {
			t.Fatal(err)
		}
		if _, err := s.Stat(p); !errors.Is(err, os.ErrNotExist) {
			t.Fatal(err)
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	var count int
	if err := s.db.QueryRow(`SELECT (SELECT count(*) FROM permanent_deletes)+(SELECT count(*) FROM trash)`).Scan(&count); err != nil || count != 0 {
		t.Fatalf("ordinary Remove receipts: %d %v", count, err)
	}
}

type permanentVerificationBackend struct {
	remote.Backend
	entries     map[string]remote.Version
	deleteCalls int
}

func (b *permanentVerificationBackend) Stat(_ context.Context, p string) (remote.Version, error) {
	if version, ok := b.entries[p]; ok {
		return version, nil
	}
	return remote.Version{}, remote.ErrNotFound
}
func (b *permanentVerificationBackend) DeleteDirectory(context.Context, string, *remote.Version, string) error {
	b.deleteCalls++
	return nil
}

func TestPermanentDeleteAmbiguousDirectoryIsolationNeverReplaysMutation(t *testing.T) {
	for _, survivor := range []string{"source", "protected", "neither"} {
		t.Run(survivor, func(t *testing.T) {
			s := newMetadataTestStore(t)
			s.mu.Lock()
			node := insertMetadataTestNode(t, s, 1, "target", true)
			_, err := s.db.Exec(`UPDATE nodes SET base=? WHERE id=?`, encode(remote.Version{Exists: true, IsDir: true, ETag: "original"}), node)
			s.mu.Unlock()
			if err != nil {
				t.Fatal(err)
			}
			if _, err := s.DeleteWithID("target", permanentInternalID); err != nil {
				t.Fatal(err)
			}
			s.mu.Lock()
			operation, err := scanOp(s.db.QueryRow(`SELECT `+opCols+` FROM ops WHERE node=? AND kind='delete'`, node))
			s.mu.Unlock()
			if err != nil {
				t.Fatal(err)
			}
			b := &permanentVerificationBackend{entries: map[string]remote.Version{}}
			if survivor == "source" {
				b.entries["target"] = operation.Base
			}
			if survivor == "protected" {
				b.entries[".cloudmount-delete-"+operation.ID] = operation.Base
			}
			done, err := s.verifyResult(context.Background(), b, operation)
			if survivor == "neither" {
				if !done || err != nil {
					t.Fatalf("missing source/protected: %v %v", done, err)
				}
			} else if done || !errors.Is(err, remote.ErrConflict) {
				t.Fatalf("ambiguous survivor %s: %v %v", survivor, done, err)
			}
			if b.deleteCalls != 0 {
				t.Fatalf("replayed destructive directory call: %d", b.deleteCalls)
			}
		})
	}
}

func TestPermanentDeleteBlockedIdentityRejectsMutation(t *testing.T) {
	s := newMetadataTestStore(t)
	if err := s.MkdirAll("target", 0700); err != nil {
		t.Fatal(err)
	}
	s.blocked.Store(true)
	if _, err := s.DeleteWithID("target", permanentInternalID); !errors.Is(err, ErrIdentity) {
		t.Fatalf("identity blocked: %v", err)
	}
	if _, err := s.Stat("target"); err != nil {
		t.Fatal(err)
	}
}
