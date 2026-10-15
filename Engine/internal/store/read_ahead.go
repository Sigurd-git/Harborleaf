package store

import (
	"sync"
	"time"

	"github.com/Sigurd-git/cloudmount/engine/internal/remote"
)

type readAheadStream struct {
	mu         sync.Mutex
	progress   chan struct{}
	end        int64
	finished   bool
	err        error
	finishedAt time.Time // protected by readAheadMu
}

func (stream *readAheadStream) publish(end int64, finished bool, err error) {
	stream.mu.Lock()
	defer stream.mu.Unlock()
	stream.end = max(stream.end, end)
	stream.finished = finished
	stream.err = err
	close(stream.progress)
	stream.progress = make(chan struct{})
}

// One continuous remote stream supplies a bounded weak-version file. Waiters
// wake only after a durable prefix advances, without polling SQLite under mu.
func (s *Store) ensureReadAhead(n *Node, offset, length int64) (bool, error) {
	if strong(n.Base) || n.Size <= 16<<20 || s.opts.ReadAheadBytes <= 0 || n.Size > min(s.opts.ReadAheadBytes, 64<<20) {
		return false, nil
	}
	s.readAheadMu.Lock()
	if s.readAheadClosing {
		s.readAheadMu.Unlock()
		return true, ErrNeedsNetwork
	}
	active := 0
	now := time.Now()
	for id, previous := range s.readAhead {
		if previous.finishedAt.IsZero() {
			active++
		} else if now.Sub(previous.finishedAt) >= time.Second {
			delete(s.readAhead, id)
		}
	}
	stream := s.readAhead[n.ID]
	if stream == nil {
		if offset != 0 || active >= s.opts.Transfers {
			s.readAheadMu.Unlock()
			return false, nil
		}
		if s.readAhead == nil {
			s.readAhead = make(map[int64]*readAheadStream)
		}
		// Keep failed streams for a short retry cooldown, bounded independently
		// of active streams so old failures cannot exhaust transfer slots.
		if len(s.readAhead) >= 2*s.opts.Transfers {
			var oldestID int64
			var oldest time.Time
			for id, candidate := range s.readAhead {
				if !candidate.finishedAt.IsZero() && (oldest.IsZero() || candidate.finishedAt.Before(oldest)) {
					oldestID, oldest = id, candidate.finishedAt
				}
			}
			if oldestID != 0 {
				delete(s.readAhead, oldestID)
			}
		}
		stream = &readAheadStream{progress: make(chan struct{})}
		s.readAhead[n.ID] = stream
		s.mu.Lock()
		s.inuse[n.ID]++
		s.mu.Unlock()
		s.readAheadWorkers.Add(1)
		go func() {
			defer s.readAheadWorkers.Done()
			defer func() {
				s.mu.Lock()
				s.inuse[n.ID]--
				if s.inuse[n.ID] == 0 {
					delete(s.inuse, n.ID)
				}
				s.mu.Unlock()
			}()
			err := s.ensureContinuousProgress(n.ID, false, func(end int64) { stream.publish(end, false, nil) })
			s.readAheadMu.Lock()
			stream.finishedAt = time.Now()
			if err == nil {
				delete(s.readAhead, n.ID)
			}
			s.readAheadMu.Unlock()
			stream.publish(0, true, err)
		}()
	}
	s.readAheadMu.Unlock()
	for {
		stream.mu.Lock()
		end, finished, err, progress := stream.end, stream.finished, stream.err, stream.progress
		stream.mu.Unlock()
		if end >= min(n.Size, offset+length) || finished {
			s.mu.Lock()
			current, checkErr := s.nodeByID(n.ID)
			covered := false
			if checkErr == nil {
				if current.Deleted || current.Generation != n.Generation || !sameVersion(current.Base, n.Base) {
					checkErr = remote.ErrConflict
				} else {
					covered = current.Complete || offset >= current.Size
					if !covered {
						covered, checkErr = s.hasRange(n.ID, offset, min(current.Size, offset+length))
					}
				}
			}
			s.mu.Unlock()
			if checkErr != nil || covered {
				return true, checkErr
			}
			if finished {
				return true, err
			}
		}
		// Close cancels the owner and waits for it; its completion wakes us with
		// the same error seen by every waiter.
		<-progress
	}
}
