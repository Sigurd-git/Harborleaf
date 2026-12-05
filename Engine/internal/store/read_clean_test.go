package store

import (
	"context"
	"io"
	"os"
	"sync/atomic"
	"testing"

	sqlite3 "github.com/mattn/go-sqlite3"
)

func TestRemoteGenerationZeroReadsDoNotQueryContentJournal(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	id := insertMetadataTestNode(t, s, 1, "remote-file", false)
	s.mu.Unlock()
	original := []byte("remote file bytes")
	if err := os.WriteFile(s.content(id), original, 0600); err != nil {
		t.Fatal(err)
	}
	var journalReads atomic.Int64
	setAuthorizer := func(enabled bool) {
		t.Helper()
		connection, err := s.db.Conn(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		err = connection.Raw(func(raw any) error {
			sqlite := raw.(*sqlite3.SQLiteConn)
			if !enabled {
				sqlite.RegisterAuthorizer(nil)
				return nil
			}
			sqlite.RegisterAuthorizer(func(operation int, table, _, _ string) int {
				if operation == sqlite3.SQLITE_READ && table == "chunks" {
					journalReads.Add(1)
					return sqlite3.SQLITE_DENY
				}
				return sqlite3.SQLITE_OK
			})
			return nil
		})
		connection.Close()
		if err != nil {
			t.Fatal(err)
		}
	}
	setAuthorizer(true)
	defer setAuthorizer(false)
	buffer := make([]byte, len(original))
	if count, err := s.readAt(id, buffer, 0); err != nil || count != len(original) || string(buffer) != string(original) {
		t.Fatalf("clean read: bytes=%q count=%d error=%v", buffer, count, err)
	}
	if journalReads.Load() != 0 {
		t.Fatal("clean remote read consulted the local content journal")
	}
	setAuthorizer(false)
	if count, err := s.writeAt(id, []byte("LOCAL"), 0); err != nil || count != 5 {
		t.Fatalf("local edit: count=%d error=%v", count, err)
	}
	if err := s.truncate(id, 11); err != nil {
		t.Fatal(err)
	}
	// Local edits must still overlay the durable journal, including truncation;
	// generation zero is never reused merely because an upload has completed.
	count, err := s.readAt(id, buffer, 0)
	if err != io.EOF || count != 11 || string(buffer[:count]) != "LOCALe file" {
		t.Fatalf("edited read: bytes=%q count=%d error=%v", buffer[:count], count, err)
	}
}
