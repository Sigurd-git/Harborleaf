package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"log"
	"maps"
	"os"
	"path/filepath"
	"time"
)

var (
	ErrStorageBusy  = errors.New("请等待同步完成并关闭正在使用的文件，然后重试")
	ErrStorageSpace = errors.New("本机可用空间不足，暂时无法整理数据库")
)

type databaseSpace struct {
	mode, pages, free, pageSize int64
}

// All database maintenance runs with Store.mu and the process lock held. A
// single connection owns the WAL. Never start another query with rows open.
func (s *Store) databaseSpace(ctx context.Context) (d databaseSpace, err error) {
	err = s.db.QueryRowContext(ctx, `SELECT auto_vacuum,page_count,freelist_count,page_size
		FROM pragma_auto_vacuum,pragma_page_count,pragma_freelist_count,pragma_page_size`).
		Scan(&d.mode, &d.pages, &d.free, &d.pageSize)
	return d, err
}

func (s *Store) truncateWAL(ctx context.Context) (err error) {
	// An external read-only inspection can hold the WAL open. Do not stall
	// NFS behind the normal 10 second writer timeout to reclaim disk space.
	conn, err := s.db.Conn(ctx)
	if err != nil {
		return err
	}
	defer conn.Close()
	var timeout int
	if err = conn.QueryRowContext(ctx, `PRAGMA busy_timeout`).Scan(&timeout); err != nil {
		return err
	}
	if _, err = conn.ExecContext(ctx, `PRAGMA busy_timeout=0`); err != nil {
		return err
	}
	defer func() {
		_, reset := conn.ExecContext(context.Background(), fmt.Sprintf("PRAGMA busy_timeout=%d", timeout))
		err = errors.Join(err, reset)
	}()
	var busy, frames, written int
	if err = conn.QueryRowContext(ctx, `PRAGMA wal_checkpoint(TRUNCATE)`).Scan(&busy, &frames, &written); err != nil {
		return err
	}
	s.storage.checkpointPending = busy != 0 || frames != written
	if s.storage.checkpointPending {
		return ErrStorageBusy
	}
	return nil
}

// Run before starting workers, never during the separate identity-repair
// workflow. A deferred migration must not prevent mounting an existing volume.
func (s *Store) prepareDatabaseSpace() {
	s.mu.Lock()
	defer s.mu.Unlock()
	ctx, cancel := context.WithTimeout(s.ctx, 5*time.Second)
	defer cancel()
	d, err := s.databaseSpace(ctx)
	if err == nil && d.mode != 2 {
		err = s.tryMigration(ctx, d)
	}
	if err != nil {
		log.Printf("离线数据库整理已延后: %v", err)
	}
}

// Retry temporary preflight failures once the queue has drained. Larger
// databases and interrupted conversions wait for a manual request.
func (s *Store) tryMigration(ctx context.Context, d databaseSpace) error {
	s.storage.retryMigration = time.Time{}
	if (d.pages-d.free)*d.pageSize > 256<<20 {
		return nil
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	err := s.migrateDatabaseSpace(ctx, d)
	if errors.Is(err, ErrStorageBusy) || errors.Is(err, ErrStorageSpace) {
		s.storage.retryMigration = time.Now().Add(time.Minute)
	}
	return err
}

func (s *Store) migrationReady(ctx context.Context, d databaseSpace) error {
	if s.blocked.Load() {
		return ErrIdentity
	}
	var pending bool
	if err := s.db.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM ops WHERE state NOT IN ('done','cancelled','resolved'))`).Scan(&pending); err != nil {
		return err
	}
	if pending || len(s.active) != 0 {
		return ErrStorageBusy
	}
	// Legacy trash items hold persistent references, even across restarts.
	// Those protect file contents forever, but do not count as active I/O.
	if len(s.inuse) > 0 {
		references, err := s.trashReferences(ctx)
		if err != nil {
			return err
		}
		if !maps.Equal(s.inuse, references) {
			return ErrStorageBusy
		}
	}
	_, available, err := s.Usage()
	if err != nil {
		return err
	}
	// Keep the configured reserve, room for a compact recovery copy and
	// SQLite's temporary database and WAL, even on a busy volume.
	required := 2*d.pages*d.pageSize + (d.pages-d.free)*d.pageSize
	if int64(available)-s.opts.MinFreeBytes-s.downloadReserved.Load() < required {
		return ErrStorageSpace
	}
	return nil
}

// Legacy databases need one full VACUUM to create pointer maps. Use SQLite's
// transaction on the original connection, never replace an open file or move
// a WAL. Keep a private, compact recovery copy through post-commit checks.
func (s *Store) migrateDatabaseSpace(ctx context.Context, d databaseSpace) error {
	if err := s.migrationReady(ctx, d); err != nil {
		return err
	}
	if err := s.truncateWAL(ctx); err != nil {
		return err
	}
	dir, err := os.MkdirTemp(s.opts.Path, ".storage-migration-")
	if err != nil {
		return err
	}
	backup := filepath.Join(dir, "before.sqlite")
	keep := false
	defer func() {
		if !keep {
			if err := os.RemoveAll(dir); err != nil {
				log.Printf("离线数据库临时备份清理失败: %v", err)
			}
		}
	}()
	if _, err = s.db.ExecContext(ctx, `VACUUM INTO ?`, backup); err != nil {
		return err
	}
	if err = s.verifyMigration(ctx, backup); err != nil {
		return err
	}
	s.hit("before-storage-migration")
	if _, err = s.db.ExecContext(ctx, `PRAGMA auto_vacuum=INCREMENTAL`); err != nil {
		return err
	}
	if _, err = s.db.ExecContext(ctx, `VACUUM`); err != nil {
		return err
	}
	keep = true
	s.hit("after-storage-migration")
	after, err := s.databaseSpace(ctx)
	if err != nil {
		return err
	}
	if after.mode != 2 {
		return errors.New("离线数据库未启用增量回收")
	}
	if err = s.verifyMigration(ctx, backup); err != nil {
		return err
	}
	keep = false
	return s.truncateWAL(ctx)
}

// Verify the compact copy against the original and then against the rebuilt
// database. The dispatch order uses ops.rowid. Pins, including exclusions on
// old node identities, must survive unchanged.
func (s *Store) verifyMigration(ctx context.Context, backup string) (err error) {
	conn, err := s.db.Conn(ctx)
	if err != nil {
		return err
	}
	defer conn.Close()
	if _, err = conn.ExecContext(ctx, `ATTACH DATABASE ? AS recovery`, backup); err != nil {
		return err
	}
	defer func() {
		_, detachErr := conn.ExecContext(context.Background(), `DETACH DATABASE recovery`)
		err = errors.Join(err, detachErr)
	}()
	for _, name := range []string{"main", "recovery"} {
		var check string
		if err = conn.QueryRowContext(ctx, "PRAGMA "+name+".quick_check").Scan(&check); err != nil {
			return err
		}
		if check != "ok" {
			return errors.New("离线数据库未通过完整性检查")
		}
		err = conn.QueryRowContext(ctx, "PRAGMA "+name+".foreign_key_check").Scan(new(string), new(sql.NullInt64), new(string), new(int))
		if err == nil {
			return errors.New("离线数据库未通过关联检查")
		}
		if !errors.Is(err, sql.ErrNoRows) {
			return err
		}
	}
	for _, table := range []string{"meta", "nodes", "ops", "pins", "pin_exclusions", "chunks", "ranges", "directory_sync",
		"trash", "trash_members", "trash_root", "permanent_deletes", "permanent_delete_ops", "sqlite_sequence"} {
		var same bool
		query := fmt.Sprintf(`SELECT (SELECT COUNT(*) FROM main.%[1]s)=(SELECT COUNT(*) FROM recovery.%[1]s)
			AND NOT EXISTS(SELECT rowid,* FROM main.%[1]s EXCEPT SELECT rowid,* FROM recovery.%[1]s)`, table)
		if err = conn.QueryRowContext(ctx, query).Scan(&same); err != nil {
			return err
		}
		if !same {
			return fmt.Errorf("离线数据库迁移校验失败: %s", table)
		}
	}
	return nil
}

const vacuumBatch = 1024

func (s *Store) reclaimDatabasePages(ctx context.Context, pages int64) error {
	// incremental_vacuum returns one row per reclaimed page. Exec steps
	// only once with go-sqlite3, even when a larger limit was requested.
	rows, err := s.db.QueryContext(ctx, fmt.Sprintf("PRAGMA incremental_vacuum(%d)", pages))
	if err != nil {
		return err
	}
	for rows.Next() {
	}
	if err = errors.Join(rows.Err(), rows.Close()); err != nil {
		return err
	}
	return s.truncateWAL(ctx)
}

// Return after one bounded batch in the background. A manual request may
// drain the initial freelist, yielding the namespace lock between batches.
func (s *Store) compactDatabase(ctx context.Context, manual bool) error {
	var remaining int64
	for {
		s.mu.Lock()
		left, err := s.compactDatabaseBatch(ctx, manual, remaining)
		s.mu.Unlock()
		if !manual && (errors.Is(err, ErrStorageBusy) || errors.Is(err, ErrStorageSpace)) {
			return nil
		}
		if !manual || err != nil || left == 0 {
			return err
		}
		remaining = left
	}
}

func (s *Store) compactDatabaseBatch(ctx context.Context, manual bool, remaining int64) (int64, error) {
	if err := s.storageReady(ctx); err != nil {
		return 0, err
	}
	now := time.Now()
	if !manual && now.Sub(s.uploadAdmission.lastForeground) < foregroundQuietPeriod {
		return 0, nil
	}
	if s.storage.checkpointPending {
		if err := s.truncateWAL(ctx); err != nil {
			return 0, err
		}
	}
	d, err := s.databaseSpace(ctx)
	if err != nil {
		return 0, err
	}
	if d.mode != 2 {
		if manual {
			return 0, s.migrateDatabaseSpace(ctx, d)
		}
		if !s.storage.retryMigration.IsZero() && now.After(s.storage.retryMigration) {
			return 0, s.tryMigration(ctx, d)
		}
		return 0, nil
	}
	if d.free == 0 {
		if manual {
			return 0, s.truncateWAL(ctx)
		}
		return 0, nil
	}
	if !manual && (d.free*d.pageSize < 1<<20 || (d.free*8 < d.pages && d.free*d.pageSize < 16<<20)) {
		return 0, nil
	}
	if remaining == 0 {
		remaining = d.free
	}
	count := min(remaining, d.free, vacuumBatch)
	return remaining - count, s.reclaimDatabasePages(ctx, count)
}
