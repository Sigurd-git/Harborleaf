package store

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

// StorageReport partitions bytesUsed. A snapshot can belong to an old or
// cancelled operation, so its file count is not a count of pending uploads.
type StorageReport struct {
	BytesUsed         int64  `json:"bytesUsed"`
	OfflineBytes      int64  `json:"offlineBytes"`
	CacheBytes        int64  `json:"cacheBytes"`
	ProtectedBytes    int64  `json:"protectedBytes"`
	DeletedBytes      int64  `json:"deletedBytes"`
	DatabaseFreeBytes int64  `json:"databaseFreeBytes"`
	DatabaseBytes     int64  `json:"databaseBytes"`
	SnapshotBytes     int64  `json:"snapshotBytes"`
	SnapshotCount     int    `json:"snapshotCount"`
	RootPinned        bool   `json:"rootPinned"`
	PinRules          int    `json:"pinRules"`
	Exclusions        int    `json:"exclusions"`
	IdentityBlocked   bool   `json:"identityBlocked"`
	DatabaseDeferred  string `json:"databaseDeferred,omitempty"`
	ReleasedBytes     int64  `json:"releasedBytes"`
}

type storageMaintenance struct {
	mu        sync.Mutex // never wait for this while holding Store.mu
	cursor    int64
	nextSweep time.Time
	// Both fields are accessed under Store.mu, including during startup.
	retryMigration    time.Time
	checkpointPending bool
}

const storageBatch = 128

type storageScan struct {
	StorageReport
	ids       []int64
	sizes     map[int64]int64
	snapshots []string
}

func (d *storageScan) record(dir, name string, bytes int64) {
	stem := strings.TrimSuffix(name, ".bin")
	if dir == "snapshots" {
		d.SnapshotCount++
		d.SnapshotBytes += bytes
		d.snapshots = append(d.snapshots, stem)
		return
	}
	id, err := strconv.ParseInt(stem, 10, 64)
	if err != nil || id <= 1 || strconv.FormatInt(id, 10) != stem {
		d.ProtectedBytes += bytes
		return
	}
	d.ids = append(d.ids, id)
	d.sizes[id] = bytes
}

func (s *Store) storageReady(ctx context.Context) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if s.db == nil || s.ctx.Err() != nil {
		return context.Canceled
	}
	if s.blocked.Load() {
		return ErrIdentity
	}
	return nil
}

func (s *Store) invalidateStorageUsage() {
	s.statusUsageMu.Lock()
	s.statusUsageAt = time.Time{}
	s.statusUsageMu.Unlock()
	s.statusEvents.publish()
}

func (s *Store) storageScan() (*storageScan, error) {
	d := &storageScan{sizes: make(map[int64]int64)}
	total, err := s.scanStorage(d)
	d.BytesUsed = total
	return d, err
}

// Only the authenticated control action performs a breakdown. Regular status
// polling does not enumerate SQL metadata for every file in the cache.
func (s *Store) ManageStorage(ctx context.Context, action string) (StorageReport, error) {
	s.storage.mu.Lock()
	defer s.storage.mu.Unlock()
	var empty StorageReport
	if err := ctx.Err(); err != nil {
		return empty, err
	}
	var target storageKind
	switch action {
	case "storageReport":
	case "reclaimStorage":
		target = deletedContent
	case "releaseCache":
		target = ordinaryContent
	default:
		return empty, errors.New("unknown storage action")
	}
	if target != 0 && s.blocked.Load() {
		return empty, ErrIdentity
	}
	d, err := s.storageScan()
	if err != nil {
		return empty, err
	}
	before := d.BytesUsed
	var deferred error
	if target != 0 {
		defer s.invalidateStorageUsage()
		s.hit("before-storage-recheck")
		if err = s.inspectStorage(ctx, d, target); err != nil {
			return empty, err
		}
		if target == deletedContent {
			deferred = s.compactDatabase(ctx, true)
			if deferred != nil && !errors.Is(deferred, ErrStorageBusy) && !errors.Is(deferred, ErrStorageSpace) {
				return empty, deferred
			}
		}
		d, err = s.storageScan()
		if err != nil {
			return empty, err
		}
		d.ReleasedBytes = max(0, before-d.BytesUsed)
	}
	if err = s.inspectStorage(ctx, d, 0); err != nil {
		return empty, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.db == nil {
		return empty, context.Canceled
	}
	d.IdentityBlocked = s.blocked.Load()
	err = s.db.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM pins WHERE node=1),
		(SELECT COUNT(*) FROM pins),(SELECT COUNT(*) FROM pin_exclusions)`).Scan(&d.RootPinned, &d.PinRules, &d.Exclusions)
	if err != nil {
		return empty, err
	}
	db, err := s.databaseSpace(ctx)
	if err != nil {
		return empty, err
	}
	d.DatabaseFreeBytes = min(d.DatabaseBytes, db.free*db.pageSize)
	d.DatabaseBytes -= d.DatabaseFreeBytes
	if deferred == nil && db.mode != 2 && !d.IdentityBlocked {
		deferred = s.migrationReady(ctx, db)
	}
	switch {
	case errors.Is(deferred, ErrStorageBusy):
		d.DatabaseDeferred = "busy"
	case errors.Is(deferred, ErrStorageSpace):
		d.DatabaseDeferred = "space"
	case deferred != nil:
		return empty, deferred
	}
	return d.StorageReport, nil
}

// Work in short batches. A scan is advisory only. Re-read all safety
// conditions under the namespace lock immediately before each commit.
func (s *Store) inspectStorage(ctx context.Context, d *storageScan, target storageKind) error {
	for ids := d.ids; len(ids) > 0; {
		count := min(storageBatch, len(ids))
		if err := s.storageBatch(ctx, ids[:count], d, target); err != nil {
			return err
		}
		ids = ids[count:]
	}
	return nil
}

type storageKind int

const (
	protectedContent storageKind = iota + 1
	offlineContent
	ordinaryContent
	deletedContent
)

type storageNode struct {
	parent                          int64
	rule                            pinRule
	dir, deleted, remote, protected bool
}

// Start at actual files, not the entire remote namespace. UNION terminates
// even for a corrupt parent cycle. An unfinished directory move, dependent
// operation or retained snapshot can still require a descendant's old base.
const storageNodesSQL = `WITH RECURSIVE family(id) AS (
	SELECT value FROM json_each(?)
	UNION SELECT n.parent FROM nodes n JOIN family f ON n.id=f.id WHERE n.parent>0
), protected(node) AS (
	SELECT node FROM ops WHERE state NOT IN ('done','cancelled','resolved')
	UNION SELECT p.node FROM ops o JOIN json_each(CASE WHEN json_valid(o.depends) THEN o.depends ELSE '[]' END) d
		JOIN ops p ON p.id=d.value WHERE o.state NOT IN ('done','cancelled','resolved')
	UNION SELECT node FROM ops WHERE id IN (SELECT value FROM json_each(?))
	UNION SELECT m.node FROM trash_members m JOIN trash t ON t.id=m.trash_id WHERE t.state='trashed'
)
SELECT n.id,n.parent,n.dir,n.deleted,
	CASE WHEN x.node IS NOT NULL THEN -1 WHEN p.node IS NOT NULL THEN 1 ELSE 0 END,
	CASE WHEN json_valid(n.base) THEN json_extract(n.base,'$.exists') IS 1 ELSE 0 END,
	n.conflict OR n.id IN protected OR EXISTS(SELECT 1 FROM chunks c WHERE c.node=n.id)
FROM nodes n LEFT JOIN pins p ON p.node=n.id LEFT JOIN pin_exclusions x ON x.node=n.id
WHERE n.id IN family`

func (s *Store) storageNodes(ctx context.Context, ids []int64, protectedOps []string) (map[int64]storageNode, error) {
	// A worker may still own the base after its final commit, until dispatch
	// has released its slot. Include those IDs alongside retained snapshots.
	for op := range s.active {
		protectedOps = append(protectedOps, op)
	}
	rows, err := s.db.QueryContext(ctx, storageNodesSQL, encode(ids), encode(protectedOps))
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	nodes := make(map[int64]storageNode, len(ids))
	for rows.Next() {
		var id int64
		var n storageNode
		if err = rows.Scan(&id, &n.parent, &n.dir, &n.deleted, &n.rule, &n.remote, &n.protected); err != nil {
			return nil, err
		}
		_, downloading := s.downloads.Load(id)
		n.protected = n.protected || s.inuse[id] > 0 || downloading
		nodes[id] = n
	}
	return nodes, rows.Err()
}

func storageClass(nodes map[int64]storageNode, id int64) storageKind {
	file, ok := nodes[id]
	if !ok || file.dir || !file.remote {
		return protectedContent
	}
	rule := inheritPin
	for depth := 0; depth < len(nodes); depth++ {
		n, ok := nodes[id]
		if !ok || n.protected || (depth > 0 && !n.dir) || (!file.deleted && n.deleted) {
			return protectedContent
		}
		if rule == inheritPin {
			rule = n.rule
		}
		if id == 1 && n.parent == 0 && !n.deleted {
			// An inherited keep rule applies to the live tree, not to
			// tombstones. Never remove any pin or exclusion record.
			if file.deleted {
				if file.rule == keepPin {
					return protectedContent
				}
				return deletedContent
			}
			if rule == keepPin {
				return offlineContent
			}
			return ordinaryContent
		}
		id = n.parent
	}
	return protectedContent
}

func (s *Store) storageBatch(ctx context.Context, ids []int64, d *storageScan, target storageKind) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.storageReady(ctx); err != nil && !(target == 0 && errors.Is(err, ErrIdentity)) {
		return err
	}
	nodes, err := s.storageNodes(ctx, ids, d.snapshots)
	if err != nil {
		return err
	}
	var release []int64
	for _, id := range ids {
		kind := storageClass(nodes, id)
		if kind == ordinaryContent || kind == deletedContent {
			if target != 0 && kind != target {
				continue
			}
			info, err := os.Lstat(s.content(id))
			if err != nil && !errors.Is(err, os.ErrNotExist) {
				return err
			}
			if info == nil || !info.Mode().IsRegular() {
				kind = protectedContent
			} else {
				// A transfer can hold either lock while waiting for mu.
				// Never wait for it or unlink the file underneath it.
				for _, key := range []int64{id, -id} {
					if lock, ok := s.nodeLocks.Load(key); ok {
						guard := lock.(*sync.Mutex)
						if !guard.TryLock() {
							kind = protectedContent
							break
						}
						defer guard.Unlock()
					}
				}
			}
		}
		if kind == target {
			release = append(release, id)
		}
		if target == 0 {
			switch kind {
			case offlineContent:
				d.OfflineBytes += d.sizes[id]
			case ordinaryContent:
				d.CacheBytes += d.sizes[id]
			case deletedContent:
				d.DeletedBytes += d.sizes[id]
			default:
				d.ProtectedBytes += d.sizes[id]
			}
		}
	}
	if len(release) == 0 {
		return nil
	}
	return s.releaseStorageBatch(ctx, release)
}

func (s *Store) releaseStorageBatch(ctx context.Context, ids []int64) error {
	root, err := os.OpenRoot(s.opts.Path)
	if err != nil {
		return err
	}
	defer root.Close()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	encoded := encode(ids)
	if _, err = tx.ExecContext(ctx, `UPDATE nodes SET complete=(size=0 AND deleted=0) WHERE id IN (SELECT value FROM json_each(?))`, encoded); err != nil {
		return err
	}
	if _, err = tx.ExecContext(ctx, `DELETE FROM ranges WHERE node IN (SELECT value FROM json_each(?))`, encoded); err != nil {
		return err
	}
	if err = tx.Commit(); err != nil {
		return err
	}
	// A crash here leaves extra bytes, never false availability. A later
	// pass still finds the file even if it has no remaining range records.
	s.hit("after-storage-commit")
	for _, id := range ids {
		name := filepath.Join("content", strconv.FormatInt(id, 10)+".bin")
		if err := root.Remove(name); err != nil && !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("释放缓存节点 %d 失败: %w", id, err)
		}
	}
	return nil
}

// A cursor over the partial index bounds the work per maintenance tick.
// Revisit finished sweeps: an upload can materialize its old base after a
// concurrent unlink, and previously open files eventually become eligible.
func (s *Store) maintainStorage() error {
	if s.blocked.Load() || !s.storage.mu.TryLock() {
		return nil
	}
	defer s.storage.mu.Unlock()
	if !time.Now().Before(s.storage.nextSweep) {
		ids, err := s.deletedCandidates()
		if err != nil {
			return fmt.Errorf("查询缓存淘汰候选失败: %w", err)
		}
		var existing []int64
		for _, id := range ids {
			if info, err := os.Lstat(s.content(id)); err == nil && info.Mode().IsRegular() {
				existing = append(existing, id)
			} else if err != nil && !errors.Is(err, os.ErrNotExist) {
				return err
			}
		}
		if len(existing) > 0 {
			files, err := os.ReadDir(filepath.Join(s.opts.Path, "snapshots"))
			if err != nil {
				return err
			}
			d := &storageScan{}
			for _, file := range files {
				if strings.HasSuffix(file.Name(), ".bin") {
					d.record("snapshots", file.Name(), 0)
				}
			}
			if err := s.storageBatch(s.ctx, existing, d, deletedContent); err != nil {
				return err
			}
			s.invalidateStorageUsage()
		}
		if len(ids) == storageBatch {
			s.storage.cursor = ids[len(ids)-1]
		} else {
			s.storage.cursor = 0
			s.storage.nextSweep = time.Now().Add(30 * time.Second)
		}
	}
	return s.compactDatabase(s.ctx, false)
}

func (s *Store) deletedCandidates() ([]int64, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	rows, err := s.db.QueryContext(s.ctx, `SELECT id FROM nodes WHERE deleted=1 AND dir=0 AND id>? ORDER BY id LIMIT ?`, s.storage.cursor, storageBatch)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var ids []int64
	for rows.Next() {
		var id int64
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		ids = append(ids, id)
	}
	return ids, rows.Err()
}
