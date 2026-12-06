package store

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"path/filepath"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

// Metadata captured for a download is immutable. sameVersion alone deliberately
// ignores weak hashes and path changes, which is too permissive for a writer.
func sameDownloadNode(current, expected *Node) bool {
	return !current.Deleted && current.ID == expected.ID && current.Parent == expected.Parent && current.Name == expected.Name && current.Size == expected.Size && current.Generation == expected.Generation && current.Base == expected.Base
}

func sameDownloadVersion(before, after remote.Version) bool {
	return sameVersion(before, after) && before.Size == after.Size && (before.Hash == "" || after.Hash == "" || before.Hash == after.Hash)
}

// nextLargeRead waits without reservations while the consumer is idle. Pausing
// stops speculation at a durable boundary; foreground demand is still allowed.
func (s *Store) nextLargeRead(ctx context.Context, stream *readAheadStream, position int64) (int64, error) {
	idle := time.NewTimer(2 * time.Minute)
	defer idle.Stop()
	for {
		stream.mu.Lock()
		limit := stream.demand
		if !s.paused.Load() {
			// Advance speculation in whole windows, avoiding an extra fsync for
			// every 4 KiB request when a fast producer catches the consumer.
			step := min(largeReadSegment, max(1, stream.window))
			limit = max(limit, (stream.demand-1)/step*step+stream.window)
		}
		limit = min(stream.node.Size, limit)
		if position == stream.start {
			limit = max(limit, min(stream.node.Size, position+1<<20))
		}
		progress := stream.progress
		stream.mu.Unlock()
		if position < limit {
			finish := min(limit, (position/largeReadSegment+1)*largeReadSegment, position+max(1, stream.window))
			if position == stream.start {
				finish = min(finish, position+1<<20)
			}
			return finish, ctx.Err()
		}
		select {
		case <-ctx.Done():
			return 0, ctx.Err()
		case <-idle.C:
			return 0, context.Canceled
		case <-progress:
		}
	}
}

func (s *Store) downloadLargeRead(ctx context.Context, stream *readAheadStream) error {
	n := &stream.node
	owner := s.nodeLock(-n.ID)
	owner.Lock()
	defer owner.Unlock()
	if err := ctx.Err(); err != nil {
		return err
	}
	backend, err := s.remoteBackend()
	if err != nil {
		return err
	}
	stream.mu.Lock()
	demand := stream.demand
	stream.mu.Unlock()
	s.mu.Lock()
	current, err := s.nodeByID(n.ID)
	p, pathErr := s.pathOf(n.ID)
	covered := false
	if err == nil && !sameDownloadNode(current, n) {
		err = remote.ErrConflict
	}
	if err == nil {
		covered = current.Complete
		if !covered {
			covered, err = s.hasRange(n.ID, stream.start, demand)
		}
	}
	s.mu.Unlock()
	if err != nil {
		return err
	}
	if pathErr != nil {
		return pathErr
	}
	if covered {
		return nil
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	timer := time.AfterFunc(2*time.Minute, cancel)
	defer timer.Stop()
	before, err := backend.Stat(ctx, p)
	if err != nil {
		s.largeReadFailure(ctx, err)
		return err
	}
	if !sameDownloadVersion(n.Base, before) {
		return remote.ErrConflict
	}
	// A nonzero first read opens at most one bounded window (or the explicitly
	// requested extent), never the skipped prefix or an implicit full download.
	// It cannot establish complete even if persisted fragments cover the file.
	length := stream.limit - stream.start
	reader, err := backend.Open(ctx, p, stream.start, length)
	if err != nil {
		s.largeReadFailure(ctx, err)
		return err
	}
	defer reader.Close()
	file, err := os.OpenFile(s.content(n.ID), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return err
	}
	defer file.Close()
	progress, err := s.downloadProgress(n, p)
	if err != nil {
		return err
	}
	s.downloads.Store(n.ID, progress)
	defer s.downloads.Delete(n.ID)
	digest := sha256.New()
	// Reuse a bounded staging buffer across durable segments. Allocating every
	// segment again makes a sequential read allocate its entire file size and
	// puts garbage collection on the foreground path.
	var buffer []byte
	for position := stream.start; position < stream.start+length; {
		finish, err := s.nextLargeRead(ctx, stream, position)
		if err != nil {
			return err
		}
		finish = min(finish, stream.start+length)
		release, err := s.reserveDownload(finish - position)
		if err != nil {
			return err
		}
		// Read outside the node lock. A distant seek can cancel this handle
		// without waiting for a network read that holds all local file access.
		timer.Reset(2 * time.Minute)
		segmentBytes := int(finish - position)
		if cap(buffer) < segmentBytes {
			buffer = make([]byte, segmentBytes)
		}
		data := buffer[:segmentBytes]
		counter := &progressReader{reader: reader, store: s, download: progress}
		_, err = io.ReadFull(counter, data)
		if err == nil && n.Base.Hash != "" {
			_, err = digest.Write(data)
		}
		if err == nil && ctx.Err() != nil {
			err = ctx.Err()
		}
		if err == nil {
			lock := s.nodeLock(n.ID)
			lock.Lock()
			err = s.commitLargeRead(ctx, backend, reader, file, n, p, before, position, finish, stream.start == 0, data, hex.EncodeToString(digest.Sum(nil)))
			lock.Unlock()
		}
		release()
		if err != nil {
			s.largeReadFailure(ctx, err)
			return err
		}
		stream.publish(finish, false, nil)
		position = finish
	}
	return nil
}

func (s *Store) largeReadFailure(ctx context.Context, err error) {
	// Preemption and Store.Close are local control events, not a failed remote.
	if ctx.Err() == nil && !errors.Is(err, context.Canceled) {
		s.remoteFailure(err)
	}
}

// The network bytes are staged before ranges are invalidated. No acknowledged
// byte is overwritten until its old range has been removed durably under mu.
func (s *Store) commitLargeRead(ctx context.Context, backend remote.Backend, reader io.Reader, file *os.File, n *Node, p string, before remote.Version, start, finish int64, coherent bool, data []byte, digest string) error {
	if finish == n.Size && coherent && n.Base.Hash != "" && n.Base.Hash != digest {
		return remote.ErrConflict
	}
	s.mu.Lock()
	current, err := s.nodeByID(n.ID)
	currentPath, pathErr := s.pathOf(n.ID)
	if err == nil && (!sameDownloadNode(current, n) || currentPath != p) {
		err = remote.ErrConflict
	}
	if err == nil {
		err = pathErr
	}
	if err == nil {
		// Retain other durable fragments on interruption. Complete is allowed
		// only when this zero-based handle has replaced every byte itself.
		err = s.invalidateLargeRead(n.ID, start, finish)
	}
	s.mu.Unlock()
	if err != nil {
		return err
	}
	if _, err = file.WriteAt(data, start); err != nil {
		return err
	}
	if finish == n.Size {
		if err = file.Truncate(n.Size); err != nil {
			return err
		}
	}
	if err = file.Sync(); err != nil {
		return err
	}
	if err = syncDirectory(filepath.Dir(s.content(n.ID))); err != nil {
		return err
	}
	s.hit("after-download-fsync")
	// Validate after fsync: changed paths/metadata cannot publish new bytes.
	var after remote.Version
	if verifier, ok := reader.(remote.ReadVerifier); ok {
		after, err = verifier.CurrentVersion()
	} else {
		after, err = backend.Stat(ctx, p)
	}
	if err != nil {
		return err
	}
	if !sameDownloadVersion(before, after) {
		return remote.ErrConflict
	}
	return s.commitDownload(n, start, finish, coherent && finish == n.Size, p)
}

func (s *Store) invalidateLargeRead(id, start, finish int64) error {
	var exists bool
	query := `SELECT EXISTS(SELECT 1 FROM ranges WHERE node=? AND end>? AND start<?)`
	if err := s.db.QueryRow(query, id, start, finish).Scan(&exists); err != nil || !exists {
		return err
	}
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	// Retain any durable bytes on either side of the overwritten interval.
	rows, queryErr := tx.Query(`SELECT start,end FROM ranges WHERE node=? AND end>? AND start<?`, id, start, finish)
	if queryErr != nil {
		return queryErr
	}
	var ranges [][2]int64
	for rows.Next() {
		var r [2]int64
		if err = rows.Scan(&r[0], &r[1]); err != nil {
			rows.Close()
			return err
		}
		ranges = append(ranges, r)
	}
	err = rows.Err()
	rows.Close()
	for _, r := range ranges {
		if err != nil {
			break
		}
		_, err = tx.Exec(`DELETE FROM ranges WHERE node=? AND start=?`, id, r[0])
		if err == nil && r[0] < start {
			_, err = tx.Exec(`INSERT INTO ranges(node,start,end) VALUES(?,?,?)`, id, r[0], start)
		}
		if err == nil && r[1] > finish {
			_, err = tx.Exec(`INSERT INTO ranges(node,start,end) VALUES(?,?,?)`, id, finish, r[1])
		}
	}
	if err == nil {
		_, err = tx.Exec(`UPDATE nodes SET complete=0 WHERE id=?`, id)
	}
	if err != nil {
		return err
	}
	return tx.Commit()
}
