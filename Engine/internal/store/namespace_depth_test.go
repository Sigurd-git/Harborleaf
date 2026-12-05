package store

import (
	"errors"
	"strings"
	"syscall"
	"testing"
)

func TestPathForIDAcceptsDeepNamespaceAndRename(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	tx, err := s.db.Begin()
	if err != nil {
		s.mu.Unlock()
		t.Fatal(err)
	}
	parent := int64(1)
	for range 1025 {
		result, insertErr := tx.Exec(`INSERT INTO nodes(parent,name,dir,size,mtime,complete,enumerated,base) VALUES(?,'d',1,0,1,1,1,'{}')`, parent)
		if insertErr != nil {
			_ = tx.Rollback()
			s.mu.Unlock()
			t.Fatal(insertErr)
		}
		parent, err = result.LastInsertId()
		if err != nil {
			_ = tx.Rollback()
			s.mu.Unlock()
			t.Fatal(err)
		}
	}
	err = tx.Commit()
	s.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	deep := strings.TrimSuffix(strings.Repeat("d/", 1025), "/")
	if actual, pathErr := s.PathForID(uint64(parent)); pathErr != nil || actual != deep {
		t.Fatalf("deep handle path: got %q, %v", actual, pathErr)
	}
	if err := s.MkdirAll("source", 0700); err != nil {
		t.Fatal(err)
	}
	id, err := s.NodeID("source")
	if err != nil {
		t.Fatal(err)
	}
	if err := s.Rename("source", deep+"/source"); err != nil {
		t.Fatal(err)
	}
	if actual, pathErr := s.PathForID(id); pathErr != nil || actual != deep+"/source" {
		t.Fatalf("renamed deep handle path: got %q, %v", actual, pathErr)
	}
}

func TestPathForIDRejectsActualParentCycle(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	first := insertMetadataTestNode(t, s, 1, "first", true)
	second := insertMetadataTestNode(t, s, first, "second", true)
	_, err := s.db.Exec(`UPDATE nodes SET parent=? WHERE id=?`, second, first)
	s.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.PathForID(uint64(second)); !errors.Is(err, syscall.ELOOP) {
		t.Fatalf("expected cycle detection, got %v", err)
	}
}
