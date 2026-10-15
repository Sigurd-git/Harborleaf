package store

import (
	"fmt"
	"testing"
)

func TestStatusPrioritizesConflictsBeforeTransferLimit(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	tx, err := s.db.Begin()
	if err != nil {
		s.mu.Unlock()
		t.Fatal(err)
	}
	var conflictIDs []string
	for index := 0; index < 630 && err == nil; index++ {
		state := "queued"
		id := uuid()
		if index >= 520 {
			state = "conflict"
			conflictIDs = append(conflictIDs, id)
		}
		_, err = tx.Exec(`INSERT INTO ops(id,node,kind,path,base,generation,size,mtime,state,depends) VALUES(?,1,'move',?,'{}',0,0,0,?,'[]')`, id, fmt.Sprintf("file-%03d", index), state)
	}
	if err == nil {
		err = tx.Commit()
	} else {
		tx.Rollback()
	}
	s.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	status, err := s.Status()
	if err != nil {
		t.Fatal(err)
	}
	if len(status.Transfers) != 500 || status.Conflicts != 110 || status.Queued != 520 {
		t.Fatalf("truncation changed counts: transfers=%d conflicts=%d queued=%d", len(status.Transfers), status.Conflicts, status.Queued)
	}
	for index, id := range conflictIDs {
		if op := status.Transfers[index]; op.State != "conflict" || op.ID != id {
			t.Fatalf("conflict %d is hidden or reordered: %+v; want %s", index, op, id)
		}
	}
	if status.Transfers[110].Path != "file-000" || status.Transfers[499].Path != "file-389" {
		t.Fatal("nonconflicting tasks no longer retain durable queue order")
	}
}
