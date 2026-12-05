package store

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"syscall"
	"testing"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

func TestRecoveryExportLocalOverlayAndSparseManifest(t *testing.T) {
	s := newMetadataTestStore(t)
	p := "资料.txt"
	f, err := s.OpenFile(p, os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = f.Write([]byte("abcdefghijk")); err != nil {
		t.Fatal(err)
	}
	if err = f.Truncate(3); err != nil {
		t.Fatal(err)
	}
	if _, err = f.Seek(6, 0); err != nil {
		t.Fatal(err)
	}
	if _, err = f.Write([]byte("!")); err != nil {
		t.Fatal(err)
	}
	if err = f.Close(); err != nil {
		t.Fatal(err)
	}
	want := []byte("abc\x00\x00\x00!")
	n := insertMetadataTestNode(t, s, 1, "moved.bin", false)
	watchSQL(t, s, `UPDATE nodes SET size=12,complete=0 WHERE id=?`, n)
	if err = os.WriteFile(s.content(n), []byte("xxxxABCxxxxx"), 0600); err != nil {
		t.Fatal(err)
	}
	watchSQL(t, s, `INSERT INTO ranges VALUES(?,4,7)`, n)
	watchSQL(t, s, `INSERT INTO ops(id,node,kind,path,dest,base,generation,size,mtime,state,depends) VALUES(?,?,'move','old.bin','moved.bin','{}',0,12,0,'queued','[]')`, uuid(), n)
	watchSQL(t, s, `INSERT INTO ops(id,node,kind,path,base,generation,size,mtime,state,depends) VALUES(?,?,'delete','removed.txt','{}',0,0,0,'verify','[]')`, uuid(), n)
	s.blocked.Store(true)
	s.factory = func(context.Context) (remote.Backend, error) { t.Fatal("export contacted remote"); return nil, nil }
	dir := t.TempDir()
	before, err := s.Status()
	if err != nil {
		t.Fatal(err)
	}
	result, err := s.ExportRecovery(context.Background(), dir)
	if err != nil {
		t.Fatal(err)
	}
	if !result.OK || result.CompleteFiles != 1 || result.IncompleteFiles != 1 {
		t.Fatalf("%+v", result)
	}
	payload, err := os.ReadFile(filepath.Join(result.Directory, "files", p))
	if err != nil || string(payload) != string(want) {
		t.Fatalf("payload=%q err=%v", payload, err)
	}
	raw, err := os.ReadFile(filepath.Join(result.Directory, "manifest.json"))
	if err != nil {
		t.Fatal(err)
	}
	var m struct {
		Files      []recoveryFile
		Operations []recoveryOperation
	}
	if err = json.Unmarshal(raw, &m); err != nil {
		t.Fatal(err)
	}
	if len(m.Files) != 2 || len(m.Operations) != 3 {
		t.Fatalf("%s", raw)
	}
	if m.Files[0].SHA256 != fmt.Sprintf("%x", sha256.Sum256(want)) {
		t.Fatal("incorrect hash")
	}
	part := m.Files[1]
	if part.Complete || part.Output != "" || !reflect.DeepEqual(part.Missing, []byteInterval{{0, 4}, {7, 12}}) || len(part.Parts) != 1 {
		t.Fatalf("%+v", part)
	}
	base, err := os.ReadFile(filepath.Join(result.Directory, part.Parts[0].Output))
	if err != nil || string(base) != "ABC" {
		t.Fatalf("%q %v", base, err)
	}
	if m.Operations[1].Dest != "moved.bin" || m.Operations[2].Kind != "delete" {
		t.Fatalf("%+v", m.Operations)
	}
	after, err := s.Status()
	if err != nil || !after.IdentityBlocked || !reflect.DeepEqual(before.Transfers, after.Transfers) {
		t.Fatalf("journal changed: %v", err)
	}
	second, err := s.ExportRecovery(context.Background(), dir)
	if err != nil || second.Directory == result.Directory {
		t.Fatalf("retry reused output directory: %+v %v", second, err)
	}
	if _, err := s.ExportRecovery(context.Background(), s.opts.Path); !errors.Is(err, syscall.EINVAL) {
		t.Fatalf("private cache export: %v", err)
	}
	guard := s.nodeLock(n)
	guard.Lock()
	_, busyErr := s.ExportRecovery(context.Background(), dir)
	guard.Unlock()
	if !errors.Is(busyErr, syscall.EBUSY) {
		t.Fatalf("export raced a base commit: %v", busyErr)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err = s.ExportRecovery(ctx, dir); !errors.Is(err, context.Canceled) {
		t.Fatalf("cancel: %v", err)
	}
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 2 {
		t.Fatalf("partial destination survived cancel: %v %v", entries, err)
	}
}

func TestRecoveryStatusClassificationAndSaveFailures(t *testing.T) {
	s := newMetadataTestStore(t)
	s.online.Store(true)
	n := insertMetadataTestNode(t, s, 1, "local", false)
	watchSQL(t, s, `UPDATE nodes SET complete=0 WHERE id=?`, n)
	watchSQL(t, s, `INSERT INTO pins VALUES(?)`, n)
	for _, op := range []struct {
		state, reason string
		tries         int
	}{{"retry", "network", 4}, {"verify", "", 0}, {"retry", "permission_denied", 2}, {"error", "", 1}} {
		watchSQL(t, s, `INSERT INTO ops(id,node,kind,path,base,generation,size,mtime,state,depends,available,tries,error,reason_code) VALUES(?,?,'upload','local','{}',0,17,1,?,'[]',?,?,'failed',?)`, uuid(), n, op.state, time.Now().Add(time.Hour).UnixNano(), op.tries, op.reason)
	}
	s.recordSaveFailure(n, syscall.ENOSPC)
	st, err := s.Status()
	if err != nil {
		t.Fatal(err)
	}
	if st.Queued != 4 || st.Errors != 4 || st.Retrying != 1 || st.Verifying != 1 || st.NeedsAttention != 2 || st.NextAttemptAt <= 0 || st.Badges["local"] != "error" || st.Cached["local"] {
		t.Fatalf("%+v", st)
	}
	if !reflect.DeepEqual(st.MissingPins, []string{"local"}) || st.LastSaveFailureCode != "local_space" || st.LastSaveFailurePath != "local" || st.OutOfSpace {
		t.Fatalf("%+v", st)
	}
}
