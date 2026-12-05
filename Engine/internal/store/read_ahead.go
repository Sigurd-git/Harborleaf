package store

import (
	"context"
	"errors"
	"sync"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

const largeReadSegment = int64(16 << 20)

type readAheadStream struct {
	mu       sync.Mutex
	progress chan struct{}
	done     chan struct{}
	cancel   context.CancelFunc
	node     Node
	start    int64
	limit    int64
	demand   int64
	window   int64
	waiters  int
	end      int64
	finished bool
	err      error
}

func (stream *readAheadStream) signal() {
	close(stream.progress)
	stream.progress = make(chan struct{})
}

func (stream *readAheadStream) publish(end int64, finished bool, err error) {
	stream.mu.Lock()
	defer stream.mu.Unlock()
	stream.end = max(stream.end, end)
	stream.finished = finished
	stream.err = err
	stream.signal()
}

// cancelReadAhead cancels only this file's owned download, never the backend or
// an SSH master. Full coherent reads/pins call it before taking stream ownership.
func (s *Store) cancelReadAhead(id int64) {
	s.readAheadMu.Lock()
	if stream := s.readAhead[id]; stream != nil {
		stream.cancel()
	}
	s.readAheadMu.Unlock()
}

// Share the lookahead budget among actual readers, not idle upload slots. A
// single sequential reader can keep its full window occupied; another reader
// immediately receives its fair share when admitted. Caller holds readAheadMu.
func (s *Store) rebalanceReadAhead() {
	if len(s.readAhead) == 0 {
		return
	}
	budget := min(s.opts.ReadAheadBytes, s.opts.CacheBytes)
	window := min(int64(64<<20), max(int64(1), budget/int64(len(s.readAhead))))
	for _, stream := range s.readAhead {
		stream.mu.Lock()
		stream.window = window
		stream.signal()
		stream.mu.Unlock()
	}
}

// A stream owns at most one segment of memory/reservation and a bounded demand
// window. The sum of windows is <= ReadAheadBytes (and <= CacheBytes). An idle
// handle stays open for sequential callers, but does not keep downloading.
func (s *Store) ensureReadAhead(n *Node, offset, length int64) (bool, error) {
	if strong(n.Base) || n.Size <= largeReadSegment || s.opts.ReadAheadBytes <= 0 {
		return false, nil
	}
	end := min(n.Size, offset+length)
	budget := min(s.opts.ReadAheadBytes, s.opts.CacheBytes)
	// Upload concurrency is not the number of simultaneous read windows.
	// Preserve a 16 MiB segment when the read budget permits it: dividing a
	// 64 MiB budget across 16 upload workers created 4 MiB commits and four
	// times as many durable/version checks on a high-latency sequential read.
	transfers := min(s.opts.Transfers, int(max(int64(1), budget/largeReadSegment)))
	for {
		s.readAheadMu.Lock()
		if s.readAheadClosing || s.ctx.Err() != nil {
			s.readAheadMu.Unlock()
			return true, ErrNeedsNetwork
		}
		stream := s.readAhead[n.ID]
		if stream != nil {
			stream.mu.Lock()
			matches := sameDownloadNode(&stream.node, n) && offset >= stream.start && end <= stream.limit && (end <= stream.demand || offset <= stream.end+stream.window)
			if !matches {
				var wait <-chan struct{} = stream.progress
				if stream.waiters == 0 || !sameDownloadNode(&stream.node, n) {
					stream.cancel()
					wait = stream.done
				}
				stream.mu.Unlock()
				s.readAheadMu.Unlock()
				select {
				case <-wait:
					continue
				case <-s.ctx.Done():
					return true, ErrNeedsNetwork
				}
			}
			stream.demand = max(stream.demand, end)
			stream.waiters++
			stream.signal()
			stream.mu.Unlock()
		} else {
			// Cancel speculative work when a new foreground file needs the slot.
			// Never cancel another file's pending foreground read.
			if len(s.readAhead) >= transfers {
				var wait <-chan struct{}
				for _, candidate := range s.readAhead {
					candidate.mu.Lock()
					if candidate.waiters == 0 {
						candidate.cancel()
						wait = candidate.done
						candidate.mu.Unlock()
						break
					}
					wait = candidate.progress
					candidate.mu.Unlock()
				}
				s.readAheadMu.Unlock()
				select {
				case <-wait:
					continue
				case <-s.ctx.Done():
					return true, ErrNeedsNetwork
				}
			}
			if s.readAhead == nil {
				s.readAhead = make(map[int64]*readAheadStream)
			}
			window := min(int64(64<<20), budget/int64(len(s.readAhead)+1))
			limit := n.Size
			if offset != 0 {
				limit = min(n.Size, max(end, offset+window))
			}
			ctx, cancel := context.WithCancel(s.ctx)
			stream = &readAheadStream{progress: make(chan struct{}), done: make(chan struct{}), cancel: cancel, node: *n, start: offset, limit: limit, demand: end, window: max(0, window), waiters: 1, end: offset}
			s.readAhead[n.ID] = stream
			s.rebalanceReadAhead()
			s.mu.Lock()
			s.inuse[n.ID]++
			s.mu.Unlock()
			s.readAheadWorkers.Add(1)
			go s.runLargeRead(ctx, stream)
		}
		s.readAheadMu.Unlock()
		err := s.waitReadAhead(stream, n, offset, end)
		if errors.Is(err, context.Canceled) && s.ctx.Err() == nil {
			// A seek/full read preempted this stream. Retry through admission;
			// the durable range check happens before any replacement download.
			return true, s.ensureRange(n.ID, offset, length)
		}
		return true, err
	}
}

func (s *Store) waitReadAhead(stream *readAheadStream, n *Node, offset, end int64) error {
	defer func() {
		stream.mu.Lock()
		stream.waiters--
		stream.signal()
		stream.mu.Unlock()
	}()
	for {
		stream.mu.Lock()
		available, finished, err, progress := stream.end >= end, stream.finished, stream.err, stream.progress
		stream.mu.Unlock()
		if available || finished {
			s.mu.Lock()
			if s.db == nil {
				s.mu.Unlock()
				return ErrNeedsNetwork
			}
			current, checkErr := s.nodeByID(n.ID)
			covered := false
			if checkErr == nil {
				if !sameDownloadNode(current, n) {
					checkErr = remote.ErrConflict
				} else {
					covered, checkErr = s.hasRange(n.ID, offset, end)
				}
			}
			s.mu.Unlock()
			if checkErr != nil || covered {
				return checkErr
			}
			if finished {
				if err == nil {
					return context.Canceled
				}
				return err
			}
		}
		select {
		case <-progress:
		case <-s.ctx.Done():
			return ErrNeedsNetwork
		}
	}
}

func (s *Store) runLargeRead(ctx context.Context, stream *readAheadStream) {
	defer s.readAheadWorkers.Done()
	defer stream.cancel()
	err := s.downloadLargeRead(ctx, stream)
	s.mu.Lock()
	s.inuse[stream.node.ID]--
	if s.inuse[stream.node.ID] == 0 {
		delete(s.inuse, stream.node.ID)
	}
	s.mu.Unlock()
	stream.publish(0, true, err)
	s.readAheadMu.Lock()
	delete(s.readAhead, stream.node.ID)
	s.rebalanceReadAhead()
	close(stream.done)
	s.readAheadMu.Unlock()
}
