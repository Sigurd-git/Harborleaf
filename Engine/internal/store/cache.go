package store

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

type writeChunk struct {
	offset, length, generation int64
	data                       []byte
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
	if s.ctx.Err() != nil {
		s.mu.Unlock()
		return 0, ErrNeedsNetwork
	}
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
	if s.ctx.Err() != nil {
		s.mu.Unlock()
		return 0, ErrNeedsNetwork
	}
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
	defer s.mu.Unlock()
	if err := s.readLocalLocked(n, buf[:count], offset); err != nil {
		return 0, err
	}
	s.recordAccess(id, time.Now())
	if count < int64(len(buf)) {
		return int(count), io.EOF
	}
	return int(count), nil
}

// Called with the namespace locked and a range whose bytes are locally known.
// The recovery exporter uses the same journal overlay without ensureRange,
// remote access, or access-time updates.
func (s *Store) readLocalLocked(n *Node, buf []byte, offset int64) error {
	id, count := n.ID, int64(len(buf))
	// Generation zero has never contained a local content edit. Every journal
	// insertion increments it in the same transaction; restoring a remote base
	// resets it only while deleting that journal. Avoid one SQLite query per NFS
	// read for these clean remote files, including partially downloaded ranges.
	clear(buf[:count])
	base, e := os.Open(s.content(id))
	if e == nil {
		_, e = base.ReadAt(buf[:count], offset)
		base.Close()
		if e != nil && e != io.EOF {
			return e
		}
	} else if !errors.Is(e, os.ErrNotExist) {
		return e
	}
	if n.Generation == 0 {
		return nil
	}
	// Read only the intersecting bytes of each journal row. Historical rows
	// may be larger than this caller's buffer or overlap many earlier edits.
	end := offset + count
	rows, err := s.db.Query(`SELECT offset,length,substr(data,max(0,?-offset)+1,min(offset+length,?)-max(offset,?))
		FROM chunks WHERE node=? AND generation<=? AND (offset<0 OR (offset<? AND offset+length>?)) ORDER BY seq`, offset, end, offset, id, n.Generation, end, offset)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var start, length int64
		var data []byte
		if err := rows.Scan(&start, &length, &data); err != nil {
			return err
		}
		if start < 0 {
			if length < end {
				clear(buf[max(0, length-offset):])
			}
		} else {
			copy(buf[max(0, start-offset):], data)
		}
	}
	return rows.Err()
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
	var throttle interface{ RetryDelay() time.Duration }
	if !errors.As(e, &throttle) && !errors.Is(e, remote.ErrNotFound) && !errors.Is(e, remote.ErrConflict) && !errors.Is(e, syscall.ENOSPC) {
		s.online.Store(false)
	}
}
func (s *Store) ensureRange(id, offset, length int64) error {
	if offset < 0 || length < 0 || offset > 1<<60 || length > 1<<60-offset {
		return syscall.EINVAL
	}
	s.mu.Lock()
	if s.ctx.Err() != nil {
		s.mu.Unlock()
		return ErrNeedsNetwork
	}
	n, err := s.nodeByID(id)
	covered := false
	if err == nil {
		covered = n.Complete || offset >= n.Size
		if !covered {
			covered, err = s.hasRange(id, offset, min(n.Size, offset+length))
		}
	}
	s.mu.Unlock()
	fullWeak := err == nil && !n.Complete && !strong(n.Base) && n.Size > largeReadSegment && offset == 0 && length >= n.Size
	if err != nil || covered && !fullWeak {
		return err
	}
	const segment = int64(16 << 20)
	if fullWeak {
		// Writable opens and full-file reads already need every byte. Start the
		// coherent stream immediately instead of fetching then revalidating it.
		return s.ensureContinuous(id, false)
	}
	if active, err := s.ensureReadAhead(n, offset, length); active {
		return err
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
	if covered && s.opts.ReadAheadBytes <= 0 {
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
	s.cancelReadAhead(id)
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
	if !sameDownloadVersion(n.Base, before) {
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
	if err == nil && !sameDownloadNode(current, n) {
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
	digest := sha256.New()
	var source io.Reader = reader
	// Small downloads acquire a fresh locally verified hash in commitDownload;
	// an advertised hash is not a trusted content baseline for that path.
	verifyHash := n.Size > 1<<20 && n.Base.Hash != ""
	if verifyHash {
		source = io.TeeReader(reader, digest)
	}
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
			counter := &progressReader{reader: io.LimitReader(source, finish-position), store: s, download: progress}
			written, copyErr := io.CopyBuffer(writer, counter, buffer)
			if copyErr != nil {
				s.remoteFailure(copyErr)
				return copyErr
			}
			if written != finish-position {
				s.remoteFailure(io.ErrUnexpectedEOF)
				return io.ErrUnexpectedEOF
			}
			if finish == n.Size && verifyHash && hex.EncodeToString(digest.Sum(nil)) != n.Base.Hash {
				return remote.ErrConflict
			}
			if finish == n.Size {
				if err := file.Truncate(n.Size); err != nil {
					return err
				}
			}
			if syncErr := file.Sync(); syncErr != nil {
				return syncErr
			}
			if syncErr := syncDirectory(filepath.Dir(s.content(id))); syncErr != nil {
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
			if !sameDownloadVersion(before, after) {
				return remote.ErrConflict
			}
			return s.commitDownload(n, position, finish, finish == n.Size, p)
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
	if e = syncDirectory(filepath.Dir(s.content(id))); e != nil {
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
	return s.commitDownload(n, start, finish, strong(n.Base) || start == 0 && finish == n.Size, p)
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

func (s *Store) commitDownload(n *Node, start, finish int64, allowComplete bool, expectedPath ...string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	current, e := s.nodeByID(n.ID)
	if e != nil {
		return e
	}
	if !sameDownloadNode(current, n) {
		return remote.ErrConflict
	}
	if len(expectedPath) != 0 {
		currentPath, err := s.pathOf(n.ID)
		if err != nil {
			return err
		}
		if currentPath != expectedPath[0] {
			return remote.ErrConflict
		}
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
	return remoteHashSized(ctx, b, p, -1)
}
func remoteHashSized(ctx context.Context, b remote.Backend, p string, size int64) (string, error) {
	f, e := b.Open(ctx, p, 0, -1)
	if e != nil {
		return "", e
	}
	defer f.Close()
	h := sha256.New()
	var r io.Reader = f
	if size >= 0 {
		r = io.LimitReader(f, size+1)
	}
	n, e := io.Copy(h, r)
	if e == nil && size >= 0 && n != size {
		return "", remote.ErrConflict
	}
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

type pinRule int

const (
	excludePin pinRule = -1
	inheritPin pinRule = 0
	keepPin    pinRule = 1
)

const nodePinRuleSQL = `SELECT CASE
	WHEN EXISTS(SELECT 1 FROM pin_exclusions WHERE node=?) THEN -1
	WHEN EXISTS(SELECT 1 FROM pins WHERE node=?) THEN 1
	ELSE 0 END`

// Rules belong to nodes. The nearest explicit rule controls inheritance.
func setPinRule(tx *sql.Tx, id int64, rule pinRule) error {
	if rule != keepPin {
		if _, err := tx.Exec(`DELETE FROM pins WHERE node=?`, id); err != nil {
			return err
		}
	}
	if rule != excludePin {
		if _, err := tx.Exec(`DELETE FROM pin_exclusions WHERE node=?`, id); err != nil {
			return err
		}
	}
	switch rule {
	case keepPin:
		_, err := tx.Exec(`INSERT OR IGNORE INTO pins(node) VALUES(?)`, id)
		return err
	case excludePin:
		_, err := tx.Exec(`INSERT OR IGNORE INTO pin_exclusions(node) VALUES(?)`, id)
		return err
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
	if s.ignoreFinderFile(p, n.Dir) {
		return syscall.EROFS
	}
	if e = s.changePinRule(n.ID, keepPin); e != nil {
		return e
	}
	s.signal()
	return nil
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
	inherited, e := s.pinned(n.Parent)
	if e != nil {
		return e
	}
	if inherited {
		return s.changePinRule(n.ID, excludePin)
	}
	// A prior exclusion can outlive the ancestor's positive rule.
	_, e = s.db.Exec(`DELETE FROM pins WHERE node=?`, n.ID)
	return e
}

func (s *Store) changePinRule(id int64, rule pinRule) error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err = setPinRule(tx, id, rule); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) pinned(id int64) (bool, error) {
	for id > 0 {
		var rule pinRule
		if e := s.db.QueryRow(nodePinRuleSQL, id, id).Scan(&rule); e != nil {
			return false, e
		}
		if rule != inheritPin {
			return rule == keepPin, nil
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
	err := s.checkEvictable(n)
	if _, protected := err.(evictionBlock); protected {
		return true, nil
	}
	return false, err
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
		s.spaceRequest.Store(needed)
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
	rows, e := s.db.Query(`SELECT p.node FROM pins p JOIN nodes n ON n.id=p.node WHERE n.deleted=0`)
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
			if e != nil || n.Deleted {
				s.mu.Unlock()
				continue
			}
			if !n.Dir {
				s.mu.Unlock()
				if !n.Complete && !s.ignoreFinderFile(n.Name, false) {
					select {
					case jobs <- id:
					case <-s.ctx.Done():
						return
					}
				}
				continue
			}
			keep, e := s.pinned(id)
			if e != nil || !keep {
				s.mu.Unlock()
				continue
			}
			if !n.Enumerated || time.Since(time.Unix(0, n.Refreshed)) > s.opts.DirectoryTTL {
				p, e := s.pathOf(id)
				s.mu.Unlock()
				if e != nil {
					continue
				}
				if e = s.refreshDirectory(p); e != nil {
					s.remoteFailure(e)
					return
				}
				s.mu.Lock()
			}
			// A positive rule further inside an excluded tree is visited
			// separately, as one of the explicit starting points above.
			rows, e := s.db.Query(`SELECT id FROM nodes WHERE parent=? AND deleted=0
				AND NOT EXISTS(SELECT 1 FROM pin_exclusions WHERE node=nodes.id) ORDER BY id`, id)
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
		}
	}
}
