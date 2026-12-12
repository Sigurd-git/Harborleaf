package store

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode/utf8"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	"github.com/go-git/go-billy/v5"
)

var _ billy.Filesystem = (*Store)(nil)
var _ billy.Change = (*Store)(nil)

type fileInfo struct{ node Node }

func (f fileInfo) Name() string             { return f.node.Name }
func (f fileInfo) PersistentNodeID() uint64 { return uint64(f.node.ID) }
func (f fileInfo) Size() int64 {
	if f.node.Dir {
		return 0
	}
	return f.node.Size
}
func (f fileInfo) Mode() os.FileMode {
	if f.node.Dir {
		return os.ModeDir | 0700
	}
	return 0600
}
func (f fileInfo) ModTime() time.Time       { return time.Unix(0, f.node.Mtime) }
func (f fileInfo) IsDir() bool              { return f.node.Dir }
func (s *Store) Root() string               { return "/" }
func (s *Store) Join(elem ...string) string { return path.Join(elem...) }
func (s *Store) Chroot(p string) (billy.Filesystem, error) {
	p, e := clean(p)
	if e != nil {
		return nil, e
	}
	if p != "" {
		return nil, syscall.EPERM
	}
	return s, nil
}
func (s *Store) Capabilities() billy.Capability {
	if s.opts.ReadOnly {
		return billy.ReadCapability | billy.SeekCapability
	}
	return billy.AllCapabilities
}

// ensurePath never turns an unknown offline directory into an empty directory.
func (s *Store) ensurePath(p string) error {
	parts := strings.Split(p, "/")
	if p == "" {
		return nil
	}
	parentPath := path.Dir(p)
	if parentPath == "." {
		parentPath = ""
	}
	s.mu.Lock()
	parent, parentError := s.lookup(parentPath)
	s.mu.Unlock()
	if parentError == nil {
		if !parent.Dir {
			return syscall.ENOTDIR
		}
		if parent.Enumerated {
			return nil
		}
	}
	current := ""
	for _, part := range parts {
		s.mu.Lock()
		n, e := s.lookup(current)
		s.mu.Unlock()
		if e != nil {
			return e
		}
		if !n.Dir {
			return syscall.ENOTDIR
		}
		if !n.Enumerated {
			if e = s.refreshDirectory(current); e != nil {
				return e
			}
		}
		current = path.Join(current, part)
	}
	return nil
}
func (s *Store) Stat(p string) (os.FileInfo, error) {
	p, e := clean(p)
	if e != nil {
		return nil, e
	}
	if e = s.ensurePath(p); e != nil {
		return nil, e
	}
	s.mu.Lock()
	n, e := s.lookup(p)
	s.mu.Unlock()
	if e != nil {
		return nil, e
	}
	return fileInfo{*n}, nil
}
func (s *Store) Lstat(p string) (os.FileInfo, error) { return s.Stat(p) }
func (s *Store) ReadDir(p string) ([]os.FileInfo, error) {
	p, e := clean(p)
	if e != nil {
		return nil, e
	}
	if e = s.ensurePath(p); e != nil {
		return nil, e
	}
	s.mu.Lock()
	n, e := s.lookup(p)
	s.mu.Unlock()
	if e != nil {
		return nil, e
	}
	if !n.Dir {
		return nil, syscall.ENOTDIR
	}
	if !n.Enumerated {
		if e = s.refreshDirectory(p); e != nil {
			return nil, e
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.metadata.reconcileDirectories(s.db)
	if cached, ok := s.metadata.directory(n.ID); ok {
		if s.online.Load() && time.Since(time.Unix(0, n.Refreshed)) > s.opts.DirectoryTTL {
			s.signal()
		}
		return cached, nil
	}
	rows, e := s.db.Query(`SELECT `+nodeCols+` FROM nodes WHERE parent=? AND deleted=0 ORDER BY name COLLATE BINARY`, n.ID)
	if e != nil {
		return nil, e
	}
	defer rows.Close()
	var out []os.FileInfo
	for rows.Next() {
		child, e := scanNode(rows)
		if e != nil {
			return nil, e
		}
		s.metadata.remember(child)
		out = append(out, fileInfo{*child})
	}
	if e = rows.Err(); e != nil {
		return nil, e
	}
	s.metadata.rememberDirectory(n.ID, out)
	if s.online.Load() && time.Since(time.Unix(0, n.Refreshed)) > s.opts.DirectoryTTL {
		s.signal()
	}
	return out, nil
}
func (s *Store) Create(p string) (billy.File, error) {
	return s.OpenFile(p, os.O_RDWR|os.O_CREATE|os.O_TRUNC, 0600)
}
func (s *Store) Open(p string) (billy.File, error) { return s.OpenFile(p, os.O_RDONLY, 0) }
func (s *Store) OpenFile(p string, flag int, perm os.FileMode) (billy.File, error) {
	p, e := clean(p)
	if e != nil {
		return nil, e
	}
	if e = s.ensurePath(p); e != nil {
		return nil, e
	}
	writable := flag&(os.O_WRONLY|os.O_RDWR) != 0
	if writable || flag&os.O_CREATE != 0 {
		if e = s.editable(); e != nil {
			return nil, e
		}
	}
	s.mu.Lock()
	if writable || flag&(os.O_CREATE|os.O_TRUNC) != 0 {
		if e = s.guardTrashMutationLocked(p); e != nil {
			s.mu.Unlock()
			return nil, e
		}
	}
	n, e := s.lookup(p)
	if s.ignoreFinderFile(p, n != nil && n.Dir) && (e == nil || errors.Is(e, os.ErrNotExist)) {
		// Keep any already cached bytes readable, without asking the server
		// for missing bytes. Writes are refused before an inode or op is made.
		if writable || flag&(os.O_CREATE|os.O_TRUNC) != 0 {
			s.mu.Unlock()
			return nil, syscall.EROFS
		}
		if n == nil || !n.Complete {
			s.mu.Unlock()
			return nil, os.ErrNotExist
		}
	}
	created := false
	if e != nil && errors.Is(e, os.ErrNotExist) && flag&os.O_CREATE != 0 {
		parentPath := path.Dir(p)
		if parentPath == "." {
			parentPath = ""
		}
		parent, e2 := s.lookup(parentPath)
		if e2 != nil {
			s.mu.Unlock()
			return nil, e2
		}
		if !parent.Dir {
			s.mu.Unlock()
			return nil, syscall.ENOTDIR
		}
		tx, e2 := s.db.Begin()
		if e2 != nil {
			s.mu.Unlock()
			return nil, e2
		}
		now := time.Now().UnixNano()
		res, e2 := tx.Exec(`INSERT INTO nodes(parent,name,dir,mtime,complete,base) VALUES(?,?,0,?,1,?)`, parent.ID, path.Base(p), now, encode(remote.Version{}))
		if e2 == nil {
			var id int64
			id, e2 = res.LastInsertId()
			if e2 == nil {
				n = &Node{ID: id, Parent: parent.ID, Name: path.Base(p), Mtime: now, Complete: true}
				e2 = s.enqueue(tx, n, "upload", p, "", remote.Version{}, 2*time.Second)
			}
		}
		if e2 != nil {
			tx.Rollback()
			s.mu.Unlock()
			return nil, e2
		}
		if _, e2 = tx.Exec(`UPDATE nodes SET mtime=? WHERE id=?`, now, parent.ID); e2 != nil {
			tx.Rollback()
			s.mu.Unlock()
			return nil, e2
		}
		s.hit("before-create-commit")
		e2 = tx.Commit()
		if e2 != nil {
			s.mu.Unlock()
			return nil, e2
		}
		s.noteForegroundCommit(time.Now())
		s.hit("after-create-commit")
		created = true
		e = nil
		s.signal()
	} else if e == nil && flag&(os.O_CREATE|os.O_EXCL) == (os.O_CREATE|os.O_EXCL) {
		s.mu.Unlock()
		return nil, os.ErrExist
	}
	if e != nil {
		s.mu.Unlock()
		return nil, e
	}
	if n.Dir {
		s.mu.Unlock()
		return nil, syscall.EISDIR
	}
	s.inuse[n.ID]++
	s.mu.Unlock()
	if writable && !n.Complete {
		if e = s.ensureRange(n.ID, 0, n.Size); e != nil {
			s.release(n.ID)
			return nil, e
		}
	}
	f := &File{s: s, id: n.ID, name: p, writable: writable}
	// A new inode was already durably created empty in the CREATE transaction.
	// Avoid a second truncate transaction for the same initial empty version.
	if flag&os.O_TRUNC != 0 && !created {
		if e = f.Truncate(0); e != nil {
			f.Close()
			return nil, e
		}
	}
	if flag&os.O_APPEND != 0 {
		s.mu.Lock()
		n, e = s.nodeByID(n.ID)
		s.mu.Unlock()
		if e != nil {
			f.Close()
			return nil, e
		}
		f.offset = n.Size
	}
	return f, nil
}
func (s *Store) release(id int64) {
	s.mu.Lock()
	s.inuse[id]--
	if s.inuse[id] <= 0 {
		delete(s.inuse, id)
	}
	s.mu.Unlock()
}
func (s *Store) TempFile(dir, prefix string) (billy.File, error) {
	return s.OpenFile(path.Join(dir, prefix+uuid()), os.O_RDWR|os.O_CREATE|os.O_EXCL, 0600)
}
func (s *Store) MkdirAll(p string, perm os.FileMode) error {
	if e := s.editable(); e != nil {
		return e
	}
	p, e := clean(p)
	if e != nil {
		return e
	}
	current := ""
	for _, part := range strings.Split(p, "/") {
		if part == "" {
			continue
		}
		next := path.Join(current, part)
		if e = s.ensurePath(next); e != nil {
			return e
		}
		s.mu.Lock()
		if e = s.guardTrashMutationLocked(next); e != nil {
			s.mu.Unlock()
			return e
		}
		n, e2 := s.lookup(next)
		if e2 == nil {
			if !n.Dir {
				s.mu.Unlock()
				return syscall.ENOTDIR
			}
			s.mu.Unlock()
			current = next
			continue
		}
		if !errors.Is(e2, os.ErrNotExist) {
			s.mu.Unlock()
			return e2
		}
		parent, e2 := s.lookup(current)
		if e2 != nil {
			s.mu.Unlock()
			return e2
		}
		tx, e2 := s.db.Begin()
		if e2 != nil {
			s.mu.Unlock()
			return e2
		}
		now := time.Now().UnixNano()
		res, e2 := tx.Exec(`INSERT INTO nodes(parent,name,dir,mtime,complete,enumerated) VALUES(?,?,1,?,1,1)`, parent.ID, part, now)
		if e2 == nil {
			var id int64
			id, e2 = res.LastInsertId()
			if e2 == nil {
				e2 = s.enqueue(tx, &Node{ID: id, Parent: parent.ID, Name: part, Dir: true, Mtime: now}, "mkdir", next, "", remote.Version{}, 0)
			}
		}
		if e2 != nil {
			tx.Rollback()
			s.mu.Unlock()
			return e2
		}
		if _, e2 = tx.Exec(`UPDATE nodes SET mtime=? WHERE id=?`, now, parent.ID); e2 != nil {
			tx.Rollback()
			s.mu.Unlock()
			return e2
		}
		e2 = tx.Commit()
		if e2 == nil {
			s.noteForegroundCommit(time.Now())
		}
		s.mu.Unlock()
		if e2 != nil {
			return e2
		}
		s.signal()
		current = next
	}
	return nil
}
func (s *Store) Remove(p string) error {
	if e := s.editable(); e != nil {
		return e
	}
	p, e := clean(p)
	if e != nil {
		return e
	}
	if p == "" {
		return syscall.EPERM
	}
	if e = s.ensurePath(p); e != nil {
		return e
	}
	s.mu.Lock()
	n, e := s.lookup(p)
	s.mu.Unlock()
	if e != nil {
		return e
	}
	if n.Dir && !n.Enumerated {
		if e = s.refreshDirectory(p); e != nil {
			return e
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if e := s.guardTrashMutationLocked(p); e != nil {
		return e
	}
	n, e = s.lookup(p)
	if e != nil {
		return e
	}
	if n.Dir {
		var count int
		if e = s.db.QueryRow(`SELECT count(*) FROM nodes WHERE parent=? AND deleted=0`, n.ID).Scan(&count); e != nil {
			return e
		}
		if count > 0 {
			return syscall.ENOTEMPTY
		}
	}
	tx, e := s.db.Begin()
	if e != nil {
		return e
	}
	defer tx.Rollback()
	if e = s.removeTx(tx, n, p); e != nil {
		return e
	}
	s.hit("before-delete-commit")
	if e = tx.Commit(); e != nil {
		return e
	}
	s.noteForegroundCommit(time.Now())
	s.hit("after-delete-commit")
	s.signal()
	return nil
}

func (s *Store) Rename(old, new string) error {
	if e := s.editable(); e != nil {
		return e
	}
	old, e := clean(old)
	if e != nil {
		return e
	}
	new, e = clean(new)
	if e != nil {
		return e
	}
	if old == "" || new == "" {
		return syscall.EPERM
	}
	if old == new {
		return nil
	}
	if strings.HasPrefix(new, old+"/") {
		return syscall.EINVAL
	}
	if e = s.ensurePath(old); e != nil {
		return e
	}
	if e = s.ensurePath(new); e != nil {
		return e
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if e := s.guardTrashMutationLocked(old); e != nil {
		return e
	}
	if e := s.guardTrashMutationLocked(new); e != nil {
		return e
	}
	tx, e := s.db.Begin()
	if e != nil {
		return e
	}
	defer tx.Rollback()
	if e = s.renameTx(tx, old, new, false); e != nil {
		return e
	}
	s.hit("before-rename-commit")
	if e = tx.Commit(); e != nil {
		return e
	}
	s.noteForegroundCommit(time.Now())
	s.hit("after-rename-commit")
	s.signal()
	return nil
}

// renameTx preserves the ordinary Rename queue ordering inside a caller-owned
// FULL transaction. The caller holds mu and has prepared both parent paths.
func (s *Store) renameTx(tx *sql.Tx, old, new string, noReplace bool) error {
	n, e := s.lookupTx(tx, old)
	if e != nil {
		return e
	}
	target, e2 := s.lookupTx(tx, new)
	if e2 != nil && !errors.Is(e2, os.ErrNotExist) {
		return e2
	}
	parentPath := path.Dir(new)
	if parentPath == "." {
		parentPath = ""
	}
	parent, e := s.lookupTx(tx, parentPath)
	if e != nil {
		return e
	}
	if !parent.Dir {
		return syscall.ENOTDIR
	}
	// Do not translate a rename across the ignore boundary into a remote
	// move or into the replacement upload used for atomic saves.
	if s.ignoreFinderFile(old, n.Dir) || s.ignoreFinderFile(new, n.Dir) {
		return syscall.EROFS
	}
	if target != nil && noReplace {
		return syscall.EEXIST
	}
	if target != nil {
		if n.Dir != target.Dir {
			return syscall.EISDIR
		}
		if target.Dir {
			var count int
			if e = tx.QueryRow(`SELECT count(*) FROM nodes WHERE parent=? AND deleted=0`, target.ID).Scan(&count); e != nil {
				return e
			}
			if count > 0 {
				return syscall.ENOTEMPTY
			}
		}
	}
	replacement := target != nil && !n.Base.Exists && !n.Dir
	if target != nil {
		_, e = tx.Exec(`UPDATE nodes SET deleted=1 WHERE id=?`, target.ID)
		if e != nil {
			return e
		}
		// Replacement saves inherit the original's remote comparison baseline.
		if !n.Base.Exists && !n.Dir {
			n.Base = target.Base
			_, e = tx.Exec(`UPDATE nodes SET base=? WHERE id=?`, encode(n.Base), n.ID)
			if e != nil {
				return e
			}
			// Atomic saves preserve the destination's explicit offline rule.
			var rule pinRule
			if e = tx.QueryRow(nodePinRuleSQL, target.ID, target.ID).Scan(&rule); e != nil {
				return e
			}
			if rule != inheritPin {
				if e = setPinRule(tx, n.ID, rule); e != nil {
					return e
				}
			}
		}
		_, e = tx.Exec(`UPDATE ops SET state='cancelled' WHERE node=? AND state IN ('queued','retry')`, target.ID)
		if e != nil {
			return e
		}
	}
	oldParent := n.Parent
	_, e = tx.Exec(`UPDATE nodes SET parent=?,name=? WHERE id=?`, parent.ID, path.Base(new), n.ID)
	if e != nil {
		return e
	}
	n.Parent = parent.ID
	n.Name = path.Base(new)
	if !n.Base.Exists || replacement {
		_, e = tx.Exec(`UPDATE ops SET state='cancelled' WHERE node=? AND state IN ('queued','retry')`, n.ID)
		if e != nil {
			return e
		}
		kind := "upload"
		if n.Dir {
			kind = "mkdir"
		}
		if e = s.enqueue(tx, n, kind, new, "", n.Base, 2*time.Second); e != nil {
			return e
		}
		if replacement {
			var deps []string
			rows, e := tx.Query(`SELECT id FROM ops WHERE node=? AND state IN ('uploading','verify')`, target.ID)
			if e != nil {
				return e
			}
			for rows.Next() {
				var id string
				if e = rows.Scan(&id); e != nil {
					rows.Close()
					return e
				}
				deps = append(deps, id)
			}
			rows.Close()
			if len(deps) > 0 {
				var id, encoded string
				if e = tx.QueryRow(`SELECT id,depends FROM ops WHERE node=? AND kind='upload' AND path=? AND state='queued' ORDER BY rowid DESC LIMIT 1`, n.ID, new).Scan(&id, &encoded); e != nil {
					return e
				}
				var prior []string
				if e = json.Unmarshal([]byte(encoded), &prior); e != nil {
					return e
				}
				prior = append(prior, deps...)
				if _, e = tx.Exec(`UPDATE ops SET depends=? WHERE id=?`, encode(prior), id); e != nil {
					return e
				}
			}
		}
	} else {
		// Move preserves identity; later child writes use the final namespace path.
		if e = s.enqueue(tx, n, "move", old, new, n.Base, 2*time.Second); e != nil {
			return e
		}
	}
	characters := utf8.RuneCountInString(old)
	_, e = tx.Exec(`UPDATE ops SET path=? || substr(path,?) WHERE state IN ('queued','retry') AND substr(path,1,?)=? AND node<>?`, new, characters+1, characters+1, old+"/", n.ID)
	if e != nil {
		return e
	}
	_, e = tx.Exec(`UPDATE ops SET dest=? || substr(dest,?) WHERE state IN ('queued','retry') AND substr(dest,1,?)=? AND node<>?`, new, characters+1, characters+1, old+"/", n.ID)
	if e != nil {
		return e
	}
	if n.Dir {
		var parentOperation string
		if e = tx.QueryRow(`SELECT id FROM ops WHERE node=? AND kind IN ('mkdir','move') AND state='queued' ORDER BY rowid DESC LIMIT 1`, n.ID).Scan(&parentOperation); e != nil {
			return e
		}
		rows, e := tx.Query(`SELECT id,depends FROM ops WHERE state IN ('queued','retry') AND substr(path,1,?)=? AND node<>?`, utf8.RuneCountInString(new)+1, new+"/", n.ID)
		if e != nil {
			return e
		}
		type dependencyUpdate struct {
			id   string
			deps []string
		}
		var updates []dependencyUpdate
		for rows.Next() {
			var id, encoded string
			if e = rows.Scan(&id, &encoded); e != nil {
				rows.Close()
				return e
			}
			var deps []string
			if e = json.Unmarshal([]byte(encoded), &deps); e != nil {
				rows.Close()
				return e
			}
			deps = append(deps, parentOperation)
			updates = append(updates, dependencyUpdate{id, deps})
		}
		rows.Close()
		for _, update := range updates {
			if _, e = tx.Exec(`UPDATE ops SET depends=? WHERE id=?`, encode(update.deps), update.id); e != nil {
				return e
			}
		}
	}
	if _, e = tx.Exec(`UPDATE nodes SET mtime=? WHERE id IN (?,?)`, time.Now().UnixNano(), oldParent, parent.ID); e != nil {
		return e
	}
	return s.addMoveDestinationDependencies(tx, n.ID, new)
}

func (s *Store) Chmod(p string, mode os.FileMode) error { _, e := s.Stat(p); return e }
func (s *Store) Chown(p string, uid, gid int) error     { _, e := s.Stat(p); return e }
func (s *Store) Lchown(p string, uid, gid int) error    { return s.Chown(p, uid, gid) }
func (s *Store) Chtimes(p string, atime, mtime time.Time) error {
	if e := s.editable(); e != nil {
		return e
	}
	p, e := clean(p)
	if e != nil {
		return e
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if e = s.guardTrashMutationLocked(p); e != nil {
		return e
	}
	n, e := s.lookup(p)
	if e != nil {
		return e
	}
	_, e = s.db.Exec(`UPDATE nodes SET mtime=? WHERE id=?`, mtime.UnixNano(), n.ID)
	if e == nil {
		s.noteForegroundCommit(time.Now())
	}
	return e
}
func (s *Store) Symlink(target, link string) error { return syscall.EPERM }
func (s *Store) Readlink(p string) (string, error) { return "", syscall.EINVAL }

type File struct {
	mu               sync.Mutex
	s                *Store
	id               int64
	name             string
	offset           int64
	writable, closed bool
}

var _ billy.File = (*File)(nil)

func (f *File) Name() string { return f.name }
func (f *File) Close() error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if !f.closed {
		f.closed = true
		f.s.release(f.id)
	}
	return nil
}
func (f *File) Lock() error   { return nil }
func (f *File) Unlock() error { return nil }
func (f *File) Read(p []byte) (int, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.closed {
		return 0, os.ErrClosed
	}
	n, e := f.s.readAt(f.id, p, f.offset)
	f.offset += int64(n)
	return n, e
}
func (f *File) ReadAt(p []byte, offset int64) (int, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.closed {
		return 0, os.ErrClosed
	}
	return f.s.readAt(f.id, p, offset)
}
func (f *File) Seek(offset int64, whence int) (int64, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.closed {
		return 0, os.ErrClosed
	}
	switch whence {
	case io.SeekStart:
	case io.SeekCurrent:
		offset += f.offset
	case io.SeekEnd:
		f.s.mu.Lock()
		n, e := f.s.nodeByID(f.id)
		f.s.mu.Unlock()
		if e != nil {
			return 0, e
		}
		offset += n.Size
	default:
		return 0, syscall.EINVAL
	}
	if offset < 0 {
		return 0, syscall.EINVAL
	}
	f.offset = offset
	return offset, nil
}
func (f *File) Write(p []byte) (int, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.closed {
		return 0, os.ErrClosed
	}
	if !f.writable {
		return 0, syscall.EBADF
	}
	n, e := f.s.writeAt(f.id, p, f.offset)
	f.offset += int64(n)
	return n, e
}
func (f *File) Truncate(size int64) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.closed {
		return os.ErrClosed
	}
	if !f.writable {
		return syscall.EBADF
	}
	if size < 0 {
		return syscall.EINVAL
	}
	return f.s.truncate(f.id, size)
}

func (s *Store) ignoreFinderFile(p string, directory bool) bool {
	return s.opts.IgnoreFinderMetadata && !directory && path.Base(p) == ".DS_Store"
}

func (s *Store) enqueue(tx *sql.Tx, n *Node, kind, p, dest string, base remote.Version, delay time.Duration) error {
	if kind == "upload" && s.ignoreFinderFile(p, n.Dir) {
		return syscall.EROFS
	}
	var id string
	if kind == "upload" {
		_ = tx.QueryRow(`SELECT id FROM ops WHERE node=? AND kind='upload' AND path=? AND state IN ('queued','retry') ORDER BY rowid DESC LIMIT 1`, n.ID, p).Scan(&id)
	}
	available := time.Now().Add(delay).UnixNano()
	if id != "" {
		// The snapshot hash identifies the previous generation's immutable
		// bytes. Retaining it could upload those bytes and retire newer edits.
		_, e := tx.Exec(`UPDATE ops SET generation=?,size=?,mtime=?,available=?,state='queued',hash='',error='',reason_code='' WHERE id=?`, n.Generation, n.Size, n.Mtime, available, id)
		return e
	}
	var deps []string
	// Enumerating the few ancestor paths permits indexed lookups. A substring
	// predicate over every pending upload makes a small-file batch quadratic.
	ancestors := []string{p}
	for parent := path.Dir(p); parent != "." && parent != "/" && parent != ""; parent = path.Dir(parent) {
		ancestors = append(ancestors, parent)
	}
	placeholders := strings.TrimSuffix(strings.Repeat("?,", len(ancestors)), ",")
	query := `SELECT id FROM ops WHERE node=? AND state NOT IN ('done','cancelled','resolved') UNION SELECT id FROM ops WHERE kind='move' AND state NOT IN ('done','cancelled','resolved') AND dest IN (` + placeholders + `)`
	arguments := []any{n.ID}
	for _, ancestor := range ancestors {
		arguments = append(arguments, ancestor)
	}
	if len(ancestors) > 1 {
		query += ` UNION SELECT id FROM ops WHERE kind='mkdir' AND state NOT IN ('done','cancelled','resolved') AND path IN (` + strings.TrimSuffix(strings.Repeat("?,", len(ancestors)-1), ",") + `)`
		for _, ancestor := range ancestors[1:] {
			arguments = append(arguments, ancestor)
		}
	}
	rows, e := tx.Query(query, arguments...)
	if e != nil {
		return e
	}
	for rows.Next() {
		var dep string
		if e = rows.Scan(&dep); e != nil {
			rows.Close()
			return e
		}
		deps = append(deps, dep)
	}
	e = rows.Err()
	rows.Close()
	if e != nil {
		return e
	}
	// Parent removals wait for children, including conflicted deletes.
	if kind == "delete" && n.Dir {
		rows, e = tx.Query(`SELECT id FROM ops WHERE state NOT IN ('done','cancelled','resolved') AND substr(path,1,?)=?`, utf8.RuneCountInString(p)+1, p+"/")
		if e != nil {
			return e
		}
		for rows.Next() {
			var d string
			if e = rows.Scan(&d); e != nil {
				rows.Close()
				return e
			}
			deps = append(deps, d)
		}
		rows.Close()
	}
	_, e = tx.Exec(`INSERT INTO ops(id,node,kind,path,dest,base,generation,size,mtime,state,available,depends) VALUES(?,?,?,?,?,?,?,?,?,'queued',?,?)`, uuid(), n.ID, kind, p, dest, encode(base), n.Generation, n.Size, n.Mtime, available, encode(deps))
	return e
}
func (s *Store) writeAt(id int64, data []byte, offset int64) (count int, resultErr error) {
	defer func() { s.recordSaveFailure(id, resultErr) }()
	if e := s.editable(); e != nil {
		return 0, e
	}
	if offset < 0 || offset > 1<<60 || int64(len(data)) > 1<<60-offset {
		return 0, syscall.EINVAL
	}
	if len(data) == 0 {
		return 0, nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	n, e := s.nodeByID(id)
	if e != nil {
		return 0, e
	}
	if !n.Complete {
		return 0, ErrNeedsNetwork
	}
	_, free, e := s.Usage()
	if e != nil {
		return 0, e
	}
	if int64(free) < int64(len(data))+8<<20 {
		return 0, syscall.ENOSPC
	}
	p, e := s.pathOf(id)
	if e != nil && !n.Deleted {
		return 0, e
	}
	tx, e := s.db.Begin()
	if e != nil {
		return 0, e
	}
	defer tx.Rollback()
	n.Generation++
	n.Size = max(n.Size, offset+int64(len(data)))
	n.Mtime = time.Now().UnixNano()
	_, e = tx.Exec(`INSERT INTO chunks(node,generation,offset,length,data) VALUES(?,?,?,?,?)`, id, n.Generation, offset, len(data), data)
	if e != nil {
		return 0, e
	}
	_, e = tx.Exec(`UPDATE nodes SET generation=?,size=?,mtime=? WHERE id=?`, n.Generation, n.Size, n.Mtime, id)
	if e != nil {
		return 0, e
	}
	if !n.Deleted {
		if e = s.enqueue(tx, n, "upload", p, "", n.Base, 2*time.Second); e != nil {
			return 0, e
		}
	}
	s.hit("before-write-commit")
	if e = tx.Commit(); e != nil {
		return 0, e
	}
	s.noteForegroundCommit(time.Now())
	s.hit("after-write-commit")
	s.signal()
	return len(data), nil
}
func (s *Store) truncate(id, size int64) (resultErr error) {
	defer func() { s.recordSaveFailure(id, resultErr) }()
	if e := s.editable(); e != nil {
		return e
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	n, e := s.nodeByID(id)
	if e != nil {
		return e
	}
	if n.Size == size && n.Complete {
		return nil
	}
	if size != 0 && !n.Complete {
		return ErrNeedsNetwork
	}
	p, e := s.pathOf(id)
	if e != nil && !n.Deleted {
		return e
	}
	tx, e := s.db.Begin()
	if e != nil {
		return e
	}
	defer tx.Rollback()
	n.Generation++
	n.Size = size
	n.Mtime = time.Now().UnixNano()
	n.Complete = true
	_, e = tx.Exec(`INSERT INTO chunks(node,generation,offset,length) VALUES(?,?,-1,?)`, id, n.Generation, size)
	if e != nil {
		return e
	}
	_, e = tx.Exec(`UPDATE nodes SET generation=?,size=?,mtime=?,complete=1 WHERE id=?`, n.Generation, n.Size, n.Mtime, id)
	if e != nil {
		return e
	}
	if !n.Deleted {
		if e = s.enqueue(tx, n, "upload", p, "", n.Base, 2*time.Second); e != nil {
			return e
		}
	}
	s.hit("before-truncate-commit")
	if e = tx.Commit(); e != nil {
		return e
	}
	s.noteForegroundCommit(time.Now())
	s.hit("after-truncate-commit")
	s.signal()
	return nil
}

func pathError(op, p string, e error) error {
	if e == nil {
		return nil
	}
	return &os.PathError{Op: op, Path: p, Err: e}
}
func unsupported(p string) error { return fmt.Errorf("unsupported: %s", p) }
