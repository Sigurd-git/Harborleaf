package store

import (
	"context"
	"database/sql"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func storageExec(t *testing.T, s *Store, query string, args ...any) {
	t.Helper()
	if _, err := s.db.Exec(query, args...); err != nil {
		t.Fatal(err)
	}
}

func storageDatabase(t *testing.T, s *Store) databaseSpace {
	t.Helper()
	d, err := s.databaseSpace(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	return d
}

func storageFreelist(t *testing.T, s *Store) {
	t.Helper()
	storageExec(t, s, `INSERT INTO chunks(node,generation,offset,length,data) VALUES(42,1,0,8388608,zeroblob(8388608))`)
	storageExec(t, s, `DELETE FROM chunks WHERE node=42`)
	if err := s.truncateWAL(t.Context()); err != nil {
		t.Fatal(err)
	}
	if d := storageDatabase(t, s); d.free <= vacuumBatch {
		t.Fatalf("fixture did not free enough pages %+v", d)
	}
}

func requireStorage(t *testing.T, s *Store, action string) StorageReport {
	t.Helper()
	d, err := s.ManageStorage(t.Context(), action)
	if err != nil {
		t.Fatal(err)
	}
	sum := d.OfflineBytes + d.CacheBytes + d.ProtectedBytes + d.DeletedBytes + d.SnapshotBytes + d.DatabaseBytes + d.DatabaseFreeBytes
	if used, err := s.bytesUsed(); err != nil || sum != used || used != d.BytesUsed {
		t.Fatalf("breakdown %+v sum=%d measured=%d err=%v", d, sum, used, err)
	}
	return d
}

func TestStorageIncrementalBelowCacheLimit(t *testing.T) {
	s := newMetadataTestStore(t)
	storageFreelist(t, s)
	before := storageDatabase(t, s)
	var journal string
	if err := s.db.QueryRow(`PRAGMA journal_mode`).Scan(&journal); err != nil || journal != "wal" || before.mode != 2 {
		t.Fatalf("new database %+v journal=%s err=%v", before, journal, err)
	}
	used, err := s.statusBytesUsed()
	if err != nil || used >= s.opts.CacheBytes {
		t.Fatalf("usage before automatic maintenance %d err=%v", used, err)
	}
	s.trimCache()
	after := storageDatabase(t, s)
	if delta := before.free - after.free; delta != vacuumBatch {
		t.Fatalf("expected a full incremental batch not a single step: before=%+v after=%+v", before, after)
	}
	if now, err := s.bytesUsed(); err != nil || now >= used {
		t.Fatalf("allocated cache did not shrink %d to %d err=%v", used, now, err)
	}
	report := requireStorage(t, s, "reclaimStorage")
	if report.DatabaseFreeBytes != 0 || report.ReleasedBytes == 0 {
		t.Fatalf("manual cleanup did not drain the freelist %+v", report)
	}
	if now, err := s.statusBytesUsed(); err != nil || now != report.BytesUsed {
		t.Fatalf("stale status after cleanup %d want %d err=%v", now, report.BytesUsed, err)
	}
}

func legacyStorage(t *testing.T) *Store {
	t.Helper()
	s := newMetadataTestStore(t)
	trimTestCleanFile(t, s, "kept")
	trimTestCleanFile(t, s, "excluded")
	if err := s.Pin(""); err != nil {
		t.Fatal(err)
	}
	if err := s.Unpin("excluded"); err != nil {
		t.Fatal(err)
	}
	storageExec(t, s, `PRAGMA auto_vacuum=NONE`)
	storageExec(t, s, `VACUUM`)
	storageFreelist(t, s)
	if d := storageDatabase(t, s); d.mode != 0 {
		t.Fatalf("expected legacy database %+v", d)
	}
	return s
}

func TestStorageMigrationPreservesRulesQueueAndJournal(t *testing.T) {
	s := legacyStorage(t)
	storageExec(t, s, `INSERT INTO chunks(node,generation,offset,length,data) VALUES(2,1,0,4,'test')`)
	storageExec(t, s, `UPDATE ops SET rowid=rowid+37`)
	storageExec(t, s, `UPDATE ops SET depends='["older"]' WHERE rowid=39`)
	before := requireStorage(t, s, "storageReport")
	if !before.RootPinned || before.PinRules != 1 || before.Exclusions != 1 || before.DatabaseFreeBytes < 8<<20 {
		t.Fatalf("legacy report %+v", before)
	}
	opts := s.opts
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}
	reopened, err := Open(opts)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()
	if storageDatabase(t, reopened).mode != 0 {
		t.Fatal("opening a legacy store silently rewrote it before startup preflight")
	}
	reopened.prepareDatabaseSpace()
	after := requireStorage(t, reopened, "storageReport")
	if storageDatabase(t, reopened).mode != 2 || after.DatabaseFreeBytes != 0 || after.BytesUsed >= before.BytesUsed ||
		!after.RootPinned || after.PinRules != 1 || after.Exclusions != 1 || after.CacheBytes != before.CacheBytes || after.ProtectedBytes != before.ProtectedBytes {
		t.Fatalf("bad migration before=%+v after=%+v", before, after)
	}
	if err = reopened.Close(); err != nil {
		t.Fatal(err)
	}
	reopened, err = Open(opts)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()
	var ok bool
	err = reopened.db.QueryRow(`SELECT (SELECT group_concat(rowid||':'||path) FROM (SELECT rowid,path FROM ops ORDER BY rowid))='38:kept,39:excluded'
		AND (SELECT depends FROM ops WHERE rowid=39)='["older"]' AND (SELECT data FROM chunks)='test'
		AND (SELECT node FROM pins)=1 AND (SELECT node FROM pin_exclusions)=3`).Scan(&ok)
	if err != nil || !ok || storageDatabase(t, reopened).mode != 2 {
		t.Fatalf("reopen lost state: %v %v", ok, err)
	}
	if paths, err := filepath.Glob(filepath.Join(opts.Path, ".storage-migration-*")); err != nil || len(paths) > 0 {
		t.Fatalf("private migration copy left after success %v %v", paths, err)
	}
}

func TestStorageMigrationDefersAndRetries(t *testing.T) {
	s := legacyStorage(t)
	s.opts.MinFreeBytes = 1 << 62
	if d := requireStorage(t, s, "reclaimStorage"); d.DatabaseDeferred != "space" || storageDatabase(t, s).mode != 0 {
		t.Fatalf("reserve ignored %+v", d)
	}
	s.opts.MinFreeBytes = 1
	storageExec(t, s, `UPDATE ops SET state='verify' WHERE path='kept'`)
	s.prepareDatabaseSpace()
	if d := requireStorage(t, s, "reclaimStorage"); d.DatabaseDeferred != "busy" || storageDatabase(t, s).mode != 0 {
		t.Fatalf("pending queue ignored %+v", d)
	}
	storageExec(t, s, `UPDATE ops SET state='done'`)
	ctx, cancel := context.WithCancel(t.Context())
	s.opts.Failpoint = func(name string) {
		if name == "before-storage-migration" {
			cancel()
		}
	}
	if _, err := s.ManageStorage(ctx, "reclaimStorage"); !errors.Is(err, context.Canceled) || storageDatabase(t, s).mode != 0 {
		t.Fatalf("interrupted migration: %v", err)
	}
	if data, err := os.ReadFile(s.content(2)); err != nil || string(data) != "kept cached bytes" {
		t.Fatalf("interrupted migration disturbed content %q %v", data, err)
	}
	s.opts.Failpoint = nil
	if d := requireStorage(t, s, "reclaimStorage"); d.DatabaseDeferred != "" || storageDatabase(t, s).mode != 2 || d.ReleasedBytes < 8<<20 {
		t.Fatalf("retry failed %+v", d)
	}
}

func TestStorageCheckpointYieldsToReaderThenCatchesUp(t *testing.T) {
	s := newMetadataTestStore(t)
	storageFreelist(t, s)
	reader, err := sql.Open("sqlite3", filepath.Join(s.opts.Path, "state.sqlite")+"?mode=ro")
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()
	tx, err := reader.Begin()
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	var count int
	if err = tx.QueryRow(`SELECT count(*) FROM nodes`).Scan(&count); err != nil {
		t.Fatal(err)
	}
	before := storageDatabase(t, s)
	start := time.Now()
	s.trimCache()
	if !s.storage.checkpointPending || time.Since(start) >= 2*time.Second {
		t.Fatalf("background maintenance waited on reader or lost checkpoint: %+v %v", s.storage.checkpointPending, time.Since(start))
	}
	var timeout int
	if err = s.db.QueryRow(`PRAGMA busy_timeout`).Scan(&timeout); err != nil || timeout != 10000 {
		t.Fatalf("writer timeout changed: %d, %v", timeout, err)
	}
	if err = tx.Rollback(); err != nil {
		t.Fatal(err)
	}
	s.trimCache()
	if s.storage.checkpointPending || storageDatabase(t, s).pages >= before.pages {
		t.Fatal("checkpoint did not resume when the reader closed")
	}
}

func TestStorageLegacyConversionRetriesAfterPendingWork(t *testing.T) {
	s := legacyStorage(t)
	storageExec(t, s, `UPDATE ops SET state='queued'`)
	s.prepareDatabaseSpace()
	if s.storage.retryMigration.IsZero() || storageDatabase(t, s).mode != 0 {
		t.Fatal("expected a deferred migration")
	}
	storageExec(t, s, `UPDATE ops SET state='done'`)
	s.storage.retryMigration = time.Now().Add(-time.Second)
	s.uploadAdmission.lastForeground = time.Time{}
	s.trimCache()
	if storageDatabase(t, s).mode != 2 || !s.storage.retryMigration.IsZero() {
		t.Fatal("migration not resumed on an idle volume")
	}
}

func TestStorageLegacyTrashReferenceDoesNotBlockMigration(t *testing.T) {
	s := legacyStorage(t)
	storageExec(t, s, `INSERT INTO trash(id,node,original_path,trashed_path,deleted_at,size,is_directory) VALUES('receipt',3,'old','new','now',1,0)`)
	storageExec(t, s, `INSERT INTO trash_members VALUES('receipt',3)`)
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}
	reopened, err := Open(s.opts)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()
	if reopened.inuse[3] != 1 {
		t.Fatal("expected the persisted recovery reference")
	}
	file, err := reopened.OpenFile("excluded", os.O_RDONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	if d := requireStorage(t, reopened, "reclaimStorage"); d.DatabaseDeferred != "busy" || storageDatabase(t, reopened).mode != 0 {
		t.Fatalf("active reader did not block conversion: %+v", d)
	}
	if err := file.Close(); err != nil {
		t.Fatal(err)
	}
	reopened.prepareDatabaseSpace()
	d := requireStorage(t, reopened, "releaseCache")
	if d.DatabaseDeferred != "" || storageDatabase(t, reopened).mode != 2 || d.ProtectedBytes == 0 || reopened.inuse[3] != 1 {
		t.Fatalf("idle legacy volume with a recovery reference: %+v", d)
	}
	requireStorageFile(t, reopened, 3, true)
}
