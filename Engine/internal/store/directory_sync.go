package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"path"
	"strings"
	"syscall"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

func (s *Store) refreshDirectory(p string) error {
	backend, e := s.remoteBackend()
	if e != nil {
		return e
	}
	s.mu.Lock()
	parentBefore, e := s.lookup(p)
	var before *directoryView
	var token string
	if e == nil {
		if !parentBefore.Dir {
			e = syscall.ENOTDIR
		} else {
			before, e = s.directoryView(parentBefore.ID)
			if e == nil && parentBefore.Enumerated {
				err := s.db.QueryRow(`SELECT token FROM directory_sync WHERE node=? AND path=?`, parentBefore.ID, p).Scan(&token)
				if err != nil && !errors.Is(err, sql.ErrNoRows) {
					e = err
				}
			}
		}
	}
	s.mu.Unlock()
	if e != nil {
		return e
	}
	ctx, cancel := context.WithTimeout(s.ctx, 10*time.Second)
	defer cancel()
	delta := remote.DirectoryDelta{Full: true}
	if incremental, ok := backend.(remote.DirectorySyncer); ok {
		delta, e = incremental.SyncDirectory(ctx, p, token)
		if errors.Is(e, remote.ErrSyncTokenInvalid) {
			delta, e = incremental.SyncDirectory(ctx, p, "")
		}
		if errors.Is(e, remote.ErrUnsupported) {
			delta = remote.DirectoryDelta{Full: true}
			delta.Entries, e = backend.List(ctx, p)
		}
	} else {
		delta.Entries, e = backend.List(ctx, p)
	}
	if e != nil {
		s.remoteFailure(e)
		return e
	}
	if !delta.Full && token == "" {
		return errors.New("incremental directory reply has no baseline")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	parent, e := s.lookup(p)
	if e != nil {
		return e
	}
	if !parent.Dir {
		return syscall.ENOTDIR
	}
	if !sameLocalNode(parentBefore, parent) || parent.Refreshed != parentBefore.Refreshed {
		// Another refresh or namespace mutation won while this List was in flight.
		return nil
	}
	after, e := s.directoryView(parent.ID)
	if e != nil {
		return e
	}
	for id, n := range after.nodes {
		if before.protected[id] || !sameLocalNode(before.nodes[id], n) {
			after.protect(id)
		}
	}
	existing, dirty := after.children, after.protected
	tx, e := s.db.Begin()
	if e != nil {
		return e
	}
	defer tx.Rollback()
	seen := map[string]bool{}
	now := time.Now().UnixNano()
	canAdvanceToken := true
	for _, entry := range delta.Entries {
		entryPath, e := clean(entry.Path)
		if e != nil || entryPath != entry.Path || strings.ContainsAny(entry.Path, "\x00\r\n") {
			return errors.New("invalid directory entry path")
		}
		entryParent := path.Dir(entryPath)
		if entryParent == "." {
			entryParent = ""
		}
		if entryParent != p {
			return fmt.Errorf("server returned entry outside listed directory")
		}
		name := path.Base(entryPath)
		if name == "." || name == "" || seen[name] {
			return errors.New("invalid or duplicate directory entry")
		}
		seen[name] = true
		n := existing[name]
		// Offline moves have already removed the source name locally. A List
		// racing their remote replay must not recreate that name with a new ID.
		// Keep the before snapshot too: the move may finish while List is held.
		if before.moveSources[entryPath] || after.moveSources[entryPath] {
			canAdvanceToken = false
			continue
		}
		if prior := before.children[name]; prior != nil && !prior.Deleted && (n == nil || n.ID != prior.ID) {
			canAdvanceToken = false
			// A locally moved/deleted node must not be recreated at its old name
			// by the snapshot taken before that namespace operation completed.
			continue
		}
		base := entry.Version
		base.Exists = true
		if !base.IsDir && base.Size == 0 {
			base.Hash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
		}
		if n != nil && (dirty[n.ID] || s.inuse[n.ID] > 0) {
			canAdvanceToken = false
			continue
		}
		if n != nil && n.Deleted {
			n = nil
		}
		if n == nil {
			_, e = tx.Exec(`INSERT INTO nodes(parent,name,dir,size,mtime,complete,base,accessed) VALUES(?,?,?,?,?,?,?,?)`, parent.ID, name, base.IsDir, base.Size, base.ModTime, base.IsDir || base.Size == 0, encode(base), now)
		} else {
			if n.Dir && !base.IsDir {
				if _, e = tx.Exec(`WITH RECURSIVE subtree(id) AS (SELECT id FROM nodes WHERE parent=? UNION ALL SELECT n.id FROM nodes n JOIN subtree s ON n.parent=s.id) UPDATE nodes SET deleted=1 WHERE id IN subtree`, n.ID); e != nil {
					return e
				}
			}
			changed := !sameVersion(n.Base, base)
			mtime := base.ModTime
			if !changed {
				base.Hash = n.Base.Hash
				// Upload completion records the server's comparison version in
				// Base. Preserve the local timestamp already seen by editors when
				// refreshing those same bytes (servers may round to seconds).
				mtime = n.Mtime
			}
			if !changed && n.Dir == base.IsDir && n.Size == base.Size && n.Mtime == mtime && n.Base == base {
				// A metadata refresh is not a write to every unchanged child.
				// Keep their cached lookups and avoid thousands of WAL updates.
				continue
			}
			_, e = tx.Exec(`UPDATE nodes SET enumerated=CASE WHEN dir=? THEN enumerated ELSE 0 END,refreshed=CASE WHEN dir=? THEN refreshed ELSE 0 END,dir=?,size=?,mtime=?,complete=?,base=? WHERE id=?`, base.IsDir, base.IsDir, base.IsDir, base.Size, mtime, (n.Complete && !changed) || base.IsDir || base.Size == 0, encode(base), n.ID)
			if e == nil && changed {
				_, e = tx.Exec(`DELETE FROM ranges WHERE node=?`, n.ID)
			}
		}
		if e != nil {
			return e
		}
	}
	deleted := make(map[string]bool, len(delta.Deleted))
	for _, remotePath := range delta.Deleted {
		name, err := clean(remotePath)
		parentPath := path.Dir(name)
		if parentPath == "." {
			parentPath = ""
		}
		if err != nil || name != remotePath || strings.ContainsAny(remotePath, "\x00\r\n") || name == "" || parentPath != p || seen[path.Base(name)] {
			return errors.New("invalid incremental directory deletion")
		}
		deleted[path.Base(name)] = true
	}
	for name, n := range existing {
		missing := delta.Full && !seen[name] || deleted[name]
		if missing && (dirty[n.ID] || s.inuse[n.ID] > 0) {
			canAdvanceToken = false
		}
		if missing && !dirty[n.ID] && s.inuse[n.ID] == 0 && !n.Deleted {
			// Tombstone descendants as well: otherwise maintenance can refresh
			// an unreachable cached directory on every maintenance pass.
			_, e = tx.Exec(`WITH RECURSIVE subtree(id) AS (SELECT ? UNION ALL SELECT n.id FROM nodes n JOIN subtree s ON n.parent=s.id) UPDATE nodes SET deleted=1 WHERE id IN subtree`, n.ID)
			if e != nil {
				return e
			}
		}
	}
	if delta.Token != "" && canAdvanceToken {
		_, e = tx.Exec(`INSERT INTO directory_sync(node,path,token) VALUES(?,?,?) ON CONFLICT(node) DO UPDATE SET path=excluded.path,token=excluded.token`, parent.ID, p, delta.Token)
	} else {
		_, e = tx.Exec(`DELETE FROM directory_sync WHERE node=?`, parent.ID)
	}
	if e != nil {
		return e
	}
	_, e = tx.Exec(`UPDATE nodes SET enumerated=1,refreshed=? WHERE id=?`, now, parent.ID)
	if e != nil {
		return e
	}
	if p == "" {
		_, e = tx.Exec(`UPDATE meta SET value='1' WHERE key='initialized'`)
		if e != nil {
			return e
		}
	}
	if e = tx.Commit(); e != nil {
		return e
	}
	if p == "" {
		s.initialized.Store(true)
	}
	return nil
}
