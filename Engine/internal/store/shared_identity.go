package store

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"strings"
	"sync"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	"golang.org/x/sync/errgroup"
)

var (
	ErrRebindInvalidState      = errors.New("shared directory recovery requires an idle, identity-blocked store")
	ErrRebindPendingWrites     = errors.New("shared directory recovery cannot preserve unsynchronized changes safely")
	ErrRebindContentMismatch   = errors.New("shared directory does not match the cached paths and bytes")
	ErrRebindInsufficientCache = errors.New("shared directory recovery requires nonempty cached content")
	// A directory that lost most of the cached paths no longer resembles the
	// cached one. It stays a content mismatch for callers that only test that.
	ErrRebindMostlyMissing = fmt.Errorf("%w: most cached paths are gone", ErrRebindContentMismatch)

	errRebindChangedDuringCheck = fmt.Errorf("%w: remote changed during verification", ErrRebindContentMismatch)
	errRebindLocalCache         = fmt.Errorf("%w: local cache is not readable", ErrRebindContentMismatch)
)

// RebindMismatchError names the cached path that disproved the candidate. The
// path is relative to the shared directory and Reason is a fixed code; neither
// carries SSH configuration or remote diagnostics.
type RebindMismatchError struct {
	Path   string
	Reason string
}

func (e *RebindMismatchError) Error() string { return ErrRebindContentMismatch.Error() }
func (e *RebindMismatchError) Unwrap() error { return ErrRebindContentMismatch }

// SharedDirectoryVerification counts only bytes actually compared with the
// candidate. Sparse holes and uncached files never count as verified content.
// RemoteUpdatedFiles counts cached files whose remote version changed after
// the cached baseline; their old bytes are dropped instead of being trusted.
// RemoteRemovedItems counts cached files and folders that the candidate no
// longer has; they leave the local namespace exactly as a refresh would.
type SharedDirectoryVerification struct {
	VerifiedFiles      int   `json:"verifiedFiles"`
	VerifiedBytes      int64 `json:"verifiedBytes"`
	RemoteUpdatedFiles int   `json:"remoteUpdatedFiles"`
	RemoteRemovedItems int   `json:"remoteRemovedItems"`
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
	// A live shared directory also loses entries while sync is paused. Folders
	// are resolved first, parents before children, so nothing below a removed
	// folder is requested from the candidate at all.
	gone := map[int64]bool{}
	goneFolders := map[string]bool{}
	var resultMu sync.Mutex
	levels := map[int][]sharedVerificationTarget{}
	deepest := 0
	for _, target := range targets {
		if target.node.Dir && target.node.ID != 1 {
			depth := strings.Count(target.name, "/")
			levels[depth] = append(levels[depth], target)
			deepest = max(deepest, depth)
		}
	}
	for depth := 0; depth <= deepest; depth++ {
		// Folders below a removed folder are settled before this level's
		// lookups start; from then on only the lookups touch the two maps.
		var asked []sharedVerificationTarget
		for _, target := range levels[depth] {
			if goneFolders[sharedParent(target.name)] {
				gone[target.node.ID], goneFolders[target.name] = true, true
			} else {
				asked = append(asked, target)
			}
		}
		folders, folderContext := errgroup.WithContext(ctx)
		folders.SetLimit(8)
		for _, target := range asked {
			if folderContext.Err() != nil {
				break
			}
			folders.Go(func() error {
				version, err := candidate.Stat(folderContext, target.name)
				if err != nil && !missingRemoteEntry(err) {
					return err
				}
				if err != nil || !version.Exists || !version.IsDir {
					resultMu.Lock()
					gone[target.node.ID], goneFolders[target.name] = true, true
					resultMu.Unlock()
				}
				return nil
			})
		}
		if err := folders.Wait(); err != nil {
			return result, err
		}
	}
	var files []sharedVerificationTarget
	for _, target := range targets {
		if target.node.Dir {
			continue
		}
		if goneFolders[sharedParent(target.name)] {
			gone[target.node.ID] = true
			continue
		}
		files = append(files, target)
	}
	group, verificationContext := errgroup.WithContext(ctx)
	group.SetLimit(8)
	var updated []sharedRemoteUpdate
	for _, target := range files {
		if verificationContext.Err() != nil {
			break
		}
		group.Go(func() error {
			verified, remoteVersion, missing, err := verifySharedTarget(verificationContext, candidate, target)
			if err != nil {
				if errors.Is(err, ErrRebindContentMismatch) {
					reason := "different_content"
					if errors.Is(err, errRebindChangedDuringCheck) {
						reason = "changed_during_check"
					} else if errors.Is(err, errRebindLocalCache) {
						reason = "local_cache"
					}
					return &RebindMismatchError{Path: target.name, Reason: reason}
				}
				return err
			}
			resultMu.Lock()
			if missing {
				gone[target.node.ID] = true
			}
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
	// Removed entries are ordinary directory changes only while the cache still
	// mostly describes the candidate. Verified bytes remain the positive proof.
	if entries := len(targets) - 1; len(gone)*2 > entries {
		return result, ErrRebindMostlyMissing
	}
	if result.VerifiedBytes == 0 {
		return result, ErrRebindInsufficientCache
	}
	// A refresh never removes a conflict copy or the folders that hold one;
	// such entries stay local even when the candidate no longer has them.
	parents := make(map[int64]int64, len(nodes))
	for _, node := range nodes {
		parents[node.ID] = node.Parent
	}
	protected := map[int64]bool{}
	for _, node := range nodes {
		if !node.Conflict {
			continue
		}
		for id := node.ID; id != 0 && !protected[id]; id = parents[id] {
			protected[id] = true
		}
	}
	var removed []int64
	for id := range gone {
		if !protected[id] {
			removed = append(removed, id)
		}
	}
	result.RemoteRemovedItems = len(removed)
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
	// Same tombstone a directory refresh writes for a clean entry that the
	// remote listing no longer contains. Every descendant is in the set too.
	// Their cached bytes are released as well: recovery can remove many
	// entries at once, and unreachable content would still count as used.
	for _, id := range removed {
		if _, err = tx.ExecContext(ctx, `UPDATE nodes SET deleted=1,complete=dir WHERE id=?`, id); err != nil {
			return result, err
		}
		if _, err = tx.ExecContext(ctx, `DELETE FROM ranges WHERE node=?`, id); err != nil {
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
	for _, id := range removed {
		if err := os.Remove(s.content(id)); err != nil && !errors.Is(err, os.ErrNotExist) {
			log.Printf("共享目录恢复后未能删除已移除项目的缓存 node=%d", id)
		}
	}
	if result.RemoteUpdatedFiles > 0 {
		log.Printf("共享目录恢复：远端已更新 %d 个已缓存文件，旧缓存已作废并将重新下载", result.RemoteUpdatedFiles)
	}
	if result.RemoteRemovedItems > 0 {
		log.Printf("共享目录恢复：远端已删除 %d 个已缓存项目，本机目录已同步移除", result.RemoteRemovedItems)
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
// a normal refresh would discard the same cached bytes. The same holds for a
// path the candidate no longer has, or now has with the other type, which is
// reported as missing. Bytes that differ under an unchanged version still fail.
func verifySharedTarget(ctx context.Context, candidate remote.Backend, target sharedVerificationTarget) (SharedDirectoryVerification, *remote.Version, bool, error) {
	var result SharedDirectoryVerification
	if err := ctx.Err(); err != nil {
		return result, nil, false, err
	}
	node := target.node
	before, err := candidate.Stat(ctx, target.name)
	if err != nil {
		if missingRemoteEntry(err) {
			return result, nil, true, nil
		}
		return result, nil, false, err
	}
	if !before.Exists || before.IsDir != node.Dir {
		return result, nil, true, nil
	}
	if node.Dir {
		return result, nil, false, nil
	}
	if node.Base.Exists && !node.Base.IsDir && !sameVersion(node.Base, before) {
		return result, &before, false, nil
	}
	if node.Size < 0 || before.Size != node.Size {
		return result, nil, false, ErrRebindContentMismatch
	}
	if !node.Complete && (!node.Base.Exists || node.Base.Size != before.Size || !sameVersion(node.Base, before)) {
		return result, nil, false, ErrRebindContentMismatch
	}
	if len(target.spans) > 0 {
		file, err := os.Open(target.content)
		// Empty files need no materialized cache file, but still get remote
		// zero-byte reads and metadata verification. They provide no byte proof.
		if err != nil && !(node.Complete && node.Size == 0 && errors.Is(err, os.ErrNotExist)) {
			return result, nil, false, errRebindLocalCache
		}
		if file != nil {
			info, statErr := file.Stat()
			if statErr != nil || !info.Mode().IsRegular() || (node.Complete && info.Size() != node.Size) {
				file.Close()
				return result, nil, false, errRebindLocalCache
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
			if missingRemoteEntry(err) {
				// Removed between the first Stat and the read.
				return SharedDirectoryVerification{}, nil, true, nil
			}
			return result, nil, false, err
		}
		result.VerifiedFiles = 1
		result.VerifiedBytes = verified
	}
	after, err := candidate.Stat(ctx, target.name)
	if err != nil {
		if missingRemoteEntry(err) {
			return SharedDirectoryVerification{}, nil, true, nil
		}
		return result, nil, false, err
	}
	if before != after {
		return result, nil, false, errRebindChangedDuringCheck
	}
	return result, nil, false, nil
}

func sharedParent(name string) string {
	if index := strings.LastIndexByte(name, '/'); index >= 0 {
		return name[:index]
	}
	return ""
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
			return errRebindChangedDuringCheck
		}
	}
	err = reader.Close()
	reader = nil
	if err != nil {
		return fmt.Errorf("close verified read: %w", err)
	}
	return nil
}
