package remote

import (
	"context"
	"io"
	"time"

	"github.com/rclone/rclone/backend/sftp"
	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/object"
)

// Upload only to an operation-owned sibling. rclone FTP/SFTP failure cleanup
// removes that sibling, never the existing destination. After upload, recheck
// the caller's baseline and commit by rename. There is still no metadata CAS:
// a change between that check and rename can be overwritten. Failed/conflicting
// commits retain the hidden temporary object; a retry uploads it again in full,
// rather than trusting an orphan's size or adopting unverified partial content.
func (b *rcloneBackend) Put(ctx context.Context, name string, input io.Reader, size int64, expected *Version) (Version, error) {
	return b.putAfterPreflight(ctx, name, input, size, expected, false)
}

func (b *rcloneBackend) putAfterPreflight(ctx context.Context, name string, input io.Reader, size int64, expected *Version, preflighted bool) (Version, error) {
	if err := b.checkSSHIdentity(ctx); err != nil {
		return Version{}, err
	}
	name, err := relativePath(name)
	if err != nil {
		return Version{}, err
	}
	if name == "" || reservedUpload(name) || size < -1 || (expected != nil && expected.IsDir) {
		return Version{}, ErrConflict
	}
	move := b.filesystem.Features().Move
	if _, isSFTP := b.filesystem.(*sftp.Fs); isSFTP {
		// rclone 1.75.2's non-POSIX SFTP Move removes the destination first.
		// Its private connection API does not expose the negotiated extension.
		// Both native and external SSH use a checked POSIX-only committer.
		move = nil
		if b.sftpCommit != nil {
			move = func(ctx context.Context, source fs.Object, destination string) (fs.Object, error) {
				return b.sftpCommit(ctx, source, destination, expected)
			}
		}
	}
	if move == nil {
		return Version{}, ErrUnsupported
	}
	temporary, err := uploadTemporaryPath(ctx, name)
	if err != nil {
		return Version{}, err
	}
	candidate := make(chan struct{}, 1)
	stored, _ := b.uploadLocks.LoadOrStore(temporary, candidate)
	gate := stored.(chan struct{})
	select {
	case gate <- struct{}{}:
	case <-ctx.Done():
		return Version{}, remoteError("wait for upload", ctx.Err())
	}
	defer func() { <-gate }()
	if !preflighted {
		if err := b.checkExpected(ctx, name, expected); err != nil {
			return Version{}, err
		}
	}
	info := object.NewStaticObjectInfo(temporary, time.Now(), size, true, nil, b.filesystem)
	entry, err := b.filesystem.Put(ctx, input, info)
	if err != nil {
		return Version{}, remoteError("upload temporary file", err)
	}
	if entry == nil || entry.Remote() != temporary || (size >= 0 && entry.Size() != size) {
		return Version{}, remoteError("verify temporary upload", io.ErrUnexpectedEOF)
	}
	// SFTP rechecks on the leased committer immediately before POSIX rename.
	// FTP's Move has no such hook, so preserve its post-upload preflight here.
	if b.sftpPool == nil {
		if err := b.checkExpected(ctx, name, expected); err != nil {
			return Version{}, err
		}
	}
	committed, err := move(ctx, entry, name)
	if err != nil {
		// Rename may have committed despite a lost response. Do not remove either
		// path or repeat rename; the journal's verify phase owns that decision.
		return Version{}, remoteError("commit temporary upload", err)
	}
	if committed == nil {
		return Version{}, remoteError("verify upload commit", io.ErrUnexpectedEOF)
	}
	return rcloneVersion(ctx, committed), nil
}
