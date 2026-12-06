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
	"path/filepath"
	"syscall"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/imagecompare"
	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

var ErrImageUnavailable = errors.New("image unavailable")

type imagePair struct {
	path          string
	server, local Node
	epoch         uint64
}

// Called under mu. Bind the canonical conflict path to its journal identity.
func (s *Store) imagePairLocked(id string) (*imagePair, error) {
	if len(id) < 12 {
		return nil, syscall.EINVAL
	}
	o, err := scanOp(s.db.QueryRow("SELECT "+opCols+" FROM ops WHERE id=? AND state='conflict'", id))
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrConflictChanged
	}
	if err != nil {
		return nil, err
	}
	target := o.Path
	switch o.Kind {
	case "upload":
	case "move":
		target = o.Dest
	default:
		return nil, syscall.EINVAL
	}
	server, err := s.lookup(target)
	if err != nil {
		return nil, err
	}
	local, err := s.lookup(conflictName(target, id))
	if err != nil {
		return nil, err
	}
	if server.ID != o.Node || server.Generation != 0 || !server.Base.Exists || server.Dir || server.Base.IsDir || local.Dir || !local.Conflict || !local.Complete {
		return nil, ErrConflictChanged
	}
	for _, n := range []*Node{server, local} {
		if n.Size <= 0 {
			return nil, ErrImageUnavailable
		}
	}
	return &imagePair{target, *server, *local, s.identityEpoch}, nil
}

func (p *imagePair) checkLocked(s *Store, id string) error {
	now, err := s.imagePairLocked(id)
	if err != nil {
		return err
	}
	if now.epoch != p.epoch || now.path != p.path || !sameDownloadNode(&now.server, &p.server) || !sameDownloadNode(&now.local, &p.local) || now.server.Mtime != p.server.Mtime || now.local.Mtime != p.local.Mtime {
		return ErrConflictChanged
	}
	return nil
}

// Temporary originals are owned by a single request. Only generated previews
// leave the store, and every error path closes and removes the private files.
type imageSources struct {
	pair                  *imagePair
	server, local         *os.File
	serverHash, localHash string
}

func closeSnapshot(f *os.File) {
	if f != nil {
		f.Close()
		os.Remove(f.Name())
	}
}
func (v *imageSources) close() { closeSnapshot(v.server); closeSnapshot(v.local) }

func (s *Store) newReviewSnapshot() (*os.File, error) {
	return os.CreateTemp(filepath.Join(s.opts.Path, "snapshots"), "review-*")
}

func (s *Store) imageSources(ctx context.Context, id string, preview bool) (*imageSources, error) {
	s.mu.Lock()
	p, err := s.imagePairLocked(id)
	var backend remote.Backend
	if s.online.Load() && !s.blocked.Load() {
		backend = s.backend
	}
	s.mu.Unlock()
	if err != nil {
		return nil, err
	}
	if backend == nil && !p.server.Complete {
		return nil, ErrNeedsNetwork
	}
	v := &imageSources{pair: p}
	success := false
	defer func() {
		if !success {
			v.close()
		}
	}()
	serverDigest, localDigest := sha256.New(), sha256.New()
	var serverOut, localOut io.Writer = serverDigest, localDigest
	if preview {
		v.server, err = s.newReviewSnapshot()
		if err != nil {
			return nil, err
		}
		v.local, err = s.newReviewSnapshot()
		if err != nil {
			return nil, err
		}
		serverOut = io.MultiWriter(v.server, serverDigest)
		localOut = io.MultiWriter(v.local, localDigest)
	}
	if err = s.copyImageNode(ctx, &p.local, localOut); err != nil {
		return nil, err
	}
	if backend == nil {
		err = s.copyImageNode(ctx, &p.server, serverOut)
	} else {
		err = readServerImage(ctx, backend, p, serverOut)
	}
	if err != nil {
		if missingRemoteEntry(err) || errors.Is(err, remote.ErrConflict) {
			return nil, ErrConflictChanged
		}
		if errors.Is(err, remote.ErrIdentityChanged) {
			s.remoteFailure(err)
		}
		return nil, err
	}
	v.serverHash = hex.EncodeToString(serverDigest.Sum(nil))
	v.localHash = hex.EncodeToString(localDigest.Sum(nil))
	if p.server.Base.Hash != "" && v.serverHash != p.server.Base.Hash {
		return nil, ErrConflictChanged
	}
	s.mu.Lock()
	err = p.checkLocked(s, id)
	s.mu.Unlock()
	if err != nil {
		return nil, err
	}
	if preview {
		if _, err = v.server.Seek(0, io.SeekStart); err != nil {
			return nil, err
		}
		if _, err = v.local.Seek(0, io.SeekStart); err != nil {
			return nil, err
		}
	}
	success = true
	return v, nil
}

func (s *Store) copyImageNode(ctx context.Context, n *Node, w io.Writer) error {
	buf := make([]byte, 256<<10)
	for off := int64(0); off < n.Size; {
		if err := ctx.Err(); err != nil {
			return err
		}
		part := buf[:min(int64(len(buf)), n.Size-off)]
		s.mu.Lock()
		now, err := s.nodeByID(n.ID)
		if err == nil && (!sameDownloadNode(now, n) || !now.Complete) {
			err = ErrConflictChanged
		}
		if err == nil {
			err = s.readLocalLocked(n, part, off)
		}
		s.mu.Unlock()
		if err != nil {
			return err
		}
		if _, err = w.Write(part); err != nil {
			return err
		}
		off += int64(len(part))
	}
	return nil
}

func readServerImage(ctx context.Context, b remote.Backend, p *imagePair, dst io.Writer) error {
	before, err := b.Stat(ctx, p.path)
	if err != nil {
		return err
	}
	if !sameDownloadVersion(before, p.server.Base) || before.Size != p.server.Size {
		return ErrConflictChanged
	}
	reader, err := b.Open(ctx, p.path, 0, before.Size)
	if err != nil {
		return err
	}
	defer reader.Close()
	source := sharedContextReader{ctx, reader}
	count, err := io.CopyN(dst, source, before.Size)
	if err != nil {
		return err
	}
	var extra [1]byte
	n, err := io.ReadFull(source, extra[:])
	if err != nil && err != io.EOF {
		return err
	}
	if count != before.Size || n != 0 {
		return ErrConflictChanged
	}
	var after remote.Version
	if verifier, ok := reader.(remote.ReadVerifier); ok {
		after, err = verifier.CurrentVersion()
	} else {
		after, err = b.Stat(ctx, p.path)
	}
	if err != nil {
		return err
	}
	if !sameDownloadVersion(before, after) {
		return ErrConflictChanged
	}
	return nil
}

func (s *Store) ReviewImages(ctx context.Context, id string) (*imagecompare.Review, error) {
	sources, err := s.imageSources(ctx, id, true)
	if err != nil {
		return nil, err
	}
	defer sources.close()
	p := sources.pair
	review, err := imagecompare.CompareReaders(sources.server, sources.local, time.Unix(0, p.server.Base.ModTime).Unix(), time.Unix(0, p.local.Mtime).Unix())
	if err != nil {
		return nil, fmt.Errorf("%w: %w", ErrImageUnavailable, err)
	}
	return review, nil
}

func (s *Store) ResolveImages(id, resolution, serverHash, localHash string) error {
	if len(serverHash) != 64 || len(localHash) != 64 {
		return syscall.EINVAL
	}
	sources, err := s.imageSources(s.ctx, id, false)
	if err != nil {
		return err
	}
	if sources.serverHash != serverHash || sources.localHash != localHash {
		return ErrConflictChanged
	}
	return s.resolve(id, resolution, sources.pair, serverHash)
}
