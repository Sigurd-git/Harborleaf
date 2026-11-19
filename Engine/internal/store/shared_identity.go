package store

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"sync"

	"github.com/Sigurd-git/cloudmount/engine/internal/remote"
	"golang.org/x/sync/errgroup"
)

var (
	ErrRebindInvalidState      = errors.New("shared directory recovery requires an idle, identity-blocked store")
	ErrRebindPendingWrites     = errors.New("shared directory recovery cannot preserve unsynchronized changes safely")
	ErrRebindContentMismatch   = errors.New("shared directory does not match the cached paths and bytes")
	ErrRebindInsufficientCache = errors.New("shared directory recovery requires nonempty cached content")
)

// SharedDirectoryVerification counts only bytes actually compared with the
// candidate. Sparse holes and uncached files never count as verified content.
// RemoteUpdatedFiles counts cached files whose remote version changed after
// the cached baseline; their old bytes are dropped instead of being trusted.
type SharedDirectoryVerification struct {
	VerifiedFiles      int   `json:"verifiedFiles"`
	VerifiedBytes      int64 `json:"verifiedBytes"`
	RemoteUpdatedFiles int   `json:"remoteUpdatedFiles"`
}

// RebindSharedDirectory is an explicit, offline maintenance operation. The
// caller must exclusively own this Store after Open and before Start, and must
// Close it before starting the normal service. Open's process-wide file lock and
// mu protect the entire verification. No remote mutations or sync workers run.
func (s *Store) RebindSharedDirectory(ctx context.Context, factory func(context.Context) (remote.Backend, error)) (SharedDirectoryVerification, error) {
	var result SharedDirectoryVerification
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.db == nil || s.lockFile == nil || s.ctx.Err() != nil || factory == nil || s.backend != nil || s.factory != nil || len(s.inuse) != 0 || len(s.active) != 0 {
		return result, ErrRebindInvalidState
	}
	if err := ctx.Err(); err != nil {
		return result, err
	}
	var original string
	if err := s.db.QueryRowContext(ctx, `SELECT value FROM meta WHERE key='identity'`).Scan(&original); err != nil {
		return result, err
	}
	if original == s.opts.Identity && !s.runtimeIdentityBlocked {
		return result, ErrRebindInvalidState
	}
	// Queue counts omit conflicts, journal chunks and broken trash references.
	// Reject all of them, including references whose operation has disappeared.
	// Unresolved conflicts remain operations in state 'conflict'. A conflict
	// copy node keeps conflict=1 forever, so it is checked below by whether its
	// bytes ever reached the remote, not by the flag alone.
	checks := []string{
		`SELECT EXISTS(SELECT 1 FROM ops WHERE state NOT IN ('done','cancelled','resolved'))`,
		`SELECT EXISTS(SELECT 1 FROM chunks)`,
		`SELECT EXISTS(SELECT 1 FROM trash t WHERE (operation_id<>'' AND NOT EXISTS(SELECT 1 FROM ops o WHERE o.id=t.operation_id AND o.state IN ('done','cancelled','resolved'))) OR (restore_operation_id<>'' AND NOT EXISTS(SELECT 1 FROM ops o WHERE o.id=t.restore_operation_id AND o.state IN ('done','cancelled','resolved'))))`,
		`SELECT EXISTS(SELECT 1 FROM permanent_delete_ops p WHERE NOT EXISTS(SELECT 1 FROM ops o WHERE o.id=p.sync_id AND o.state IN ('done','cancelled','resolved')))`,
	}
	for _, query := range checks {
		var dirty bool
		if err := s.db.QueryRowContext(ctx, query).Scan(&dirty); err != nil {
			return result, err
		}
		if dirty {
			return result, ErrRebindPendingWrites
		}
	}
	rows, err := s.db.QueryContext(ctx, `SELECT `+nodeCols+` FROM nodes WHERE deleted=0 ORDER BY id`)
	if err != nil {
		return result, err
	}
	var nodes []*Node
	for rows.Next() {
		node, err := scanNode(rows)
		if err != nil {
			rows.Close()
			return result, err
		}
		nodes = append(nodes, node)
	}
	err = rows.Err()
	rows.Close()
	if err != nil {
		return result, err
	}
	// Resolve paths and ranges serially while the namespace mutex is held.
	// Workers below never use SQLite or the mutable metadata cache.
	targets := make([]sharedVerificationTarget, 0, len(nodes))
	for _, node := range nodes {
		if node.Conflict && !node.Base.Exists {
			// A conflict copy without a synced baseline holds local-only bytes.
			return result, ErrRebindPendingWrites
		}
		name, err := s.pathOf(node.ID)
		if err != nil {
			return result, ErrRebindContentMismatch
		}
		target := sharedVerificationTarget{node: *node, name: name, content: s.content(node.ID)}
		if !node.Dir {
			if node.Complete {
				target.spans = append(target.spans, [2]int64{0, node.Size})
			} else {
				ranges, err := s.db.QueryContext(ctx, `SELECT start,end FROM ranges WHERE node=? ORDER BY start`, node.ID)
				if err != nil {
					return result, err
				}
				var previous int64
				for ranges.Next() {
					var lo, hi int64
					if err = ranges.Scan(&lo, &hi); err != nil {
						break
					}
					if lo < previous || hi <= lo || hi > node.Size {
						err = ErrRebindContentMismatch
						break
					}
					target.spans = append(target.spans, [2]int64{lo, hi})
					previous = hi
				}
				if err == nil {
					err = ranges.Err()
				}
				ranges.Close()
				if err != nil {
					return result, err
				}
			}
		}
		targets = append(targets, target)
	}
	candidate, err := factory(ctx)
	if candidate != nil {
		defer func() {
			if candidate != nil {
				_ = candidate.Close()
			}
		}()
	}
	if err != nil {
		return result, err
	}
	identity, ok := candidate.(interface{ IdentityFingerprint() string })
	if !ok || identity.IdentityFingerprint() == "" {
		return result, ErrRebindInvalidState
	}
	fingerprint := identity.IdentityFingerprint()
	root, err := candidate.Stat(ctx, "")
	if err != nil {
		return result, err
	}
	if !root.Exists || !root.IsDir {
		return result, ErrRebindContentMismatch
	}
	group, verificationContext := errgroup.WithContext(ctx)
	group.SetLimit(8)
	var resultMu sync.Mutex
	var updated []sharedRemoteUpdate
	for _, target := range targets {
		if verificationContext.Err() != nil {
			break
		}
		group.Go(func() error {
			verified, remoteVersion, err := verifySharedTarget(verificationContext, candidate, target)
			if err != nil {
				return err
			}
			resultMu.Lock()
			if remoteVersion != nil {
				updated = append(updated, sharedRemoteUpdate{id: target.node.ID, content: target.content, version: *remoteVersion})
				// Report only files whose cached bytes are dropped; uncached
				// entries just adopt the newer metadata.
				if target.node.Complete || len(target.spans) > 0 {
					result.RemoteUpdatedFiles++
				}
			}
			result.VerifiedFiles += verified.VerifiedFiles
			result.VerifiedBytes += verified.VerifiedBytes
			if verified.VerifiedFiles > 0 && result.VerifiedFiles%50 == 0 {
				log.Printf("共享目录核验进度 files=%d bytes=%d", result.VerifiedFiles, result.VerifiedBytes)
			}
			resultMu.Unlock()
			return nil
		})
	}
	// Wait drains every worker, including canceled reads, before Close or any
	// database transaction. The first failure cancels the other remote reads.
	if err := group.Wait(); err != nil {
		return result, err
	}
	if err := ctx.Err(); err != nil {
		return result, err
	}
	if result.VerifiedBytes == 0 {
		return result, ErrRebindInsufficientCache
	}
	if err := ctx.Err(); err != nil {
		return result, err
	}
	if identity.IdentityFingerprint() != fingerprint {
		return result, ErrRebindContentMismatch
	}
	// Finish all candidate I/O before changing durable identity. Failure to close
	// is also a failed recovery; the caller can safely retry from the old state.
	err = candidate.Close()
	candidate = nil
	if err != nil {
		return result, err
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return result, err
	}
	defer tx.Rollback()
	if _, err = tx.ExecContext(ctx, `INSERT INTO meta(key,value) VALUES('identity',?),('ssh_identity',?),('identity_blocked','0'),('paused','0') ON CONFLICT(key) DO UPDATE SET value=excluded.value`, s.opts.Identity, fingerprint); err != nil {
		return result, err
	}
	if _, err = tx.ExecContext(ctx, `UPDATE nodes SET refreshed=0`); err != nil {
		return result, err
	}
	// Same transition as a directory refresh that observes a newer remote
	// version of a clean file: adopt the remote baseline and drop cached ranges
	// before the content file is unlinked. Pinned items download it again.
	for _, update := range updated {
		version := update.version
		if _, err = tx.ExecContext(ctx, `UPDATE nodes SET size=?,mtime=?,complete=?,base=? WHERE id=?`, version.Size, version.ModTime, version.Size == 0, encode(version), update.id); err != nil {
			return result, err
		}
		if _, err = tx.ExecContext(ctx, `DELETE FROM ranges WHERE node=?`, update.id); err != nil {
			return result, err
		}
	}
	if _, err = tx.ExecContext(ctx, `DELETE FROM directory_sync`); err != nil {
		return result, err
	}
	if err = tx.Commit(); err != nil {
		return result, err
	}
	for _, update := range updated {
		// Metadata already says these bytes are absent; a failed unlink only
		// leaves unused cache data and does not undo the committed recovery.
		if err := os.Remove(update.content); err != nil && !errors.Is(err, os.ErrNotExist) {
			log.Printf("共享目录恢复后未能删除过期缓存 node=%d", update.id)
		}
	}
	if result.RemoteUpdatedFiles > 0 {
		log.Printf("共享目录恢复：远端已更新 %d 个已缓存文件，旧缓存已作废并将重新下载", result.RemoteUpdatedFiles)
	}
	s.runtimeIdentityBlocked = false
	s.identityEpoch++
	s.blocked.Store(false)
	s.paused.Store(false)
	s.lastError = ""
	return result, nil
}

type sharedVerificationTarget struct {
	node          Node
	name, content string
	spans         [][2]int64
}

type sharedRemoteUpdate struct {
	id      int64
	content string
	version remote.Version
}

// verifySharedTarget returns a non-nil version when the remote file replaced
// the cached baseline. Such a file proves nothing about the directory, but it
// is also not evidence of a different directory: with no pending local writes
// a normal refresh would discard the same cached bytes. Missing paths, type
// changes and bytes that differ under an unchanged version still fail.
func verifySharedTarget(ctx context.Context, candidate remote.Backend, target sharedVerificationTarget) (SharedDirectoryVerification, *remote.Version, error) {
	var result SharedDirectoryVerification
	if err := ctx.Err(); err != nil {
		return result, nil, err
	}
	node := target.node
	before, err := candidate.Stat(ctx, target.name)
	if err != nil {
		if missingRemoteEntry(err) {
			return result, nil, ErrRebindContentMismatch
		}
		return result, nil, err
	}
	if !before.Exists || before.IsDir != node.Dir {
		return result, nil, ErrRebindContentMismatch
	}
	if node.Dir {
		return result, nil, nil
	}
	if node.Base.Exists && !node.Base.IsDir && !sameVersion(node.Base, before) {
		return result, &before, nil
	}
	if node.Size < 0 || before.Size != node.Size {
		return result, nil, ErrRebindContentMismatch
	}
	if !node.Complete && (!node.Base.Exists || node.Base.Size != before.Size || !sameVersion(node.Base, before)) {
		return result, nil, ErrRebindContentMismatch
	}
	if len(target.spans) > 0 {
		file, err := os.Open(target.content)
		// Empty files need no materialized cache file, but still get remote
		// zero-byte reads and metadata verification. They provide no byte proof.
		if err != nil && !(node.Complete && node.Size == 0 && errors.Is(err, os.ErrNotExist)) {
			return result, nil, ErrRebindContentMismatch
		}
		if file != nil {
			info, statErr := file.Stat()
			if statErr != nil || !info.Mode().IsRegular() || (node.Complete && info.Size() != node.Size) {
				file.Close()
				return result, nil, ErrRebindContentMismatch
			}
		}
		var verified int64
		for _, span := range target.spans {
			err = compareSharedRange(ctx, candidate, target.name, file, span[0], span[1]-span[0], before)
			if err != nil {
				break
			}
			verified += span[1] - span[0]
		}
		if file != nil {
			err = errors.Join(err, file.Close())
		}
		if err != nil {
			return result, nil, err
		}
		result.VerifiedFiles = 1
		result.VerifiedBytes = verified
	}
	after, err := candidate.Stat(ctx, target.name)
	if err != nil {
		return result, nil, err
	}
	if before != after {
		return result, nil, ErrRebindContentMismatch
	}
	return result, nil, nil
}

type sharedContextReader struct {
	ctx    context.Context
	reader io.Reader
}

func (r sharedContextReader) Read(p []byte) (int, error) {
	if err := r.ctx.Err(); err != nil {
		return 0, err
	}
	return r.reader.Read(p)
}

func compareSharedRange(ctx context.Context, candidate remote.Backend, name string, local *os.File, offset, length int64, before remote.Version) error {
	reader, err := candidate.Open(ctx, name, offset, length)
	if err != nil {
		return err
	}
	defer func() {
		if reader != nil {
			_ = reader.Close()
		}
	}()
	remoteHash := sha256.New()
	count, err := io.CopyBuffer(remoteHash, sharedContextReader{ctx, io.LimitReader(reader, length)}, make([]byte, 256<<10))
	if err != nil {
		return err
	}
	if count != length {
		return ErrRebindContentMismatch
	}
	var extra [1]byte
	if n, err := (sharedContextReader{ctx, reader}).Read(extra[:]); n != 0 || err != io.EOF {
		if err != nil && err != io.EOF {
			return err
		}
		return ErrRebindContentMismatch
	}
	localHash := sha256.New()
	if length > 0 {
		count, err = io.CopyBuffer(localHash, sharedContextReader{ctx, io.NewSectionReader(local, offset, length)}, make([]byte, 256<<10))
		if err != nil {
			return err
		}
		if count != length {
			return ErrRebindContentMismatch
		}
	}
	if string(remoteHash.Sum(nil)) != string(localHash.Sum(nil)) {
		return ErrRebindContentMismatch
	}
	if verifier, ok := reader.(remote.ReadVerifier); ok {
		current, err := verifier.CurrentVersion()
		if err != nil {
			return err
		}
		if before != current {
			return ErrRebindContentMismatch
		}
	}
	err = reader.Close()
	reader = nil
	if err != nil {
		return fmt.Errorf("close verified read: %w", err)
	}
	return nil
}
