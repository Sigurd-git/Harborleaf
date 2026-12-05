package store

import (
	"database/sql"
	"errors"
	"sync"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

const (
	backgroundCommitCapacity = 128
	backgroundCommitBatch    = 64
	backgroundCommitWindow   = time.Millisecond
)

type backgroundCommitKind uint8

const (
	commitSnapshot backgroundCommitKind = iota
	commitUpload
)

// Requests contain values, never the worker's mutable operation pointer. Only
// these two background SQL transitions may share a transaction; filesystem
// durability and foreground write acknowledgments keep their existing order.
type backgroundCommit struct {
	kind      backgroundCommitKind
	operation Operation
	version   remote.Version
	result    chan error
}

type backgroundCommitter struct {
	mu       sync.Mutex
	closed   bool
	requests chan *backgroundCommit
	done     chan struct{}
}

func (s *Store) startBackgroundCommits() {
	q := &backgroundCommitter{requests: make(chan *backgroundCommit, backgroundCommitCapacity), done: make(chan struct{})}
	s.backgroundCommits = q
	go func() {
		defer close(q.done)
		for first := range q.requests {
			batch := []*backgroundCommit{first}
			timer := time.NewTimer(backgroundCommitWindow)
		collect:
			for len(batch) < backgroundCommitBatch {
				select {
				case request, open := <-q.requests:
					if !open {
						break collect
					}
					batch = append(batch, request)
				case <-timer.C:
					break collect
				}
			}
			timer.Stop()
			err := s.commitBackgroundBatch(batch)
			for _, request := range batch {
				request.result <- err
			}
		}
	}()
}

func (q *backgroundCommitter) enqueue(request *backgroundCommit) error {
	q.mu.Lock()
	defer q.mu.Unlock()
	if q.closed {
		return errors.New("后台提交器已关闭")
	}
	// The consumer never takes q.mu. Backpressure is bounded, including during
	// Close; accepted requests are drained rather than cancelled with the network.
	q.requests <- request
	return nil
}

func (q *backgroundCommitter) close() {
	q.mu.Lock()
	if !q.closed {
		q.closed = true
		close(q.requests)
	}
	q.mu.Unlock()
	<-q.done
}

// The caller may hold its node lock, but must not hold Store.mu while waiting.
// Cancellation cannot discard a request after its file has been made durable.
func (s *Store) commitBackground(kind backgroundCommitKind, operation Operation, version remote.Version) error {
	request := &backgroundCommit{kind: kind, operation: operation, version: version, result: make(chan error, 1)}
	if err := s.backgroundCommits.enqueue(request); err != nil {
		return err
	}
	return <-request.result
}

func (s *Store) commitBackgroundBatch(batch []*backgroundCommit) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for _, request := range batch {
		if err = applyBackgroundCommit(tx, request); err != nil {
			return err
		}
	}
	for _, request := range batch {
		if request.kind == commitUpload {
			s.hit("before-upload-commit")
		} else {
			s.hit("before-snapshot-commit")
		}
	}
	if err = tx.Commit(); err != nil {
		return err
	}
	for _, request := range batch {
		if request.kind == commitUpload {
			s.hit("after-upload-commit")
		} else {
			s.hit("after-snapshot-commit")
		}
	}
	return nil
}

func applyBackgroundCommit(tx *sql.Tx, request *backgroundCommit) error {
	o := &request.operation
	if request.kind == commitSnapshot {
		_, err := tx.Exec(`UPDATE ops SET generation=?,size=?,mtime=?,hash=? WHERE id=?`, o.Generation, o.Size, o.Mtime, o.Hash, o.ID)
		return err
	}
	v := encode(request.version)
	if _, err := tx.Exec(`UPDATE nodes SET base=?,complete=1 WHERE id=?`, v, o.Node); err != nil {
		return err
	}
	if _, err := tx.Exec(`DELETE FROM chunks WHERE node=? AND generation<=?`, o.Node, o.Generation); err != nil {
		return err
	}
	if _, err := tx.Exec(`DELETE FROM ranges WHERE node=?`, o.Node); err != nil {
		return err
	}
	if _, err := tx.Exec(`UPDATE ops SET base=? WHERE node=? AND id<>? AND state IN ('queued','retry')`, v, o.Node, o.ID); err != nil {
		return err
	}
	if _, err := tx.Exec(`UPDATE ops SET base=? WHERE state IN ('queued','retry') AND path=? AND instr(depends,?)>0`, v, o.Path, o.ID); err != nil {
		return err
	}
	if _, err := tx.Exec(`UPDATE nodes SET base=? WHERE id IN (SELECT node FROM ops WHERE state IN ('queued','retry') AND path=? AND instr(depends,?)>0) AND dir=0`, v, o.Path, o.ID); err != nil {
		return err
	}
	_, err := tx.Exec(`UPDATE ops SET state='done',bytes=size,error='' WHERE id=?`, o.ID)
	return err
}
