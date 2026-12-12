package store

import (
	"container/list"
	"time"
)

const (
	accessPendingLimit = 16384
	accessBatchLimit   = 256
	accessRetryDelay   = 5 * time.Second
)

type accessLRU struct {
	order      list.List
	positions  map[int64]*list.Element
	retryAfter time.Time
}

// All access helpers require Store.mu. Pending timestamps affect only clean
// cache priority; dropping the oldest advisory entry never changes protection,
// file content, or the acknowledged namespace. Reads do no checkpoint SQL.
func (s *Store) recordAccess(id int64, now time.Time) {
	if position := s.accessLRU.positions[id]; position != nil {
		s.accesses[id] = max(s.accesses[id], now.UnixNano())
		s.accessLRU.order.MoveToBack(position)
		return
	}
	if len(s.accesses) >= accessPendingLimit {
		s.forgetAccess(s.accessLRU.order.Front().Value.(int64))
	}
	if s.accessLRU.positions == nil {
		s.accessLRU.positions = make(map[int64]*list.Element)
	}
	s.accesses[id] = now.UnixNano()
	s.accessLRU.positions[id] = s.accessLRU.order.PushBack(id)
}

func (s *Store) forgetAccess(id int64) {
	if position := s.accessLRU.positions[id]; position != nil {
		s.accessLRU.order.Remove(position)
		delete(s.accessLRU.positions, id)
	}
	delete(s.accesses, id)
}

// Maintenance makes at most one small FULL transaction and backs off after
// failure. Eviction still sees pending timestamps through descendants().
func (s *Store) flushAccesses() error {
	if time.Now().Before(s.accessLRU.retryAfter) {
		return nil
	}
	return s.flushAccessBatch()
}

// Explicit Flush and Close drain all pending advisory entries, ignoring the
// maintenance backoff. Each transaction retains the same small batch limit.
func (s *Store) drainAccesses() error {
	for len(s.accesses) > 0 {
		if err := s.flushAccessBatch(); err != nil {
			return err
		}
	}
	return nil
}

func (s *Store) flushAccessBatch() (err error) {
	if len(s.accesses) == 0 {
		return nil
	}
	defer func() {
		if err != nil {
			s.accessLRU.retryAfter = time.Now().Add(accessRetryDelay)
		} else {
			s.accessLRU.retryAfter = time.Time{}
		}
	}()
	// Resolve older namespace updates separately. Their invalidations must
	// survive discarding the access-only changes from this commit.
	s.metadata.reconcileDirectories(s.db)
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	previousEpoch := s.metadata.epoch.Load()
	preserveDirectories := false
	if len(s.metadata.directories) > 0 {
		// Check inside this transaction so a schema change cannot race the
		// proof. Triggers could mutate visible fields or other nodes; when any
		// nodes trigger exists, keep ordinary conservative invalidation.
		var triggers bool
		if err = tx.QueryRow(`SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='trigger' AND tbl_name='nodes' COLLATE NOCASE UNION ALL SELECT 1 FROM sqlite_temp_master WHERE type='trigger' AND tbl_name='nodes' COLLATE NOCASE)`).Scan(&triggers); err != nil {
			return err
		}
		preserveDirectories = !triggers
	}
	statement, err := tx.Prepare(`UPDATE nodes SET accessed=max(accessed,?) WHERE id=? AND deleted=0`)
	if err != nil {
		return err
	}
	defer statement.Close()
	ids := make([]int64, 0, min(accessBatchLimit, len(s.accesses)))
	for position := s.accessLRU.order.Front(); position != nil && len(ids) < accessBatchLimit; position = position.Next() {
		id := position.Value.(int64)
		if _, err = statement.Exec(s.accesses[id], id); err != nil {
			return err
		}
		ids = append(ids, id)
	}
	if err = tx.Commit(); err != nil {
		return err
	}
	for _, id := range ids {
		s.forgetAccess(id)
	}
	if preserveDirectories {
		// Every fileInfo method is independent of Accessed; Sys.Atimespec is
		// derived from Mtime. Keep only snapshots valid before this exact SQL
		// batch. Hooks still invalidate node caches and advance the epoch;
		// unrelated writes and already stale directory snapshots stay invalid.
		epoch := s.metadata.epoch.Load()
		for parent, snapshot := range s.metadata.directories {
			if snapshot.epoch == previousEpoch {
				snapshot.epoch = epoch
				s.metadata.directories[parent] = snapshot
			}
		}
		s.metadata.pending = nil
	}
	return nil
}
