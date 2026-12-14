package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

const opCols = `id,node,kind,path,dest,base,generation,size,mtime,state,tries,error,available,hash,depends,bytes,reason_code`

var errIncompleteMoveConflict = errors.New("本地文件尚未完整下载，无法生成完整冲突副本")
var errPreservedMoveConflict = errors.New("移动结果无法确认，已保留远端状态和可用本地内容")

func missingRemoteEntry(err error) bool {
	return errors.Is(err, remote.ErrNotFound) || errors.Is(err, os.ErrNotExist)
}

func scanOp(row scanner) (*Operation, error) {
	o := &Operation{}
	var base string
	e := row.Scan(&o.ID, &o.Node, &o.Kind, &o.Path, &o.Dest, &base, &o.Generation, &o.Size, &o.Mtime, &o.State, &o.Tries, &o.Error, &o.Available, &o.Hash, &o.Depends, &o.Bytes, &o.ReasonCode)
	if e != nil {
		return nil, e
	}
	if e = json.Unmarshal([]byte(base), &o.Base); e != nil {
		return nil, e
	}
	return o, nil
}

// Start initializes the first remote baseline synchronously. Every subsequent
// startup is local and can succeed while the network is disconnected.
func (s *Store) Start(factory func(context.Context) (remote.Backend, error)) error {
	s.factory = factory
	if s.blocked.Load() {
		s.startLoop()
		return nil
	}
	s.prepareDatabaseSpace()
	// An existing local namespace is sufficient to start NFS. Dialing and
	// probing belong to the reconnect worker, including while sync is paused.
	if s.initialized.Load() {
		s.startLoop()
		return nil
	}
	ctx, cancel := context.WithTimeout(s.ctx, 12*time.Second)
	defer cancel()
	b, e := factory(ctx)
	if e == nil {
		s.mu.Lock()
		s.backend = b
		s.mu.Unlock()
		s.online.Store(true)
		if !s.initialized.Load() {
			e = s.refreshDirectory("")
		}
	}
	if e != nil {
		s.remoteFailure(e)
		if !s.initialized.Load() {
			return fmt.Errorf("首次连接需要联网取得目录基线: %w", e)
		}
	}
	s.startLoop()
	return nil
}
func (s *Store) startLoop() {
	// Register all long-lived workers before launching any of them. Close waits
	// for the pin worker too; maintenance never adds work to a draining group.
	s.wg.Add(3)
	go func() {
		defer s.wg.Done()
		ticker := time.NewTicker(2 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-s.ctx.Done():
				return
			case <-ticker.C:
			}
			if s.ctx.Err() != nil {
				return
			}
			s.pinPass()
		}
	}()
	go func() {
		defer s.wg.Done()
		ticker := time.NewTicker(2 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-s.ctx.Done():
				return
			case <-ticker.C:
			}
			if s.ctx.Err() != nil {
				return
			}
			s.refreshOne()
			s.trimCache()
		}
	}()
	go func() {
		defer s.wg.Done()
		ticker := time.NewTicker(200 * time.Millisecond)
		defer ticker.Stop()
		reconnect := time.Time{}
		delay := time.Second
		for {
			select {
			case <-s.ctx.Done():
				return
			case <-s.wake:
			case <-ticker.C:
			}
			if s.blocked.Load() {
				continue
			}
			if !s.online.Load() {
				if time.Now().Before(reconnect) {
					continue
				}
				ctx, cancel := context.WithTimeout(s.ctx, 10*time.Second)
				b, e := s.factory(ctx)
				if e == nil {
					var root remote.Version
					root, e = b.Stat(ctx, "")
					if e == nil && (!root.Exists || !root.IsDir) {
						e = remote.ErrNotFound
					}
				}
				cancel()
				if e != nil {
					if b != nil {
						b.Close()
					}
					s.remoteFailure(e)
					s.online.Store(false)
					reconnect = time.Now().Add(delay)
					delay = min(30*time.Second, delay*2)
					continue
				}
				s.mu.Lock()
				if s.blocked.Load() {
					s.mu.Unlock()
					_ = b.Close()
					continue
				}
				old := s.backend
				s.backend = b
				s.online.Store(true)
				s.lastError = ""
				s.mu.Unlock()
				if old != nil {
					old.Close()
				}
				delay = time.Second
			}
			if s.paused.Load() {
				continue
			}
			s.dispatch()
		}
	}()
}
func (s *Store) refreshOne() {
	s.mu.Lock()
	rows, e := s.db.Query(`SELECT id FROM nodes WHERE dir=1 AND enumerated=1 AND deleted=0 AND refreshed<? ORDER BY refreshed LIMIT 1`, time.Now().Add(-s.opts.DirectoryTTL).UnixNano())
	if e != nil {
		s.mu.Unlock()
		return
	}
	var id int64
	if rows.Next() {
		rows.Scan(&id)
	}
	rows.Close()
	p, e := s.pathOf(id)
	s.mu.Unlock()
	if id > 0 && e == nil {
		if e = s.refreshDirectory(p); e != nil {
			s.remoteFailure(e)
		}
	}
}
func overlappingPath(a, b string) bool {
	return a != "" && b != "" && (a == b || strings.HasPrefix(a, b+"/") || strings.HasPrefix(b, a+"/"))
}
func (s *Store) dispatch() {
	s.dispatchWithAdmission(foregroundUploadYieldEnabled)
}

func (s *Store) dispatchWithAdmission(yieldForForeground bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if reporter, ok := s.backend.(remote.AdmissionReporter); ok {
		feedback := reporter.AdmissionFeedback()
		if feedback.ThrottleEpoch != s.syncTuning.throttleEpoch {
			s.syncTuning.throttleEpoch = feedback.ThrottleEpoch
			s.syncBackoffLocked(max(time.Second, feedback.RetryAfter))
		}
		if feedback.RetryAfter > 0 {
			return
		}
	}
	slots := s.syncLimit(time.Now()) - len(s.active)
	if slots <= 0 || s.ctx.Err() != nil || s.blocked.Load() {
		return
	}
	type operationPaths struct{ source, destination string }
	occupied := make([]operationPaths, 0, s.opts.Transfers)
	if len(s.active) > 0 {
		arguments := make([]any, 0, len(s.active))
		for id := range s.active {
			arguments = append(arguments, id)
		}
		placeholders := strings.TrimSuffix(strings.Repeat("?,", len(arguments)), ",")
		rows, e := s.db.Query(`SELECT path,dest FROM ops WHERE id IN (`+placeholders+`)`, arguments...)
		if e != nil {
			s.lastError = e.Error()
			return
		}
		for rows.Next() {
			var paths operationPaths
			if e = rows.Scan(&paths.source, &paths.destination); e != nil {
				break
			}
			occupied = append(occupied, paths)
		}
		if e == nil {
			e = rows.Err()
		}
		rows.Close()
		if e != nil {
			s.lastError = e.Error()
			return
		}
	}
	// Apply dependency readiness and admission before the batch limit. Deferred
	// uploads must not hide verification or a blocked subtree's recovery work.
	now := time.Now()
	// This partial index contains only runnable states, ordered by eligibility
	// time and rowid. The previous state index plus ORDER BY rowid sorted every
	// pending operation each time one worker finished, making bulk sync quadratic.
	rows, e := s.db.Query(`SELECT `+opCols+` FROM ops INDEXED BY runnable_ops WHERE state IN ('queued','retry','verify') AND available<=? AND (?=0 OR kind<>'upload' OR state='verify') AND json_valid(depends) AND json_type(CASE WHEN json_valid(depends) THEN depends ELSE '[]' END) IN ('array','null') AND NOT EXISTS (SELECT 1 FROM json_each(CASE WHEN json_valid(ops.depends) AND json_type(ops.depends)='array' THEN ops.depends ELSE '[]' END) dependency LEFT JOIN ops predecessor ON predecessor.id=dependency.value WHERE predecessor.state IS NULL OR predecessor.state NOT IN ('done','cancelled','resolved')) ORDER BY available,rowid LIMIT 256`, now.UnixNano(), yieldForForeground && s.yieldNewUploads(now))
	if e != nil {
		s.lastError = e.Error()
		return
	}
	selected := make([]*Operation, 0, slots)
	for rows.Next() {
		o, scanError := scanOp(rows)
		if scanError != nil {
			e = scanError
			break
		}
		if s.active[o.ID] {
			continue
		}
		ready := true
		// Include this batch in the overlap check before any worker is launched.
		for _, paths := range occupied {
			if overlappingPath(paths.source, o.Path) || overlappingPath(paths.destination, o.Path) || overlappingPath(paths.source, o.Dest) || overlappingPath(paths.destination, o.Dest) {
				ready = false
				break
			}
		}
		if !ready {
			continue
		}
		selected = append(selected, o)
		occupied = append(occupied, operationPaths{o.Path, o.Dest})
		if len(selected) == slots {
			break
		}
	}
	if e == nil {
		e = rows.Err()
	}
	rows.Close()
	if e != nil {
		s.lastError = e.Error()
		return
	}
	if len(selected) == 0 {
		return
	}
	arguments := make([]any, 0, len(selected))
	for _, operation := range selected {
		arguments = append(arguments, operation.ID)
	}
	placeholders := strings.TrimSuffix(strings.Repeat("?,", len(arguments)), ",")
	tx, e := s.db.Begin()
	if e != nil {
		s.lastError = e.Error()
		return
	}
	defer tx.Rollback()
	result, e := tx.Exec(`UPDATE ops SET state='uploading',tries=tries+1 WHERE state IN ('queued','retry','verify') AND id IN (`+placeholders+`)`, arguments...)
	if e == nil {
		var changed int64
		changed, e = result.RowsAffected()
		if e == nil && changed != int64(len(selected)) {
			e = errors.New("dispatch candidates changed before commit")
		}
	}
	if e == nil {
		e = tx.Commit()
	}
	if e != nil {
		s.lastError = e.Error()
		return
	}
	for _, o := range selected {
		if o.Kind == "upload" && o.State != "verify" {
			// Only a durably admitted new upload advances fairness. An empty
			// queue, occupied slots or a failed commit cannot postpone its turn.
			s.uploadAdmission.lastDispatch = time.Now()
			break
		}
	}
	for _, o := range selected {
		s.active[o.ID] = true
		s.wg.Add(1)
		go func(o *Operation) {
			defer s.wg.Done()
			s.execute(o)
			s.mu.Lock()
			delete(s.active, o.ID)
			s.mu.Unlock()
			s.signal()
		}(o)
	}
}
func (s *Store) execute(o *Operation) {
	b, e := s.remoteBackend()
	if e != nil {
		// Another worker may take the connection offline after dispatch. An
		// ambiguous deletion must stay in verification across that failure.
		s.retry(o, e, o.State == "verify")
		return
	}
	ctx, cancel := context.WithTimeout(s.ctx, 30*time.Minute)
	defer cancel()
	ctx = remote.WithOperationID(ctx, o.ID)
	if o.State == "verify" {
		done, e := s.verifyResult(ctx, b, o)
		if errors.Is(e, remote.ErrConflict) || o.Kind == "move" && missingRemoteEntry(e) {
			s.conflict(ctx, b, o, e)
			return
		}
		if done {
			if e != nil {
				s.retry(o, e, true)
			}
			return
		}
		if e != nil {
			s.retry(o, e, true)
			return
		}
	}
	if o.Kind == "upload" {
		started := time.Now()
		if e = s.prepareSnapshot(o); e != nil {
			s.recordSyncStage("snapshot", started)
			s.retry(o, e, false)
			return
		}
		s.recordSyncStage("snapshot", started)
	}
	preflightStarted := time.Now()
	current, statErr := b.Stat(ctx, o.Path)
	if o.Kind == "delete" && missingRemoteEntry(statErr) {
		s.recordSyncStage("preflight", preflightStarted)
		if err := s.finishDelete(o); err != nil {
			s.retry(o, err, false)
		}
		return
	}
	if e = compareBaseline(ctx, b, o.Path, o.Base, current, statErr); e != nil {
		s.recordSyncStage("preflight", preflightStarted)
		if errors.Is(e, remote.ErrConflict) {
			s.conflict(ctx, b, o, e)
		} else {
			s.retry(o, e, false)
		}
		return
	}
	s.recordSyncStage("preflight", preflightStarted)
	s.hit("before-remote-mutation")
	switch o.Kind {
	case "upload":
		uploadStarted := time.Now()
		f, err := os.Open(s.snapshotFile(o.ID))
		if err != nil {
			s.retry(o, err, false)
			return
		}
		reader := &progressReader{reader: f, store: s, operationID: o.ID}
		defer s.uploads.Delete(o.ID)
		var v remote.Version
		if prepared, ok := b.(remote.PreflightUploader); ok {
			v, err = prepared.PutPreflighted(ctx, o.Path, reader, o.Size, &o.Base)
		} else {
			v, err = b.Put(ctx, o.Path, reader, o.Size, &o.Base)
		}
		f.Close()
		s.recordSyncStage("remoteUploadAndCommit", uploadStarted)
		s.hit("after-remote-mutation")
		if err != nil {
			if errors.Is(err, remote.ErrConflict) {
				s.conflict(ctx, b, o, err)
			} else {
				s.retry(o, err, true)
			}
			return
		}
		v.Hash = o.Hash
		commitStarted := time.Now()
		e = s.finishUpload(o, v)
		s.recordSyncStage("localCommit", commitStarted)
		if e == nil && o.Size <= 1<<20 {
			s.syncSucceeded(time.Since(uploadStarted))
		}
	case "mkdir":
		e = b.Mkdir(ctx, o.Path)
		s.hit("after-remote-mutation")
		if e == nil {
			var v remote.Version
			v, e = b.Stat(ctx, o.Path)
			if e == nil {
				e = s.finishMetadata(o, v)
			}
		}
	case "delete":
		// Rmdir is intentionally non-recursive. A remote addition cannot be lost.
		expected := o.Base
		if o.Base.IsDir {
			entries, err := b.List(ctx, o.Path)
			if err != nil {
				if missingRemoteEntry(err) {
					e = s.finishDelete(o)
				} else if errors.Is(err, remote.ErrConflict) {
					s.conflict(ctx, b, o, err)
					return
				} else {
					// Listing is read-only. A timeout or 5xx here is not an
					// ambiguous DELETE and must not enter mutation recovery.
					s.retry(o, err, false)
					return
				}
				break
			}
			if len(entries) > 0 {
				e = fmt.Errorf("服务器上的文件夹还包含内容: %w", remote.ErrConflict)
				break
			}
			expected, e = b.Stat(ctx, o.Path)
			if e != nil {
				if missingRemoteEntry(e) {
					e = s.finishDelete(o)
				} else {
					s.retry(o, e, false)
					return
				}
				break
			}
			if !expected.IsDir {
				e = remote.ErrConflict
				break
			}
		}
		if deleter, ok := b.(remote.DirectoryDeleter); ok && o.Base.IsDir {
			// Recovery must reuse the exact comparison version and operation ID.
			s.mu.Lock()
			_, e = s.db.Exec(`UPDATE ops SET base=? WHERE id=?`, encode(expected), o.ID)
			s.mu.Unlock()
			if e != nil {
				s.retry(o, e, false)
				return
			}
			o.Base = expected
			e = deleter.DeleteDirectory(ctx, o.Path, &o.Base, o.ID)
		} else {
			e = b.Delete(ctx, o.Path, &expected)
		}
		if errors.Is(e, remote.ErrDirectoryDeleteNotStarted) {
			s.retry(o, e, false)
			return
		}
		s.hit("after-remote-mutation")
		if e == nil || errors.Is(e, remote.ErrNotFound) {
			e = s.finishDelete(o)
		}
	case "move":
		_, err := b.Stat(ctx, o.Dest)
		if err == nil {
			e = remote.ErrConflict
		} else if !missingRemoteEntry(err) {
			e = err
		} else {
			e = b.Move(ctx, o.Path, o.Dest, &o.Base)
			s.hit("after-remote-mutation")
			if e == nil {
				var v remote.Version
				v, e = b.Stat(ctx, o.Dest)
				if e == nil {
					e = s.completeMove(ctx, b, o, v)
				}
			}
		}
	default:
		e = errors.New("unknown sync operation")
	}
	if e != nil {
		if errors.Is(e, remote.ErrConflict) || o.Kind == "move" && missingRemoteEntry(e) {
			s.conflict(ctx, b, o, e)
		} else {
			s.retry(o, e, true)
		}
	}
}
func (s *Store) checkBaseline(ctx context.Context, b remote.Backend, p string, base remote.Version) error {
	v, e := b.Stat(ctx, p)
	return compareBaseline(ctx, b, p, base, v, e)
}
func compareBaseline(ctx context.Context, b remote.Backend, p string, base, v remote.Version, e error) error {
	if missingRemoteEntry(e) {
		if base.Exists {
			return remote.ErrConflict
		}
		return nil
	}
	if e != nil {
		return e
	}
	if !base.Exists {
		return remote.ErrConflict
	}
	if !sameVersion(base, v) {
		return remote.ErrConflict
	}
	if !base.IsDir && (base.Size <= 1<<20 || base.Hash != "") && !(strong(base) && strong(v)) {
		if base.Hash == "" {
			return fmt.Errorf("缺少可靠基准哈希，已停止覆盖: %w", remote.ErrConflict)
		}
		hash, e := remoteHash(ctx, b, p)
		if e != nil {
			return e
		}
		if hash != base.Hash {
			return remote.ErrConflict
		}
	}
	return nil
}
func (s *Store) prepareSnapshot(o *Operation) error {
	lock := s.nodeLock(o.Node)
	lock.Lock()
	defer lock.Unlock()
	if o.Hash != "" {
		// A failed rebuild can leave a newer file beside an older committed
		// hash. Retried workers loaded from SQLite must not trust existence alone.
		if hash, e := hashFile(s.snapshotFile(o.ID)); e == nil && hash == o.Hash {
			return nil
		}
	}
	o.Hash = ""
	s.mu.Lock()
	n, e := s.nodeByID(o.Node)
	if e != nil {
		s.mu.Unlock()
		return e
	}
	if n.Deleted {
		s.mu.Unlock()
		return os.ErrNotExist
	}
	if !n.Complete {
		s.mu.Unlock()
		return ErrNeedsNetwork
	}
	// Snapshot generation is selected before dispatch; later edits remain in WAL.
	o.Size = n.Size
	o.Mtime = n.Mtime
	o.Generation = n.Generation
	s.mu.Unlock()
	f, e := baseSnapshot(s.content(o.Node), s.snapshotFile(o.ID))
	if e != nil {
		return e
	}
	defer f.Close()
	if e = s.applySnapshotJournal(f, o.Node, o.Generation); e != nil {
		return e
	}
	if e = f.Truncate(o.Size); e != nil {
		return e
	}
	if e = f.Sync(); e != nil {
		return e
	}
	if e = syncDirectory(filepath.Dir(s.snapshotFile(o.ID))); e != nil {
		return e
	}
	hash, e := hashFile(s.snapshotFile(o.ID))
	if e != nil {
		return e
	}
	prepared := *o
	prepared.Hash = hash
	if e = s.commitBackground(commitSnapshot, prepared, remote.Version{}); e != nil {
		// A durable file alone does not authorize Put: retry must commit its
		// metadata instead of taking the Hash/file shortcut above.
		o.Hash = ""
		return e
	}
	o.Hash = hash
	return nil
}
func (s *Store) finishUpload(o *Operation, v remote.Version) error {
	lock := s.nodeLock(o.Node)
	lock.Lock()
	defer lock.Unlock()
	// The uploaded immutable file replaces the base; newer journal records survive.
	if e := replaceFile(s.snapshotFile(o.ID), s.content(o.Node)); e != nil {
		if !errors.Is(e, os.ErrNotExist) {
			return e
		}
		hash, err := hashFile(s.content(o.Node))
		if err != nil || hash != o.Hash {
			return e
		}
	}
	if e := syncDirectory(filepath.Dir(s.content(o.Node))); e != nil {
		return e
	}
	s.hit("after-base-rename")
	return s.commitBackground(commitUpload, *o, v)
}
func (s *Store) completeMove(ctx context.Context, b remote.Backend, o *Operation, v remote.Version) error {
	if !o.Base.IsDir && o.Base.Size <= 1<<20 && o.Base.Hash != "" && !(strong(o.Base) && strong(v) && sameVersion(o.Base, v)) {
		// A destination Stat can observe an external edit after the move. Do not
		// attach the source hash to a new strong ETag without checking its bytes.
		if !v.Exists || v.IsDir || v.Size != o.Base.Size || v.Hash != "" && v.Hash != o.Base.Hash {
			return remote.ErrConflict
		}
		hash, e := remoteHash(ctx, b, o.Dest)
		if e != nil {
			return e
		}
		if hash != o.Base.Hash {
			return remote.ErrConflict
		}
		after, e := b.Stat(ctx, o.Dest)
		if e != nil {
			return e
		}
		if !sameVersion(v, after) || after.Hash != "" && after.Hash != hash {
			return remote.ErrConflict
		}
		v = after
		v.Hash = hash
	}
	return s.finishMetadata(o, v)
}

func (s *Store) finishMetadata(o *Operation, v remote.Version) error {
	if o.Kind == "move" && !o.Base.IsDir {
		// A successful rename preserves the source bytes even when the server
		// changes its ETag or timestamp. Stat does not carry our verified hash.
		if !v.Exists || v.IsDir || v.Size != o.Base.Size || v.Hash != "" && v.Hash != o.Base.Hash {
			return remote.ErrConflict
		}
		v.Hash = o.Base.Hash
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	tx, e := s.db.Begin()
	if e != nil {
		return e
	}
	defer tx.Rollback()
	if _, e = tx.Exec(`UPDATE nodes SET base=? WHERE id=?`, encode(v), o.Node); e != nil {
		return e
	}
	if _, e = tx.Exec(`UPDATE ops SET base=? WHERE node=? AND id<>? AND state IN ('queued','retry')`, encode(v), o.Node, o.ID); e != nil {
		return e
	}
	if o.Kind == "move" && !v.IsDir {
		// A replacement may use another local identity at the final path while
		// waiting on this move. Its next mutation compares the bytes just moved.
		if _, e = tx.Exec(`UPDATE ops SET base=? WHERE state IN ('queued','retry') AND path=? AND instr(depends,?)>0`, encode(v), o.Dest, o.ID); e != nil {
			return e
		}
		if _, e = tx.Exec(`UPDATE nodes SET base=? WHERE id IN (SELECT node FROM ops WHERE state IN ('queued','retry') AND path=? AND instr(depends,?)>0) AND dir=0`, encode(v), o.Dest, o.ID); e != nil {
			return e
		}
	}
	if _, e = tx.Exec(`UPDATE ops SET state='done',error='' WHERE id=?`, o.ID); e != nil {
		return e
	}
	return tx.Commit()
}
func (s *Store) finishDelete(o *Operation) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, e := s.db.Exec(`UPDATE ops SET state='done',error='' WHERE id=?`, o.ID)
	return e
}
func (s *Store) retry(o *Operation, e error, verify bool) {
	if e == nil {
		return
	}
	var throttled interface{ RetryDelay() time.Duration }
	if errors.As(e, &throttled) {
		s.syncBackoff(throttled.RetryDelay())
	} else if errors.Is(e, remote.ErrOffline) {
		s.syncBackoff(time.Second)
	}
	// Missing local snapshot bytes do not imply the server is unreachable.
	if !errors.Is(e, ErrNeedsNetwork) {
		s.remoteFailure(e)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	state := "retry"
	if verify {
		state = "verify"
	}
	delay := min(30, time.Duration(1<<min(o.Tries, 5))) * time.Second
	if throttled != nil {
		delay = max(delay, throttled.RetryDelay())
	}
	_, err := s.db.Exec(`UPDATE ops SET state=?,error=?,reason_code=?,available=? WHERE id=?`, state, e.Error(), remote.DiagnosticCode(e), time.Now().Add(delay).UnixNano(), o.ID)
	if err != nil {
		s.lastError = err.Error()
	}
}

func (s *Store) verifyResult(ctx context.Context, b remote.Backend, o *Operation) (bool, error) {
	if o.Kind == "delete" {
		s.mu.Lock()
		var permanent bool
		err := s.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM permanent_delete_ops WHERE sync_id=?)`, o.ID).Scan(&permanent)
		s.mu.Unlock()
		if err != nil {
			return false, err
		}
		if permanent {
			// The response (or completion commit) may have been lost. A surviving
			// name may be a replacement, even with indistinguishable metadata.
			// Never replay a destructive mutation at that name on this ambiguity.
			_, err = b.Stat(ctx, o.Path)
			if err == nil {
				return false, fmt.Errorf("无法确认先前的删除结果，服务器上的项目已保留: %w", remote.ErrConflict)
			}
			if !missingRemoteEntry(err) {
				return false, err
			}
			if o.Base.IsDir {
				if _, ok := b.(remote.DirectoryDeleter); ok {
					// An interrupted WebDAV isolation MOVE may leave a protected
					// collection. Preserve it for conflict handling; calling the
					// deleter again could also claim a newly recreated source.
					protected := path.Join(path.Dir(o.Path), ".harborleaf-delete-"+o.ID)
					_, err = b.Stat(ctx, protected)
					if err == nil {
						return false, remote.ErrConflict
					}
					if !missingRemoteEntry(err) {
						return false, err
					}
				}
			}
			return true, s.finishDelete(o)
		}
	}
	if o.Kind == "delete" && o.Base.IsDir {
		if deleter, ok := b.(remote.DirectoryDeleter); ok {
			if e := deleter.DeleteDirectory(ctx, o.Path, &o.Base, o.ID); e != nil {
				return false, e
			}
			return true, s.finishDelete(o)
		}
	}
	p := o.Path
	if o.Kind == "move" {
		p = o.Dest
	}
	v, e := b.Stat(ctx, p)
	if o.Kind == "delete" && missingRemoteEntry(e) {
		return true, s.finishDelete(o)
	}
	if missingRemoteEntry(e) {
		if o.Kind == "move" {
			_, sourceError := b.Stat(ctx, o.Path)
			if missingRemoteEntry(sourceError) {
				return false, fmt.Errorf("移动源和目标均已不存在，无法确认旧移动结果: %w", remote.ErrConflict)
			}
			if sourceError != nil {
				return false, sourceError
			}
		}
		return false, nil
	}
	if e != nil {
		return false, e
	}
	switch o.Kind {
	case "upload":
		if o.Hash != "" && v.Size == o.Size && !v.IsDir {
			hash, e := remoteHash(ctx, b, p)
			if e != nil {
				return false, e
			}
			if hash == o.Hash {
				v.Hash = o.Hash
				return true, s.finishUpload(o, v)
			}
		}
	case "mkdir":
		if v.IsDir {
			return true, s.finishMetadata(o, v)
		}
	case "move":
		_, sourceError := b.Stat(ctx, o.Path)
		if missingRemoteEntry(sourceError) {
			if sameVersion(o.Base, v) && (v.IsDir || strong(o.Base) && strong(v) || o.Base.Hash == "") {
				return true, s.finishMetadata(o, v)
			}
			if !v.IsDir && o.Base.Hash != "" {
				hash, e := remoteHash(ctx, b, p)
				if e != nil {
					return false, e
				}
				if hash == o.Base.Hash {
					v.Hash = hash
					return true, s.finishMetadata(o, v)
				}
			}
		}
	}
	return false, nil
}

func (s *Store) Pause(paused bool) error {
	s.mu.Lock()
	if !paused && s.blocked.Load() {
		s.mu.Unlock()
		return s.resumeOriginalIdentity()
	}
	defer s.mu.Unlock()
	value := "0"
	if paused {
		s.identityEpoch++ // A newer pause must win over an in-flight resume probe.
		value = "1"
	}
	_, e := s.db.Exec(`UPDATE meta SET value=? WHERE key='paused'`, value)
	if e == nil {
		s.paused.Store(paused)
		s.signal()
	}
	return e
}
func (s *Store) Retry() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, e := s.db.Exec(`UPDATE ops SET available=0 WHERE state IN ('queued','retry','verify')`)
	if e == nil {
		// Expire even if the queue is empty or every slot stays occupied.
		s.uploadAdmission.bypassUntil = time.Now().Add(uploadRetryBypass)
	}
	s.signal()
	return e
}
func (s *Store) Sync(p string) error {
	if e := s.Retry(); e != nil {
		return e
	}
	if s.online.Load() {
		p, e := clean(p)
		if e != nil {
			return e
		}
		s.mu.Lock()
		n, e := s.lookup(p)
		s.mu.Unlock()
		if e != nil {
			return e
		}
		if n.Dir {
			return s.refreshDirectory(p)
		}
	}
	return nil
}

func conflictName(p, id string) string {
	ext := path.Ext(p)
	name := strings.TrimSuffix(path.Base(p), ext)
	return path.Join(path.Dir(p), name+" (Harborleaf 冲突 "+id[:12]+")"+ext)
}
func (s *Store) conflict(ctx context.Context, b remote.Backend, o *Operation, cause error) {
	// Active trash receipts and their complete cached bytes must remain bound
	// to the same nodes. Generic conflict preservation may replace that node
	// or relocate its subtree, invalidating a durable recovery receipt.
	s.mu.Lock()
	var trashReferences int
	trashErr := s.db.QueryRow(`SELECT count(*) FROM trash_members m JOIN trash t ON t.id=m.trash_id WHERE m.node=? AND t.state='trashed'`, o.Node).Scan(&trashReferences)
	if trashErr == nil && trashReferences > 0 {
		message := "回收内容及恢复记录已保留；远端发生冲突，该同步操作已暂停: " + cause.Error()
		_, trashErr = s.db.Exec(`UPDATE ops SET state='conflict',error=? WHERE id=?`, message, o.ID)
		if trashErr == nil {
			s.lastError = message
		}
	}
	s.mu.Unlock()
	if trashErr != nil {
		s.retry(o, trashErr, true)
		return
	}
	if trashReferences > 0 {
		return
	}
	if o.Kind == "upload" {
		if e := s.saveUploadConflict(ctx, b, o); e != nil {
			s.retry(o, e, true)
			return
		}
	}
	if o.Kind == "move" {
		if e := s.saveMoveConflict(ctx, b, o); e != nil {
			if errors.Is(e, errPreservedMoveConflict) {
				// The node preservation, explanation and conflict state committed
				// together. Do not reopen it if a user already resolved it.
				s.mu.Lock()
				s.lastError = e.Error()
				s.mu.Unlock()
				return
			}
			s.retry(o, e, true)
			return
		}
	}
	if o.Kind == "mkdir" {
		if e := s.saveNamespaceConflict(ctx, b, o); e != nil {
			s.retry(o, e, true)
			return
		}
	}
	if o.Kind == "delete" {
		if e := s.restoreDeleteConflict(ctx, b, o); e != nil {
			s.retry(o, e, true)
			return
		}
	}
	s.mu.Lock()
	s.lastError = "发现同步冲突，远端内容和本地修改已保留"
	_, e := s.db.Exec(`UPDATE ops SET state='conflict',error=? WHERE id=?`, cause.Error(), o.ID)
	if e != nil {
		s.lastError = e.Error()
	}
	s.mu.Unlock()
}
func (s *Store) restoreDeleteConflict(ctx context.Context, b remote.Backend, o *Operation) error {
	v, e := observedVersion(ctx, b, o.Path)
	if errors.Is(e, remote.ErrNotFound) {
		return nil
	}
	if e != nil {
		return e
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	n, e := s.nodeByID(o.Node)
	if e != nil {
		return e
	}
	tx, e := s.db.Begin()
	if e != nil {
		return e
	}
	defer tx.Rollback()
	// Restore remote contents on a fresh identity. The unlinked node may
	// still have open handles and journaled bytes; neither may be repurposed
	// as the remote file or mixed into its new version.
	var liveID int64
	e = tx.QueryRow(`SELECT id FROM nodes WHERE parent=? AND name=? AND deleted=0`, n.Parent, n.Name).Scan(&liveID)
	if errors.Is(e, sql.ErrNoRows) {
		res, err := tx.Exec(`INSERT INTO nodes(parent,name,dir,size,mtime,complete,base) VALUES(?,?,?,?,?,?,?)`, n.Parent, n.Name, v.IsDir, v.Size, v.ModTime, v.IsDir || v.Size == 0, encode(v))
		if err != nil {
			return err
		}
		liveID, e = res.LastInsertId()
		if e != nil {
			return e
		}
		if _, e = tx.Exec(`UPDATE ops SET node=? WHERE id=?`, liveID, o.ID); e != nil {
			return e
		}
	} else if e != nil {
		return e
	} else {
		// A later local recreation owns the name. Its create-only baseline
		// will preserve it independently on encountering the external file.
		if _, e = tx.Exec(`UPDATE nodes SET base=? WHERE id=?`, encode(v), n.ID); e != nil {
			return e
		}
	}
	if _, e = tx.Exec(`UPDATE ops SET state='conflict' WHERE id=?`, o.ID); e != nil {
		return e
	}
	return tx.Commit()
}
func (s *Store) saveUploadConflict(ctx context.Context, b remote.Backend, o *Operation) error {
	// Capture the latest local generation, including edits made during the upload.
	copyPath := conflictName(o.Path, o.ID)
	s.mu.Lock()
	existingNode, existing := s.lookup(copyPath)
	s.mu.Unlock()
	if existing == nil {
		if existingNode.Conflict {
			return nil
		}
		return errors.New("确定的冲突路径已被其它本地内容占用，已停止覆盖")
	}
	s.mu.Lock()
	n, e := s.nodeByID(o.Node)
	s.mu.Unlock()
	if e != nil {
		return e
	}
	if n.Deleted {
		return nil
	}
	latest := *o
	latest.ID = o.ID + "-conflict"
	latest.Hash = ""
	if e = s.prepareSnapshot(&latest); e != nil {
		return e
	}
	defer os.Remove(s.snapshotFile(latest.ID))
	remoteVersion, remoteError := observedVersion(ctx, b, o.Path)
	if remoteError != nil && !missingRemoteEntry(remoteError) {
		return remoteError
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	parentPath := path.Dir(copyPath)
	if parentPath == "." {
		parentPath = ""
	}
	parent, e := s.lookup(parentPath)
	if e != nil {
		return e
	}
	if existingNode, e = s.lookup(copyPath); e == nil {
		if existingNode.Conflict {
			return nil
		}
		return errors.New("确定的冲突路径已被其它本地内容占用，已停止覆盖")
	}
	current, e := s.nodeByID(o.Node)
	if e != nil {
		return e
	}
	if current.Generation != latest.Generation {
		return errors.New("保存冲突期间本地内容已更新，请重试")
	}
	tx, e := s.db.Begin()
	if e != nil {
		return e
	}
	defer tx.Rollback()
	res, e := tx.Exec(`INSERT INTO nodes(parent,name,dir,size,mtime,complete,conflict,generation) VALUES(?,?,0,?,?,1,1,1)`, parent.ID, path.Base(copyPath), latest.Size, latest.Mtime)
	if e != nil {
		return e
	}
	id, e := res.LastInsertId()
	if e != nil {
		return e
	}
	// Put the preserved bytes in the same durable WAL transaction as their
	// node. A pre-commit content rename could leave a reused node ID pointing
	// at orphaned bytes after a process crash.
	if e = journalSnapshot(tx, id, 1, s.snapshotFile(latest.ID), latest.Size); e != nil {
		return e
	}
	_, e = tx.Exec(`UPDATE ops SET state='cancelled' WHERE node=? AND id<>? AND state IN ('queued','retry')`, o.Node, o.ID)
	if e != nil {
		return e
	}
	if missingRemoteEntry(remoteError) {
		_, e = tx.Exec(`UPDATE nodes SET parent=?,name=?,deleted=1,complete=0 WHERE id=?`, parent.ID, path.Base(o.Path), o.Node)
	} else {
		// A queued move may already have moved this identity locally. The move
		// was cancelled above; restore the remote version at its actual path.
		_, e = tx.Exec(`UPDATE nodes SET parent=?,name=?,dir=?,base=?,size=?,mtime=?,complete=?,enumerated=0,generation=0 WHERE id=?`, parent.ID, path.Base(o.Path), remoteVersion.IsDir, encode(remoteVersion), remoteVersion.Size, remoteVersion.ModTime, remoteVersion.IsDir || remoteVersion.Size == 0, o.Node)
	}
	if e != nil {
		return e
	}
	_, e = tx.Exec(`DELETE FROM chunks WHERE node=?`, o.Node)
	if e != nil {
		return e
	}
	_, e = tx.Exec(`DELETE FROM ranges WHERE node=?`, o.Node)
	if e != nil {
		return e
	}
	copyNode := &Node{ID: id, Parent: parent.ID, Name: path.Base(copyPath), Size: latest.Size, Mtime: latest.Mtime, Generation: 1, Complete: true, Conflict: true}
	if e = s.enqueue(tx, copyNode, "upload", copyPath, "", remote.Version{}, 0); e != nil {
		return e
	}
	if _, e = tx.Exec(`UPDATE ops SET state='conflict' WHERE id=?`, o.ID); e != nil {
		return e
	}
	s.hit("before-upload-conflict-commit")
	if e = tx.Commit(); e != nil {
		return e
	}
	s.hit("after-upload-conflict-commit")
	s.signal()
	return nil
}
func (s *Store) saveMoveConflict(ctx context.Context, b remote.Backend, o *Operation) error {
	if !o.Base.IsDir {
		s.mu.Lock()
		n, err := s.nodeByID(o.Node)
		s.mu.Unlock()
		if err != nil {
			return err
		}
		if n.Deleted {
			// Historical move/delete chains may retain complete bytes on an
			// unlinked identity. It has no pathOf, but can still be preserved.
			if err := s.restoreRemotePath(ctx, b, o.Path); err != nil {
				return err
			}
			return s.saveUnavailableMoveConflict(ctx, b, o)
		}
	}
	// Redirect an intact source instead of snapshotting a possibly sparse file.
	// An occupied destination is never used to download the source's bytes.
	if e := s.checkBaseline(ctx, b, o.Path, o.Base); e != nil {
		if !errors.Is(e, remote.ErrConflict) {
			return e
		}
		// A changed source remains remote-owned. Expose it even when the old
		// local bytes are incomplete and cannot be preserved by a snapshot.
		if err := s.restoreRemotePath(ctx, b, o.Path); err != nil {
			return err
		}
		if o.Base.IsDir {
			return e
		}
		s.mu.Lock()
		n, err := s.nodeByID(o.Node)
		s.mu.Unlock()
		if err != nil {
			return err
		}
		if !n.Complete || n.Deleted {
			return s.saveUnavailableMoveConflict(ctx, b, o)
		}
		copyOp := *o
		copyOp.Path = o.Dest
		return s.saveUploadConflict(ctx, b, &copyOp)
	}
	return s.saveNamespaceConflict(ctx, b, o)
}

// A stale source cannot fill holes in the old local version. Preserve committed
// ranges/journal on the same identity without promoting an incomplete file.
// Complete unlinked files can be uploaded independently; partial files cannot.
// The remote destination gets an independent identity.
// The returned sentinel means preservation committed, not a retryable failure.
func (s *Store) saveUnavailableMoveConflict(ctx context.Context, b remote.Backend, o *Operation) error {
	v, err := observedVersion(ctx, b, o.Dest)
	if err != nil && !missingRemoteEntry(err) {
		return err
	}
	if missingRemoteEntry(err) {
		v = remote.Version{}
	}
	lock := s.nodeLock(o.Node)
	lock.Lock()
	defer lock.Unlock()
	s.mu.Lock()
	defer s.mu.Unlock()
	n, err := s.nodeByID(o.Node)
	if err != nil {
		return err
	}
	if n.Dir || n.Complete && !n.Deleted {
		return errors.New("保存冲突期间本地状态已更新，请重试")
	}
	copyPath := conflictName(o.Dest, o.ID)
	parentPath := path.Dir(copyPath)
	if parentPath == "." {
		parentPath = ""
	}
	parent, err := s.lookup(parentPath)
	if err != nil {
		return err
	}
	var preserved bool
	if err = s.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM ranges WHERE node=? AND end>start) OR EXISTS(SELECT 1 FROM chunks WHERE node=?)`, n.ID, n.ID).Scan(&preserved); err != nil {
		return err
	}
	preserved = preserved || n.Complete
	if preserved {
		if existing, err := s.lookup(copyPath); err == nil && existing.ID != n.ID {
			return errors.New("确定的冲突路径已被其它本地内容占用，已停止覆盖")
		} else if err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
	}
	message := fmt.Errorf("%w；%v；没有已提交的本地片段，未创建空副本；可采用远端解除后续任务阻塞", errPreservedMoveConflict, errIncompleteMoveConflict)
	if n.Complete {
		message = fmt.Errorf("%w；完整本地内容已保留在 %q 并独立排队同步；可采用远端解除后续任务阻塞", errPreservedMoveConflict, copyPath)
	} else if preserved {
		message = fmt.Errorf("%w；%v；已缓存片段和本地修改保留在 %q，不会自动上传；可采用远端解除后续任务阻塞", errPreservedMoveConflict, errIncompleteMoveConflict, copyPath)
	}
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if preserved {
		// The old source baseline cannot authorize reads from the new name.
		// A colliding remote file must never fill holes in this local-only copy.
		_, err = tx.Exec(`UPDATE nodes SET parent=?,name=?,deleted=0,conflict=1,base='{}' WHERE id=?`, parent.ID, path.Base(copyPath), n.ID)
	} else {
		_, err = tx.Exec(`UPDATE nodes SET deleted=1 WHERE id=?`, n.ID)
	}
	if err != nil {
		return err
	}
	// A later recreation may already own the destination. Leave its bytes and
	// create-only baseline intact; it will resume after this conflict is resolved.
	var remoteID int64
	err = tx.QueryRow(`SELECT id FROM nodes WHERE parent=? AND name=? AND deleted=0`, parent.ID, path.Base(o.Dest)).Scan(&remoteID)
	if errors.Is(err, sql.ErrNoRows) {
		result, insertErr := tx.Exec(`INSERT INTO nodes(parent,name,dir,size,mtime,complete,base,deleted) VALUES(?,?,?,?,?,?,?,?)`, parent.ID, path.Base(o.Dest), v.IsDir, v.Size, v.ModTime, v.IsDir || v.Size == 0, encode(v), !v.Exists)
		if insertErr != nil {
			return insertErr
		}
		remoteID, err = result.LastInsertId()
	}
	if err != nil {
		return err
	}
	// Those operations describe the abandoned identity's namespace. Their
	// journaled bytes remain on the local copy, never applied to remote bytes.
	if _, err = tx.Exec(`UPDATE ops SET state='cancelled',error=? WHERE node=? AND id<>? AND state IN ('queued','retry','verify')`, message.Error(), n.ID, o.ID); err != nil {
		return err
	}
	if _, err = tx.Exec(`UPDATE ops SET state='conflict',node=?,error=? WHERE id=?`, remoteID, message.Error(), o.ID); err != nil {
		return err
	}
	if n.Complete {
		copyNode := *n
		copyNode.Parent, copyNode.Name, copyNode.Deleted = parent.ID, path.Base(copyPath), false
		copyNode.Base = remote.Version{}
		if err = s.enqueue(tx, &copyNode, "upload", copyPath, "", copyNode.Base, 0); err != nil {
			return err
		}
	}
	if err = tx.Commit(); err != nil {
		return err
	}
	s.signal()
	return message
}

func (s *Store) restoreRemotePath(ctx context.Context, b remote.Backend, p string) error {
	v, e := b.Stat(ctx, p)
	if missingRemoteEntry(e) {
		return nil
	}
	if e != nil {
		return e
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, e = s.lookup(p); e == nil {
		return nil
	} else if !errors.Is(e, os.ErrNotExist) {
		return e
	}
	parentPath := path.Dir(p)
	if parentPath == "." {
		parentPath = ""
	}
	parent, e := s.lookup(parentPath)
	if e != nil {
		return e
	}
	_, e = s.db.Exec(`INSERT INTO nodes(parent,name,dir,size,mtime,complete,base) VALUES(?,?,?,?,?,?,?)`, parent.ID, path.Base(p), v.IsDir, v.Size, v.ModTime, v.IsDir || v.Size == 0, encode(v))
	return e
}

// saveNamespaceConflict moves the local identity/subtree and redirects its WAL
// in the same transaction. The recovery operation replaces (rather than waits
// on) the conflicted operation in each descendant's dependencies.
func (s *Store) saveNamespaceConflict(ctx context.Context, b remote.Backend, o *Operation) error {
	target := o.Path
	if o.Kind == "move" {
		target = o.Dest
	}
	copyPath := conflictName(target, o.ID)
	s.mu.Lock()
	existing, e := s.lookup(copyPath)
	s.mu.Unlock()
	if e == nil && existing.Conflict {
		return nil
	}
	if e != nil && !errors.Is(e, os.ErrNotExist) {
		return e
	}
	v, e := observedVersion(ctx, b, target)
	if e != nil && !errors.Is(e, remote.ErrNotFound) {
		return e
	}
	if errors.Is(e, remote.ErrNotFound) {
		v = remote.Version{}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	n, e := s.nodeByID(o.Node)
	if e != nil {
		return e
	}
	currentPath, e := s.pathOf(n.ID)
	if e != nil {
		return e
	}
	parentPath := path.Dir(copyPath)
	if parentPath == "." {
		parentPath = ""
	}
	parent, e := s.lookup(parentPath)
	if e != nil {
		return e
	}
	tx, e := s.db.Begin()
	if e != nil {
		return e
	}
	defer tx.Rollback()
	if _, e = tx.Exec(`UPDATE nodes SET parent=?,name=?,conflict=1 WHERE id=?`, parent.ID, path.Base(copyPath), n.ID); e != nil {
		return e
	}
	n.Parent = parent.ID
	n.Name = path.Base(copyPath)
	res, e := tx.Exec(`INSERT INTO nodes(parent,name,dir,size,mtime,complete,base,deleted) VALUES(?,?,?,?,?,?,?,?)`, parent.ID, path.Base(target), v.IsDir, v.Size, v.ModTime, v.IsDir || v.Size == 0, encode(v), !v.Exists)
	if e != nil {
		return e
	}
	originalID, e := res.LastInsertId()
	if e != nil {
		return e
	}
	if _, e = tx.Exec(`UPDATE ops SET state='conflict',node=? WHERE id=?`, originalID, o.ID); e != nil {
		return e
	}
	// Later root moves were expressed in the abandoned namespace. Preserve
	// their local result at the deterministic conflict path instead.
	if _, e = tx.Exec(`UPDATE ops SET state='cancelled' WHERE node=? AND kind='move' AND state IN ('queued','retry')`, n.ID); e != nil {
		return e
	}
	kind, p, base := "mkdir", copyPath, remote.Version{}
	if o.Kind == "move" {
		kind, p, base = "move", o.Path, o.Base
	}
	// enqueue would also depend on queued writes of this same node. Those
	// writes already wait for the move, so use the ready original dependencies.
	recoveryID := uuid()
	if _, e = tx.Exec(`INSERT INTO ops(id,node,kind,path,dest,base,generation,size,mtime,state,depends) VALUES(?,?,?,?,?,?,?,?,?,'queued',?)`, recoveryID, n.ID, kind, p, copyDestination(kind, copyPath), encode(base), n.Generation, n.Size, n.Mtime, o.Depends); e != nil {
		return e
	}
	if e = redirectConflictOperations(tx, n.ID, o.ID, recoveryID, target, currentPath, copyPath); e != nil {
		return e
	}
	s.hit("before-namespace-conflict-commit")
	if e = tx.Commit(); e != nil {
		return e
	}
	s.hit("after-namespace-conflict-commit")
	s.signal()
	return nil
}

// A user's later keepLocal choice needs a comparison hash for weak-version
// small files, just as ordinary edits do after a complete download.
func observedVersion(ctx context.Context, b remote.Backend, p string) (remote.Version, error) {
	v, e := b.Stat(ctx, p)
	if e != nil {
		return v, e
	}
	if !v.IsDir && v.Size <= 1<<20 && !strong(v) {
		hash, e := remoteHashSized(ctx, b, p, v.Size)
		if e != nil {
			return v, e
		}
		after, e := b.Stat(ctx, p)
		if e != nil {
			return v, e
		}
		if !sameVersion(v, after) {
			return v, remote.ErrConflict
		}
		v.Hash = hash
	}
	return v, nil
}

func copyDestination(kind, p string) string {
	if kind == "move" {
		return p
	}
	return ""
}
func redirectConflictOperations(tx *sql.Tx, rootID int64, originalID, recoveryID, target, currentPath, copyPath string) error {
	rows, e := tx.Query(`WITH RECURSIVE subtree(id) AS (SELECT ? UNION ALL SELECT n.id FROM nodes n JOIN subtree s ON n.parent=s.id) SELECT id,path,dest,depends,node IN subtree FROM ops WHERE state IN ('queued','retry','verify') AND id<>?`, rootID, recoveryID)
	if e != nil {
		return e
	}
	type update struct {
		id, p, dest string
		deps        []string
	}
	var updates []update
	for rows.Next() {
		var u update
		var deps string
		var inSubtree bool
		if e = rows.Scan(&u.id, &u.p, &u.dest, &deps, &inSubtree); e != nil {
			rows.Close()
			return e
		}
		if e = json.Unmarshal([]byte(deps), &u.deps); e != nil {
			rows.Close()
			return e
		}
		if inSubtree {
			for _, old := range []string{target, currentPath} {
				if u.p == old || strings.HasPrefix(u.p, old+"/") {
					u.p = copyPath + strings.TrimPrefix(u.p, old)
				}
				if u.dest != "" && (u.dest == old || strings.HasPrefix(u.dest, old+"/")) {
					u.dest = copyPath + strings.TrimPrefix(u.dest, old)
				}
			}
		}
		for i, dep := range u.deps {
			if dep == originalID {
				u.deps[i] = recoveryID
			}
		}
		updates = append(updates, u)
	}
	e = rows.Err()
	rows.Close()
	if e != nil {
		return e
	}
	for _, u := range updates {
		if _, e = tx.Exec(`UPDATE ops SET path=?,dest=?,depends=? WHERE id=?`, u.p, u.dest, encode(u.deps), u.id); e != nil {
			return e
		}
	}
	return nil
}

func (s *Store) Resolve(id, resolution string) error {
	return s.resolve(id, resolution, nil, "")
}

func (s *Store) resolve(id, resolution string, reviewed *imagePair, serverHash string) error {
	if resolution != "keepBoth" && resolution != "keepLocal" && resolution != "keepRemote" {
		return errors.New("请选择保留双方、保留本地或保留远端")
	}
	// keepBoth/keepRemote only record the user's decision: the remote version
	// stays at the original path and the conflict copy is already separate.
	// They must remain available while an identity block pauses replay, or a
	// conflict would also prevent shared-directory recovery. keepLocal queues
	// an upload and therefore still requires an editable, unblocked store.
	if resolution == "keepLocal" {
		if e := s.editable(); e != nil {
			return e
		}
	} else if s.opts.ReadOnly {
		return syscall.EROFS
	}
	s.mu.Lock()
	o, e := scanOp(s.db.QueryRow(`SELECT `+opCols+` FROM ops WHERE id=? AND state='conflict'`, id))
	s.mu.Unlock()
	if e != nil {
		return e
	}
	s.mu.Lock()
	var trashReferences int
	trashErr := s.db.QueryRow(`SELECT count(*) FROM trash_members m JOIN trash t ON t.id=m.trash_id WHERE m.node=? AND t.state='trashed'`, o.Node).Scan(&trashReferences)
	s.mu.Unlock()
	if trashErr != nil {
		return trashErr
	}
	if trashReferences > 0 {
		return errors.New("回收内容的同步冲突不能采用通用覆盖选项；请先恢复内容或排除远端占位")
	}
	if resolution != "keepLocal" {
		s.mu.Lock()
		defer s.mu.Unlock()
		if reviewed != nil {
			if e := reviewed.checkLocked(s, id); e != nil {
				return e
			}
		}
		_, e = s.db.Exec(`UPDATE ops SET state='resolved' WHERE id=? AND state='conflict'`, id)
		if e == nil && resolution == "keepRemote" {
			s.lastError = "已保留远端内容；独立的本地冲突副本仍保留"
			if strings.Contains(o.Error, errIncompleteMoveConflict.Error()) {
				s.lastError = "已采用远端并解除移动阻塞；" + o.Error
			}
		}
		s.signal()
		return e
	}
	if o.Kind == "delete" {
		if o.Base.IsDir {
			// Replaying a refused folder deletion against the same contents
			// can only reproduce the same conflict.
			if e := s.requireEmptyRemoteFolder(o.Path); e != nil {
				return e
			}
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		n, e := s.nodeByID(o.Node)
		if e != nil {
			return e
		}
		live, e := s.lookup(o.Path)
		if e == nil && live.ID != n.ID {
			return errors.New("原路径已有后续本地内容，请先处理该副本")
		}
		if e != nil && !errors.Is(e, os.ErrNotExist) {
			return e
		}
		tx, e := s.db.Begin()
		if e != nil {
			return e
		}
		defer tx.Rollback()
		result, err := tx.Exec(`UPDATE ops SET state='resolved' WHERE id=? AND state='conflict'`, id)
		if err != nil {
			return err
		}
		count, err := result.RowsAffected()
		if err != nil {
			return err
		}
		if count != 1 {
			return os.ErrNotExist
		}
		if e = s.enqueue(tx, n, "delete", o.Path, "", n.Base, 0); e != nil {
			return e
		}
		var retryID string
		if e = tx.QueryRow(`SELECT id FROM ops WHERE node=? AND kind='delete' AND path=? AND state='queued' ORDER BY rowid DESC LIMIT 1`, n.ID, o.Path).Scan(&retryID); e != nil {
			return e
		}
		// The original subtree deletion still owns this replacement. A parent
		// must wait for it, and a lost response must not replay it on a new item.
		if _, e = tx.Exec(`INSERT INTO permanent_delete_ops(operation_id,sync_id) SELECT operation_id,? FROM permanent_delete_ops WHERE sync_id=?`, retryID, o.ID); e != nil {
			return e
		}
		oldDependency, newDependency := encode(o.ID), encode(retryID)
		if _, e = tx.Exec(`UPDATE ops SET depends=replace(depends,?,?) WHERE kind='delete' AND state IN ('queued','retry') AND id<>? AND instr(depends,?)>0`,
			oldDependency, newDependency, retryID, oldDependency); e != nil {
			return e
		}
		if _, e = tx.Exec(`UPDATE nodes SET deleted=1 WHERE id=?`, n.ID); e != nil {
			return e
		}
		if e = tx.Commit(); e != nil {
			return e
		}
		s.signal()
		return nil
	}
	target := o.Path
	if o.Kind == "move" {
		target = o.Dest
	}
	copyPath := conflictName(target, o.ID)
	s.mu.Lock()
	copyNode, e := s.lookup(copyPath)
	s.mu.Unlock()
	if e != nil {
		if errors.Is(e, os.ErrNotExist) && strings.Contains(o.Error, errIncompleteMoveConflict.Error()) {
			return errors.New("旧本地内容未完整下载，没有可覆盖原路径的完整副本；请采用远端或保留双方")
		}
		return e
	}
	if copyNode.Dir {
		return errors.New("目录冲突请保留双方或保留远端；本地目录副本仍保留")
	}
	if !copyNode.Complete {
		return errors.New("本地冲突副本尚未完整下载，不能覆盖原路径；已缓存片段和本地修改仍保留，请采用远端或保留双方")
	}
	// Journal the local choice on the original identity. Uploading the copy's
	// identity at another path would corrupt both its baseline and the UI.
	latest := Operation{ID: o.ID + "-resolve-" + uuid(), Node: copyNode.ID}
	if e = s.prepareSnapshot(&latest); e != nil {
		return e
	}
	defer os.Remove(s.snapshotFile(latest.ID))
	s.mu.Lock()
	defer s.mu.Unlock()
	current, e := s.nodeByID(copyNode.ID)
	if e != nil {
		return e
	}
	if current.Generation != latest.Generation {
		return errors.New("选择期间本地冲突副本已更新，请重试")
	}
	o, e = scanOp(s.db.QueryRow(`SELECT `+opCols+` FROM ops WHERE id=? AND state='conflict'`, id))
	if e != nil {
		return e
	}
	original, e := s.lookup(target)
	if errors.Is(e, os.ErrNotExist) {
		original, e = s.nodeByID(o.Node)
		if e == nil {
			original.Base = remote.Version{}
		}
	}
	if e != nil {
		return e
	}
	if original.Dir {
		return errors.New("远端原路径是目录，已保留本地文件副本")
	}
	if reviewed != nil {
		if e := reviewed.checkLocked(s, id); e != nil {
			return e
		}
		if e := s.editable(); e != nil {
			return e
		}
		original.Base.Hash = serverHash
	}
	tx, e := s.db.Begin()
	if e != nil {
		return e
	}
	defer tx.Rollback()
	original.Generation++
	original.Size = latest.Size
	original.Mtime = latest.Mtime
	original.Complete = true
	if e = journalSnapshot(tx, original.ID, original.Generation, s.snapshotFile(latest.ID), latest.Size); e != nil {
		return e
	}
	if _, e = tx.Exec(`UPDATE nodes SET deleted=0,complete=1,generation=?,size=?,mtime=?,base=? WHERE id=?`, original.Generation, original.Size, original.Mtime, encode(original.Base), original.ID); e != nil {
		return e
	}
	if _, e = tx.Exec(`UPDATE ops SET state='resolved' WHERE id=?`, id); e != nil {
		return e
	}
	if e = s.enqueue(tx, original, "upload", target, "", original.Base, 0); e != nil {
		return e
	}
	if e = tx.Commit(); e != nil {
		return e
	}
	s.signal()
	return nil
}

func journalSnapshot(tx *sql.Tx, node, generation int64, p string, size int64) error {
	f, e := os.Open(p)
	if e != nil {
		return e
	}
	defer f.Close()
	return journalReader(tx, node, generation, f, size)
}

func journalReader(tx *sql.Tx, node, generation int64, r io.Reader, size int64) error {
	if _, e := tx.Exec(`INSERT INTO chunks(node,generation,offset,length) VALUES(?,?,-1,0)`, node, generation); e != nil {
		return e
	}
	buf := make([]byte, 256<<10)
	var offset int64
	for {
		count, readErr := r.Read(buf)
		if count > 0 {
			if _, e := tx.Exec(`INSERT INTO chunks(node,generation,offset,length,data) VALUES(?,?,?,?,?)`, node, generation, offset, count, buf[:count]); e != nil {
				return e
			}
			offset += int64(count)
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			return readErr
		}
	}
	if offset != size {
		return io.ErrUnexpectedEOF
	}
	return nil
}

func (s *Store) Import(source, p string) error {
	if e := s.editable(); e != nil {
		return e
	}
	info, e := os.Lstat(source)
	if e != nil {
		return e
	}
	if info.Mode()&os.ModeSymlink != 0 {
		return errors.New("批量上传不跟随符号链接")
	}
	p, e = clean(p)
	if e != nil {
		return e
	}
	if info.IsDir() {
		entries, e := os.ReadDir(source)
		if e != nil {
			return e
		}
		for _, entry := range entries {
			if e = s.importEntry(path.Join(source, entry.Name()), path.Join(p, entry.Name())); e != nil {
				return e
			}
		}
		return nil
	}
	if s.ignoreFinderFile(info.Name(), false) {
		return errors.New("此连接已启用忽略 Finder 的 .DS_Store 文件")
	}
	return s.importEntry(source, path.Join(p, info.Name()))
}
func (s *Store) importEntry(source, dest string) error {
	info, e := os.Lstat(source)
	if e != nil {
		return e
	}
	if info.Mode()&os.ModeSymlink != 0 {
		return errors.New("批量上传不跟随符号链接")
	}
	if info.IsDir() {
		if e = s.MkdirAll(dest, 0700); e != nil {
			return e
		}
		entries, e := os.ReadDir(source)
		if e != nil {
			return e
		}
		for _, entry := range entries {
			if e = s.importEntry(path.Join(source, entry.Name()), path.Join(dest, entry.Name())); e != nil {
				return e
			}
		}
		return nil
	}
	// Importing a folder from Finder must still upload its ordinary files.
	if s.ignoreFinderFile(dest, false) {
		return nil
	}
	src, e := os.Open(source)
	if e != nil {
		return e
	}
	defer src.Close()
	dst, e := s.OpenFile(dest, os.O_CREATE|os.O_RDWR|os.O_TRUNC, 0600)
	if e != nil {
		return e
	}
	defer dst.Close()
	_, e = io.CopyBuffer(dst, src, make([]byte, 1<<20))
	return e
}
