package store

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/Sigurd-git/cloudmount/engine/internal/remote"
)

type writeChunk struct {
	offset, length, generation int64
	data                       []byte
}

func (s *Store) chunks(id, gen, lo, hi int64) ([]writeChunk, error) {
	rows, e := s.db.Query(`SELECT offset,length,generation,data FROM chunks WHERE node=? AND generation<=? AND (offset<0 OR (offset<? AND offset+length>?)) ORDER BY seq`, id, gen, hi, lo)
	if e != nil {
		return nil, e
	}
	defer rows.Close()
	var out []writeChunk
	for rows.Next() {
		var c writeChunk
		if e = rows.Scan(&c.offset, &c.length, &c.generation, &c.data); e != nil {
			return nil, e
		}
		out = append(out, c)
	}
	return out, rows.Err()
}
func (s *Store) readAt(id int64, buf []byte, offset int64) (int, error) {
	if offset < 0 {
		return 0, syscall.EINVAL
	}
	if len(buf) == 0 {
		return 0, nil
	}
retry:
	s.mu.Lock()
	n, e := s.nodeByID(id)
	s.mu.Unlock()
	if e != nil {
		return 0, e
	}
	if offset >= n.Size {
		return 0, io.EOF
	}
	count := min(int64(len(buf)), n.Size-offset)
	if !n.Complete {
		if e = s.ensureRange(id, offset, count); e != nil {
			return 0, e
		}
	}
	s.mu.Lock()
	n, e = s.nodeByID(id)
	if e != nil {
		s.mu.Unlock()
		return 0, e
	}
	// A weak full-stream restart can invalidate ranges between ensureRange
	// and this read. Recheck while holding mu through the local read so a
	// restart cannot overwrite bytes whose previous range we just accepted.
	if !n.Complete {
		covered, err := s.hasRange(id, offset, offset+count)
		if err != nil || !covered {
			s.mu.Unlock()
			if err != nil {
				return 0, err
			}
			goto retry
		}
	}
	// Generation zero has never contained a local content edit. Every journal
	// insertion increments it in the same transaction; restoring a remote base
	// resets it only while deleting that journal. Avoid one SQLite query per NFS
	// read for these clean remote files, including partially downloaded ranges.
	var chunks []writeChunk
	if n.Generation != 0 {
		chunks, e = s.chunks(id, n.Generation, offset, offset+count)
	}
	defer s.mu.Unlock()
	if e != nil {
		return 0, e
	}
	clear(buf[:count])
	base, e := os.Open(s.content(id))
	if e == nil {
		_, e = base.ReadAt(buf[:count], offset)
		base.Close()
		if e != nil && e != io.EOF {
			return 0, e
		}
	} else if !errors.Is(e, os.ErrNotExist) {
		return 0, e
	}
	for _, c := range chunks {
		if c.offset < 0 {
			if c.length < offset+count {
				clear(buf[max(0, c.length-offset):count])
			}
			continue
		}
		lo, hi := max(offset, c.offset), min(offset+count, c.offset+c.length)
		if lo < hi {
			copy(buf[lo-offset:hi-offset], c.data[lo-c.offset:hi-c.offset])
		}
	}
	// Access times only choose clean cache victims. Keep reads local and merge
	// these advisory updates; file contents and namespace mutations still commit
	// their FULL transaction before acknowledgement.
	s.recordAccess(id, time.Now())
	if count < int64(len(buf)) {
		return int(count), io.EOF
	}
	return int(count), nil
}
func (s *Store) hasRange(id, lo, hi int64) (bool, error) {
	rows, e := s.db.Query(`SELECT start,end FROM ranges WHERE node=? AND end>? AND start<? ORDER BY start`, id, lo, hi)
	if e != nil {
		return false, e
	}
	defer rows.Close()
	position := lo
	for rows.Next() {
		var a, b int64
		if e = rows.Scan(&a, &b); e != nil {
			return false, e
		}
		if a > position {
			return false, nil
		}
		position = max(position, b)
		if position >= hi {
			return true, nil
		}
	}
	return position >= hi, rows.Err()
}
func (s *Store) addRange(tx *sql.Tx, id, lo, hi int64) error {
	rows, e := tx.Query(`SELECT start,end FROM ranges WHERE node=? AND end>=? AND start<=?`, id, lo, hi)
	if e != nil {
		return e
	}
	var starts []int64
	for rows.Next() {
		var a, b int64
		if e = rows.Scan(&a, &b); e != nil {
			rows.Close()
			return e
		}
		starts = append(starts, a)
		lo = min(lo, a)
		hi = max(hi, b)
	}
	rows.Close()
	for _, a := range starts {
		if _, e = tx.Exec(`DELETE FROM ranges WHERE node=? AND start=?`, id, a); e != nil {
			return e
		}
	}
	_, e = tx.Exec(`INSERT INTO ranges(node,start,end) VALUES(?,?,?)`, id, lo, hi)
	return e
}
func (s *Store) remoteBackend() (remote.Backend, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.blocked.Load() {
		return nil, ErrIdentity
	}
	if !s.online.Load() || s.backend == nil {
		return nil, ErrNeedsNetwork
	}
	return s.backend, nil
}
func (s *Store) remoteFailure(e error) {
	if e == nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if errors.Is(e, remote.ErrIdentityChanged) {
		s.identityEpoch++
		s.runtimeIdentityBlocked = true
		s.blocked.Store(true)
		s.paused.Store(true)
		s.online.Store(false)
		s.lastError = ErrIdentity.Error()
		// One SQLite statement atomically persists both replay barriers. Keep
		// snapshots/ops untouched, including an ambiguous in-flight result.
		statement := `INSERT INTO meta(key,value) VALUES('identity_blocked','1'),('paused','1') ON CONFLICT(key) DO UPDATE SET value=excluded.value`
		var arguments []any
		if identity, ok := s.backend.(interface{ IdentityFingerprint() string }); ok && identity.IdentityFingerprint() != "" {
			statement = `INSERT INTO meta(key,value) VALUES('identity_blocked','1'),('paused','1'),('ssh_identity',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value`
			arguments = []any{identity.IdentityFingerprint()}
		}
		if _, err := s.db.Exec(statement, arguments...); err != nil {
			s.lastError += "; 无法保存暂停状态: " + err.Error()
		}
		return
	}
	if s.blocked.Load() {
		return
	}
	s.lastError = e.Error()
	if !errors.Is(e, remote.ErrNotFound) && !errors.Is(e, remote.ErrConflict) && !errors.Is(e, syscall.ENOSPC) {
		s.online.Store(false)
	}
}
func (s *Store) ensureRange(id, offset, length int64) error {
	if offset < 0 || length < 0 || offset > 1<<60 || length > 1<<60-offset {
		return syscall.EINVAL
	}
	s.mu.Lock()
	n, err := s.nodeByID(id)
	covered := false
	if err == nil {
		covered = n.Complete || offset >= n.Size
		if !covered {
			covered, err = s.hasRange(id, offset, min(n.Size, offset+length))
		}
	}
	s.mu.Unlock()
	if err != nil || covered {
		return err
	}
	if active, err := s.ensureReadAhead(n, offset, length); active {
		return err
	}
	const segment = int64(16 << 20)
	if !strong(n.Base) && n.Size > segment && offset == 0 && length >= n.Size {
		// Writable opens and full-file reads already need every byte. Start the
		// coherent stream immediately instead of fetching then revalidating it.
		return s.ensureContinuous(id, false)
	}
	end := min(n.Size, offset+length)
	for position := offset; position < end; {
		finish := min(end, (position/segment+1)*segment)
		if err = s.ensureSegment(id, position, finish-position); err != nil {
			return err
		}
		position = finish
	}
	// Separate weak range requests do not prove one complete file. Once they
	// cover the file, replace them with bytes from one continuous remote read.
	s.mu.Lock()
	n, err = s.nodeByID(id)
	covered = false
	if err == nil && !n.Complete && !strong(n.Base) {
		covered, err = s.hasRange(id, 0, n.Size)
	}
	s.mu.Unlock()
	if err != nil {
		return err
	}
	if covered {
		return s.ensureContinuous(id, false)
	}
	return nil
}

var errPinStopped = errors.New("background pin no longer requested")

func (s *Store) pinContinue(id int64) error {
	if s.ctx.Err() != nil || s.paused.Load() || !s.online.Load() {
		return errPinStopped
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	n, err := s.nodeByID(id)
	if err != nil {
		return err
	}
	pinned, err := s.pinned(id)
	if err != nil {
		return err
	}
	if !pinned || n.Deleted {
		return errPinStopped
	}
	return nil
}

func (s *Store) pinFile(n *Node) error {
	if !strong(n.Base) {
		return s.ensureContinuous(n.ID, true)
	}
	const segment = int64(16 << 20)
	for position := int64(0); position < n.Size; position += segment {
		if err := s.pinContinue(n.ID); err != nil {
			return err
		}
		if err := s.ensureSegmentFor(n.ID, position, min(segment, n.Size-position), true); err != nil {
			return err
		}
	}
	return nil
}

func (s *Store) reserveDownload(size int64) (func(), error) {
	reserved := s.downloadReserved.Add(size)
	release := func() { s.downloadReserved.Add(-size) }
	if err := s.reserveSpace(reserved); err != nil {
		release()
		return nil, err
	}
	return release, nil
}

// A weak baseline cannot identify bytes from separate requests. Restart at
// zero using one remote stream, committing a readable prefix every 16 MiB.
// This avoids composing different GETs; it cannot promise server snapshots.
func (s *Store) ensureContinuous(id int64, pin bool) error {
	return s.ensureContinuousProgress(id, pin, nil)
}

func (s *Store) ensureContinuousProgress(id int64, pin bool, progressCommitted func(int64)) error {
	stream := s.nodeLock(-id)
	stream.Lock()
	defer stream.Unlock()
	if pin {
		if err := s.pinContinue(id); err != nil {
			return err
		}
	}
	s.mu.Lock()
	n, err := s.nodeByID(id)
	p, pathErr := s.pathOf(id)
	s.mu.Unlock()
	if err != nil {
		return err
	}
	if pathErr != nil {
		return pathErr
	}
	if n.Complete || n.Size == 0 {
		return nil
	}
	backend, err := s.remoteBackend()
	if err != nil {
		return err
	}
	const segment = int64(16 << 20)
	release, err := s.reserveDownload(min(segment, n.Size))
	if err != nil {
		return err
	}
	defer func() {
		if release != nil {
			release()
		}
	}()
	ctx, cancel := context.WithCancel(s.ctx)
	defer cancel()
	// Each segment has its own inactivity budget even though the remote stream
	// remains open. Store.Close also cancels this stream and waits for its pin.
	timer := time.AfterFunc(2*time.Minute, cancel)
	defer timer.Stop()
	before, err := backend.Stat(ctx, p)
	if err != nil {
		s.remoteFailure(err)
		return err
	}
	if !sameVersion(n.Base, before) {
		return remote.ErrConflict
	}
	reader, err := backend.Open(ctx, p, 0, n.Size)
	if err != nil {
		s.remoteFailure(err)
		return err
	}
	defer reader.Close()
	lock := s.nodeLock(id)
	lock.Lock()
	if pin {
		if err = s.pinContinue(id); err != nil {
			lock.Unlock()
			return err
		}
	}
	s.mu.Lock()
	current, err := s.nodeByID(id)
	if err == nil && (current.Deleted || current.Generation != n.Generation || !sameVersion(current.Base, n.Base)) {
		err = remote.ErrConflict
	}
	if err == nil {
		// Invalidate before overwriting any previously committed byte. Offline
		// covered reads return above, so restarting requires a new usable stream.
		tx, beginErr := s.db.Begin()
		err = beginErr
		if err == nil {
			_, err = tx.Exec(`DELETE FROM ranges WHERE node=?`, id)
			if err == nil {
				_, err = tx.Exec(`UPDATE nodes SET complete=0 WHERE id=?`, id)
			}
			if err == nil {
				err = tx.Commit()
			}
			_ = tx.Rollback()
		}
	}
	s.mu.Unlock()
	lock.Unlock()
	if err != nil {
		return err
	}
	progress := &downloadProgress{path: p, total: n.Size}
	s.downloads.Store(id, progress)
	defer s.downloads.Delete(id)
	file, err := os.OpenFile(s.content(id), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return err
	}
	defer file.Close()
	buffer := make([]byte, 256<<10)
	for position := int64(0); position < n.Size; {
		if pin {
			if err = s.pinContinue(id); err != nil {
				return err
			}
		}
		finish := min(n.Size, (position/segment+1)*segment)
		if position == 0 && progressCommitted != nil {
			// Interactive opens need a durable prefix before the entire 16 MiB
			// segment arrives. Continue on the same handle; every published prefix
			// still passes fsync, remote version check, and the SQLite commit.
			finish = min(finish, 1<<20)
		}
		if release == nil {
			release, err = s.reserveDownload(finish - position)
			if err != nil {
				return err
			}
		}
		timer.Reset(2 * time.Minute)
		lock.Lock()
		err = func() error {
			defer lock.Unlock()
			if pin {
				if err := s.pinContinue(id); err != nil {
					return err
				}
			}
			writer := io.NewOffsetWriter(file, position)
			counter := &progressReader{reader: io.LimitReader(reader, finish-position), store: s, download: progress}
			written, copyErr := io.CopyBuffer(writer, counter, buffer)
			if copyErr != nil {
				s.remoteFailure(copyErr)
				return copyErr
			}
			if written != finish-position {
				s.remoteFailure(io.ErrUnexpectedEOF)
				return io.ErrUnexpectedEOF
			}
			if finish == n.Size {
				if err := file.Truncate(n.Size); err != nil {
					return err
				}
			}
			if syncErr := file.Sync(); syncErr != nil {
				return syncErr
			}
			if syncErr := syncDirectory(path.Dir(s.content(id))); syncErr != nil {
				return syncErr
			}
			s.hit("after-download-fsync")
			var after remote.Version
			var statErr error
			if verifier, ok := reader.(remote.ReadVerifier); ok {
				after, statErr = verifier.CurrentVersion()
			} else {
				after, statErr = backend.Stat(ctx, p)
			}
			if statErr != nil {
				s.remoteFailure(statErr)
				return statErr
			}
			if !sameVersion(before, after) {
				return remote.ErrConflict
			}
			return s.commitDownload(n, position, finish, finish == n.Size)
		}()
		release()
		release = nil
		if err != nil {
			return err
		}
		if progressCommitted != nil {
			progressCommitted(finish)
		}
		position = finish
	}
	return nil
}

// Check durable availability before waiting for a network writer. A pin owns
// only the segment being filled, never the node lock for the entire file.
func (s *Store) ensureSegment(id, offset, length int64) error {
	return s.ensureSegmentFor(id, offset, length, false)
}

func (s *Store) ensureSegmentFor(id, offset, length int64, pin bool) error {
	s.mu.Lock()
	n, e := s.nodeByID(id)
	covered := false
	if e == nil {
		covered = n.Complete || offset >= n.Size
		if !covered {
			covered, e = s.hasRange(id, offset, min(n.Size, offset+length))
		}
	}
	s.mu.Unlock()
	if e != nil || covered {
		return e
	}
	if !strong(n.Base) {
		// Negative keys are reserved for continuous stream ownership. Missing
		// weak ranges wait for that stream; committed ranges bypass it above.
		stream := s.nodeLock(-id)
		stream.Lock()
		defer stream.Unlock()
	}
	lock := s.nodeLock(id)
	lock.Lock()
	defer lock.Unlock()
	if pin {
		if err := s.pinContinue(id); err != nil {
			return err
		}
	}
	return s.downloadSegment(id, offset, length)
}

// The caller owns the node lock for this segment.
func (s *Store) downloadSegment(id, offset, length int64) error {
	s.mu.Lock()
	n, e := s.nodeByID(id)
	if e != nil {
		s.mu.Unlock()
		return e
	}
	if n.Complete || n.Size == 0 {
		s.mu.Unlock()
		return nil
	}
	offset = max(0, offset)
	end := min(n.Size, offset+length)
	covered, e := s.hasRange(id, offset, end)
	p, e2 := s.pathOf(id)
	s.mu.Unlock()
	if e != nil {
		return e
	}
	if e2 != nil {
		return e2
	}
	if covered {
		return nil
	}
	backend, e := s.remoteBackend()
	if e != nil {
		return e
	}
	// Each sparse segment is streamed, fsynced, and then added to the durable map.
	const segment = int64(16 << 20)
	start := offset / segment * segment
	finish := min(n.Size, ((end+segment-1)/segment)*segment)
	release, e := s.reserveDownload(finish - start)
	if e != nil {
		return e
	}
	defer release()
	ctx, cancel := context.WithTimeout(s.ctx, 2*time.Minute)
	defer cancel()
	before := n.Base
	var reader io.ReadCloser
	versionBound := false
	if versioned, ok := backend.(remote.VersionedReader); ok {
		reader, e = versioned.OpenVersioned(ctx, p, start, finish-start, &n.Base)
		versionBound = e == nil
		if e != nil && !errors.Is(e, remote.ErrUnsupported) {
			s.remoteFailure(e)
			return e
		}
	}
	if !versionBound {
		before, e = backend.Stat(ctx, p)
		if e != nil {
			s.remoteFailure(e)
			return e
		}
		if !sameVersion(n.Base, before) {
			return remote.ErrConflict
		}
		reader, e = backend.Open(ctx, p, start, finish-start)
	}
	if e != nil {
		s.remoteFailure(e)
		return e
	}
	defer reader.Close()
	progress, e := s.downloadProgress(n, p)
	if e != nil {
		return e
	}
	s.downloads.Store(id, progress)
	defer s.downloads.Delete(id)
	file, e := os.OpenFile(s.content(id), os.O_CREATE|os.O_RDWR, 0600)
	if e != nil {
		return e
	}
	defer file.Close()
	writer := io.NewOffsetWriter(file, start)
	counter := &progressReader{reader: io.LimitReader(reader, finish-start), store: s, download: progress}
	written, e := io.CopyBuffer(writer, counter, make([]byte, 256<<10))
	if e != nil {
		s.remoteFailure(e)
		return e
	}
	if written != finish-start {
		s.remoteFailure(io.ErrUnexpectedEOF)
		return io.ErrUnexpectedEOF
	}
	// Refresh can shrink a file while leaving its old sparse content behind.
	// Remove the obsolete tail before fsync/hash, outside the metadata mutex.
	if finish == n.Size {
		if e = file.Truncate(n.Size); e != nil {
			return e
		}
	}
	if e = file.Sync(); e != nil {
		return e
	}
	if e = syncDirectory(path.Dir(s.content(id))); e != nil {
		return e
	}
	s.hit("after-download-fsync")
	if !versionBound {
		after, err := backend.Stat(ctx, p)
		if err != nil {
			s.remoteFailure(err)
			return err
		}
		if !sameVersion(before, after) {
			return remote.ErrConflict
		}
	}
	return s.commitDownload(n, start, finish, strong(n.Base) || start == 0 && finish == n.Size)
}

func (s *Store) downloadProgress(n *Node, p string) (*downloadProgress, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var committed int64
	if err := s.db.QueryRow(`SELECT coalesce(sum(end-start),0) FROM ranges WHERE node=?`, n.ID).Scan(&committed); err != nil {
		return nil, err
	}
	progress := &downloadProgress{path: p, total: n.Size}
	progress.bytes.Store(min(n.Size, committed))
	return progress, nil
}

func (s *Store) commitDownload(n *Node, start, finish int64, allowComplete bool) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	current, e := s.nodeByID(n.ID)
	if e != nil {
		return e
	}
	if current.Deleted || current.Generation != n.Generation || !sameVersion(current.Base, n.Base) {
		return remote.ErrConflict
	}
	tx, e := s.db.Begin()
	if e != nil {
		return e
	}
	defer tx.Rollback()
	if e = s.addRange(tx, n.ID, start, finish); e != nil {
		return e
	}
	// Covering the complete file establishes the hash used by weak-version servers.
	var low, high sql.NullInt64
	var segments int
	if e = tx.QueryRow(`SELECT min(start),max(end),count(*) FROM ranges WHERE node=?`, n.ID).Scan(&low, &high, &segments); e != nil {
		return e
	}
	complete := allowComplete && segments == 1 && low.Valid && low.Int64 == 0 && high.Int64 >= n.Size
	base := current.Base
	if complete && n.Size <= 1<<20 {
		if base.Hash, e = hashFile(s.content(n.ID)); e != nil {
			return e
		}
	}
	_, e = tx.Exec(`UPDATE nodes SET complete=?,base=?,accessed=? WHERE id=?`, complete, encode(base), time.Now().UnixNano(), n.ID)
	if e != nil {
		return e
	}
	s.hit("before-range-commit")
	if e = tx.Commit(); e != nil {
		return e
	}
	s.hit("after-range-commit")
	s.space.Store(false)
	return nil
}
func syncDirectory(p string) error {
	f, e := os.Open(p)
	if e != nil {
		return e
	}
	defer f.Close()
	return f.Sync()
}
func hashFile(p string) (string, error) {
	f, e := os.Open(p)
	if e != nil {
		return "", e
	}
	defer f.Close()
	h := sha256.New()
	_, e = io.CopyBuffer(h, f, make([]byte, 256<<10))
	if e != nil {
		return "", e
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}
func remoteHash(ctx context.Context, b remote.Backend, p string) (string, error) {
	f, e := b.Open(ctx, p, 0, -1)
	if e != nil {
		return "", e
	}
	defer f.Close()
	h := sha256.New()
	_, e = io.CopyBuffer(h, f, make([]byte, 256<<10))
	if e != nil {
		return "", e
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}
func strong(v remote.Version) bool {
	return v.ETag != "" && !strings.HasPrefix(strings.ToUpper(v.ETag), "W/")
}
func sameVersion(a, b remote.Version) bool {
	if a.Exists != b.Exists || a.IsDir != b.IsDir {
		return false
	}
	if !a.Exists {
		return true
	}
	if a.IsDir {
		return true
	}
	if strong(a) && strong(b) {
		return a.ETag == b.ETag
	}
	return a.Size == b.Size && a.ModTime == b.ModTime
}

type directoryView struct {
	nodes       map[int64]*Node
	children    map[string]*Node
	protected   map[int64]bool
	moveSources map[string]bool
}

// Called with mu held, before and after List. Include descendants so a stale
// parent listing cannot hide a newly acknowledged edit deeper in its subtree.
func (s *Store) directoryView(parent int64) (*directoryView, error) {
	v := &directoryView{nodes: map[int64]*Node{}, children: map[string]*Node{}, protected: map[int64]bool{}, moveSources: map[string]bool{}}
	rows, err := s.db.Query(`WITH RECURSIVE subtree(id) AS (SELECT ? UNION ALL SELECT n.id FROM nodes n JOIN subtree s ON n.parent=s.id) SELECT `+nodeCols+` FROM nodes WHERE id IN subtree ORDER BY id`, parent)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		n, err := scanNode(rows)
		if err != nil {
			rows.Close()
			return nil, err
		}
		v.nodes[n.ID] = n
		if n.Parent == parent {
			previous := v.children[n.Name]
			if previous == nil || previous.Deleted || !n.Deleted {
				v.children[n.Name] = n
			}
		}
	}
	err = rows.Err()
	rows.Close()
	if err != nil {
		return nil, err
	}
	rows, err = s.db.Query(`SELECT node,kind,path,state FROM ops WHERE state NOT IN ('done','cancelled','resolved')`)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var id int64
		var kind, source, state string
		if err = rows.Scan(&id, &kind, &source, &state); err != nil {
			rows.Close()
			return nil, err
		}
		v.protect(id)
		// A conflicted move may restore an independent remote source. Keep
		// protecting its current node while allowing that source to refresh.
		if kind == "move" && state != "conflict" {
			v.moveSources[source] = true
		}
	}
	err = rows.Err()
	rows.Close()
	if err != nil {
		return nil, err
	}
	for id, n := range v.nodes {
		if !n.Deleted && (n.Conflict || s.inuse[id] > 0) {
			v.protect(id)
		}
	}
	return v, nil
}

func (v *directoryView) protect(id int64) {
	for n := v.nodes[id]; n != nil && !v.protected[id]; n = v.nodes[id] {
		v.protected[id] = true
		id = n.Parent
	}
}

func sameLocalNode(a, b *Node) bool {
	return a != nil && b != nil && a.ID == b.ID && a.Parent == b.Parent && a.Name == b.Name &&
		a.Dir == b.Dir && a.Size == b.Size && a.Mtime == b.Mtime && a.Generation == b.Generation &&
		a.Deleted == b.Deleted && a.Conflict == b.Conflict && a.Base == b.Base
}

func (s *Store) refreshDirectory(p string) error {
	backend, e := s.remoteBackend()
	if e != nil {
		return e
	}
	s.mu.Lock()
	parentBefore, e := s.lookup(p)
	var before *directoryView
	if e == nil {
		if !parentBefore.Dir {
			e = syscall.ENOTDIR
		} else {
			before, e = s.directoryView(parentBefore.ID)
		}
	}
	s.mu.Unlock()
	if e != nil {
		return e
	}
	ctx, cancel := context.WithTimeout(s.ctx, 10*time.Second)
	defer cancel()
	entries, e := backend.List(ctx, p)
	if e != nil {
		s.remoteFailure(e)
		return e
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
	for _, entry := range entries {
		entryPath, e := clean(entry.Path)
		if e != nil {
			return e
		}
		entryParent := path.Dir(entryPath)
		if entryParent == "." {
			entryParent = ""
		}
		if entryParent != p {
			return fmt.Errorf("server returned entry outside listed directory")
		}
		name := path.Base(entryPath)
		if name == "." || name == "" {
			continue
		}
		seen[name] = true
		n := existing[name]
		// Offline moves have already removed the source name locally. A List
		// racing their remote replay must not recreate that name with a new ID.
		// Keep the before snapshot too: the move may finish while List is held.
		if before.moveSources[entryPath] || after.moveSources[entryPath] {
			continue
		}
		if prior := before.children[name]; prior != nil && !prior.Deleted && (n == nil || n.ID != prior.ID) {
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
			_, e = tx.Exec(`UPDATE nodes SET dir=?,size=?,mtime=?,complete=?,base=? WHERE id=?`, base.IsDir, base.Size, mtime, (n.Complete && !changed) || base.IsDir || base.Size == 0, encode(base), n.ID)
			if e == nil && changed {
				_, e = tx.Exec(`DELETE FROM ranges WHERE node=?`, n.ID)
			}
		}
		if e != nil {
			return e
		}
	}
	for name, n := range existing {
		if !seen[name] && !dirty[n.ID] && !n.Deleted {
			// Tombstone descendants as well: otherwise maintenance can refresh
			// an unreachable cached directory on every maintenance pass.
			_, e = tx.Exec(`WITH RECURSIVE subtree(id) AS (SELECT ? UNION ALL SELECT n.id FROM nodes n JOIN subtree s ON n.parent=s.id) UPDATE nodes SET deleted=1 WHERE id IN subtree`, n.ID)
			if e != nil {
				return e
			}
		}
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

func (s *Store) Pin(p string) error {
	p, e := clean(p)
	if e != nil {
		return e
	}
	if e = s.ensurePath(p); e != nil {
		return e
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	n, e := s.lookup(p)
	if e != nil {
		return e
	}
	_, e = s.db.Exec(`INSERT OR IGNORE INTO pins(node) VALUES(?)`, n.ID)
	s.signal()
	return e
}
func (s *Store) Unpin(p string) error {
	p, e := clean(p)
	if e != nil {
		return e
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	n, e := s.lookup(p)
	if e != nil {
		return e
	}
	_, e = s.db.Exec(`DELETE FROM pins WHERE node=?`, n.ID)
	return e
}
func (s *Store) pinned(id int64) (bool, error) {
	for id > 0 {
		var count int
		if e := s.db.QueryRow(`SELECT count(*) FROM pins WHERE node=?`, id).Scan(&count); e != nil {
			return false, e
		}
		if count > 0 {
			return true, nil
		}
		n, e := s.nodeByID(id)
		if e != nil {
			return false, e
		}
		id = n.Parent
	}
	return false, nil
}
func (s *Store) descendants(id int64) ([]*Node, error) {
	rows, e := s.db.Query(`WITH RECURSIVE subtree(id) AS(SELECT ? UNION ALL SELECT n.id FROM nodes n JOIN subtree s ON n.parent=s.id WHERE n.deleted=0) SELECT `+nodeCols+` FROM nodes WHERE id IN subtree AND deleted=0 ORDER BY id`, id)
	if e != nil {
		return nil, e
	}
	defer rows.Close()
	var out []*Node
	for rows.Next() {
		n, e := scanNode(rows)
		if e != nil {
			return nil, e
		}
		n.Accessed = max(n.Accessed, s.accesses[n.ID])
		out = append(out, n)
	}
	return out, rows.Err()
}
func (s *Store) protected(n *Node) (bool, error) {
	if n.Conflict || s.inuse[n.ID] > 0 {
		return true, nil
	}
	pin, e := s.pinned(n.ID)
	if e != nil || pin {
		return pin, e
	}
	var count int
	e = s.db.QueryRow(`SELECT count(*) FROM ops WHERE node=? AND state NOT IN ('done','cancelled','resolved')`, n.ID).Scan(&count)
	return count > 0, e
}
func (s *Store) Evict(p string) error {
	p, e := clean(p)
	if e != nil {
		return e
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	root, e := s.lookup(p)
	if e != nil {
		return e
	}
	nodes, e := s.descendants(root.ID)
	if e != nil {
		return e
	}
	for _, n := range nodes {
		if n.Dir {
			continue
		}
		protected, e := s.protected(n)
		if e != nil {
			return e
		}
		if protected {
			return errors.New("固定内容、待同步修改、冲突副本或正在使用的文件不能释放；请先处理相应状态")
		}
	}
	for _, n := range nodes {
		if !n.Dir {
			if e = s.evictNode(n); e != nil {
				return e
			}
		}
	}
	return nil
}
func (s *Store) evictNode(n *Node) error {
	// Metadata becomes incomplete before unlink: interruption can only leave
	// extra cache data, never a false claim that missing bytes are available.
	tx, e := s.db.Begin()
	if e != nil {
		return e
	}
	defer tx.Rollback()
	if _, e = tx.Exec(`UPDATE nodes SET complete=? WHERE id=?`, n.Size == 0, n.ID); e != nil {
		return e
	}
	if _, e = tx.Exec(`DELETE FROM ranges WHERE node=?`, n.ID); e != nil {
		return e
	}
	if e = tx.Commit(); e != nil {
		return e
	}
	e = os.Remove(s.content(n.ID))
	if errors.Is(e, os.ErrNotExist) {
		e = nil
	}
	return e
}
func (s *Store) reserveSpace(needed int64) error {
	_, free, e := s.Usage()
	if e != nil {
		return e
	}
	if int64(free) >= s.opts.MinFreeBytes+needed {
		return nil
	}
	s.mu.Lock()
	nodes, e := s.descendants(1)
	if e == nil {
		sort.Slice(nodes, func(i, j int) bool { return nodes[i].Accessed < nodes[j].Accessed })
		for _, n := range nodes {
			if n.Dir {
				continue
			}
			protected, err := s.protected(n)
			if err != nil {
				e = err
				break
			}
			if !protected {
				if err = s.evictNode(n); err != nil {
					e = err
					break
				}
				_, free, err = s.Usage()
				if err != nil {
					e = err
					break
				}
				if int64(free) >= s.opts.MinFreeBytes+needed {
					break
				}
			}
		}
	}
	s.mu.Unlock()
	if e != nil {
		return e
	}
	if int64(free) < s.opts.MinFreeBytes+needed {
		s.space.Store(true)
		s.mu.Lock()
		s.lastError = "本地空间不足，新增下载已暂停；固定和待同步内容已保留"
		s.mu.Unlock()
		return syscall.ENOSPC
	}
	return nil
}

func (s *Store) pinPass() {
	if !s.online.Load() || s.paused.Load() {
		return
	}
	s.mu.Lock()
	rows, e := s.db.Query(`SELECT node FROM pins`)
	if e != nil {
		s.mu.Unlock()
		return
	}
	var ids []int64
	for rows.Next() {
		var id int64
		if rows.Scan(&id) == nil {
			ids = append(ids, id)
		}
	}
	rows.Close()
	s.mu.Unlock()
	jobs := make(chan int64, s.opts.Transfers)
	var workers sync.WaitGroup
	for i := 0; i < s.opts.Transfers; i++ {
		workers.Add(1)
		go func() {
			defer workers.Done()
			for id := range jobs {
				if !s.online.Load() || s.paused.Load() || s.ctx.Err() != nil {
					continue
				}
				s.mu.Lock()
				n, err := s.nodeByID(id)
				pinned, pinErr := s.pinned(id)
				if err == nil && pinErr == nil && pinned && !n.Deleted {
					s.inuse[id]++
				}
				s.mu.Unlock()
				if err != nil || pinErr != nil || !pinned || n.Deleted {
					continue
				}
				err = s.pinFile(n)
				s.release(id)
				if err != nil && !errors.Is(err, errPinStopped) {
					s.remoteFailure(err)
				}
			}
		}()
	}
	defer func() { close(jobs); workers.Wait() }()
	visited := map[int64]bool{}
	for _, id := range ids {
		queue := []int64{id}
		for len(queue) > 0 && s.online.Load() && !s.paused.Load() {
			id := queue[0]
			queue = queue[1:]
			if visited[id] {
				continue
			}
			visited[id] = true
			s.mu.Lock()
			n, e := s.nodeByID(id)
			p, e2 := s.pathOf(id)
			s.mu.Unlock()
			if e != nil || e2 != nil || n.Deleted {
				continue
			}
			if n.Dir {
				if !n.Enumerated || time.Since(time.Unix(0, n.Refreshed)) > s.opts.DirectoryTTL {
					if e = s.refreshDirectory(p); e != nil {
						s.remoteFailure(e)
						return
					}
				}
				s.mu.Lock()
				rows, e := s.db.Query(`SELECT id FROM nodes WHERE parent=? AND deleted=0 ORDER BY id`, id)
				if e == nil {
					for rows.Next() {
						var child int64
						if rows.Scan(&child) == nil {
							queue = append(queue, child)
						}
					}
					rows.Close()
				}
				s.mu.Unlock()
			} else if !n.Complete {
				select {
				case jobs <- id:
				case <-s.ctx.Done():
					return
				}
			}
		}
	}
}
