package store

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	sqlite3 "github.com/mattn/go-sqlite3"
)

type childIdentity struct {
	parent int64
	name   string
}

// This is a read accelerator. SQLite remains the durable namespace authority.
// An update hook runs before an INSERT/UPDATE/DELETE returns, including in a
// transaction which later rolls back. Dropping a cache entry on rollback is
// harmless; all store queries/mutations still share the namespace mutex.
type metadataCache struct {
	nodes            sync.Map
	children         sync.Map
	count            atomic.Int64
	epoch            atomic.Uint64
	directories      map[int64]directorySnapshot
	directoryEntries int
	directoryParents map[int64]int64
	pending          map[int64]directoryMutation
}

type directoryMutation struct {
	epoch  uint64
	parent int64
}

type directorySnapshot struct {
	epoch    uint64
	revision uint64
	entries  []os.FileInfo
}

// CachedDirectoryRevision is a token for an already enumerated, immutable
// listing. NFS can reuse prepared pages only while this token stays current.
// A miss must fall back to ReadDir: it must never imply an empty directory.
func (s *Store) CachedDirectoryRevision(name string) (uint64, uint64, error) {
	name, err := clean(name)
	if err != nil {
		return 0, 0, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	node, err := s.lookup(name)
	if err != nil {
		return 0, 0, err
	}
	if !node.Dir || node.Deleted || !node.Enumerated {
		return 0, 0, os.ErrNotExist
	}
	s.metadata.reconcileDirectories(s.db)
	snapshot, ok := s.metadata.directories[node.ID]
	if !ok || snapshot.epoch != s.metadata.epoch.Load() {
		return 0, 0, os.ErrNotExist
	}
	if s.online.Load() && time.Since(time.Unix(0, node.Refreshed)) > s.opts.DirectoryTTL {
		s.signal()
	}
	return uint64(node.ID), snapshot.revision, nil
}

func (c *metadataCache) invalidate(_ int, _ string, table string, id int64) {
	if table != "nodes" {
		return
	}
	epoch := c.epoch.Add(1)
	mutation, pending := c.pending[id]
	if !pending {
		mutation.parent = c.directoryParents[id]
	}
	if previous, ok := c.nodes.LoadAndDelete(id); ok {
		node := previous.(Node)
		if !pending {
			mutation.parent = node.Parent
		}
		c.children.Delete(childIdentity{node.Parent, node.Name})
		c.count.Add(-1)
	}
	if len(c.directories) > 0 {
		if c.pending == nil {
			c.pending = make(map[int64]directoryMutation)
		}
		mutation.epoch = epoch
		c.pending[id] = mutation
		if len(c.pending) > 16384 {
			c.clearDirectories()
		}
	}
}

// Directory results are immutable and only accessed with Store.mu held.
// Reconcile after a SQLite statement/transaction, never inside its update hook:
// the hook only knows the row ID, so a move needs both its old and current parent.
// Keep the epoch for conservative misses and access.go's proven access-only
// checkpoint preservation. An unsuccessful query simply drops all snapshots.
func (c *metadataCache) reconcileDirectories(db *sql.DB) {
	if len(c.pending) == 0 {
		return
	}
	parents := make(map[int64]uint64)
	for id, mutation := range c.pending {
		parents[id] = max(parents[id], mutation.epoch)
		parents[mutation.parent] = max(parents[mutation.parent], mutation.epoch)
	}
	ids := make([]any, 0, len(c.pending))
	for id := range c.pending {
		ids = append(ids, id)
	}
	// Stay below SQLite's variable limit and avoid one query per changed row.
	for start := 0; start < len(ids); start += 256 {
		batch := ids[start:min(start+256, len(ids))]
		rows, err := db.Query(`SELECT id,parent FROM nodes WHERE id IN (`+strings.TrimSuffix(strings.Repeat("?,", len(batch)), ",")+`)`, batch...)
		if err != nil {
			c.clearDirectories()
			return
		}
		for rows.Next() {
			var id, parent int64
			if err = rows.Scan(&id, &parent); err != nil {
				break
			}
			parents[parent] = max(parents[parent], c.pending[id].epoch)
		}
		rowError := rows.Err()
		rows.Close()
		if err != nil || rowError != nil {
			c.clearDirectories()
			return
		}
	}
	epoch := c.epoch.Load()
	for parent, snapshot := range c.directories {
		if snapshot.epoch == 0 {
			continue
		}
		if parents[parent] > snapshot.epoch {
			snapshot.epoch = 0 // Never revive a snapshot stale before this batch.
		} else {
			snapshot.epoch = epoch
		}
		c.directories[parent] = snapshot
	}
	c.pending = nil
}

func (c *metadataCache) clearDirectories() {
	c.directories = nil
	c.directoryEntries = 0
	c.directoryParents = nil
	c.pending = nil
}

func (c *metadataCache) directory(parent int64) ([]os.FileInfo, bool) {
	snapshot, ok := c.directories[parent]
	if !ok || snapshot.epoch != c.epoch.Load() {
		return nil, false
	}
	return append([]os.FileInfo(nil), snapshot.entries...), true
}

func (c *metadataCache) rememberDirectory(parent int64, entries []os.FileInfo) {
	if len(entries) > 16384 {
		return
	}
	if old, ok := c.directories[parent]; ok {
		c.directoryEntries -= len(old.entries)
		for _, entry := range old.entries {
			id := int64(entry.(fileInfo).PersistentNodeID())
			if c.directoryParents[id] == parent {
				delete(c.directoryParents, id)
			}
		}
	}
	if c.directoryEntries+len(entries) > 16384 || len(c.directories) >= 1024 {
		c.clearDirectories()
	}
	if c.directories == nil {
		c.directories = make(map[int64]directorySnapshot)
		c.directoryParents = make(map[int64]int64)
	}
	for _, entry := range entries {
		c.directoryParents[int64(entry.(fileInfo).PersistentNodeID())] = parent
	}
	epoch := c.epoch.Load()
	c.directories[parent] = directorySnapshot{epoch: epoch, revision: epoch, entries: append([]os.FileInfo(nil), entries...)}
	c.directoryEntries += len(entries)
}

func (c *metadataCache) remember(node *Node) {
	if c.count.Load() >= 16384 {
		c.nodes.Clear()
		c.children.Clear()
		c.count.Store(0)
	}
	if _, loaded := c.nodes.LoadOrStore(node.ID, *node); !loaded {
		c.count.Add(1)
	}
	if !node.Deleted {
		c.children.Store(childIdentity{node.Parent, node.Name}, node.ID)
	}
}

type sqliteConnector struct {
	dsn    string
	sqlite *sqlite3.SQLiteDriver
}

func (c sqliteConnector) Connect(context.Context) (driver.Conn, error) { return c.sqlite.Open(c.dsn) }
func (c sqliteConnector) Driver() driver.Driver                        { return c.sqlite }
