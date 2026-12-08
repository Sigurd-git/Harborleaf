package remote

import (
	"context"
	"errors"
	"io"
	"path"
	"strings"
	"time"

	"github.com/rclone/rclone/fs/object"
)

// ErrArchiveUploadSize indicates that a completed upload reported the wrong size.
var ErrArchiveUploadSize = errors.New("staged archive size does not match")

// StageArchiveUpload writes an operation-owned file outside the archive's
// published names. The archive reads it back before calling ordinary Move.
// Standard SFTP RENAME suffices because neither path replaces another file.
func StageArchiveUpload(ctx context.Context, backend Backend, name string, input io.Reader, size int64) (Version, error) {
	name, err := relativePath(name)
	if err != nil || !strings.HasPrefix(path.Base(name), "pending-") || size <= 0 {
		return Version{}, ErrConflict
	}
	if dav, ok := backend.(*webDAV); ok {
		return dav.putContent(ctx, name, input, size, &Version{}, true)
	}
	b, ok := backend.(*rcloneBackend)
	if !ok {
		return Version{}, ErrUnsupported
	}
	if err := b.checkSSHIdentity(ctx); err != nil {
		return Version{}, err
	}
	if err := b.checkExpected(ctx, name, &Version{}); err != nil {
		return Version{}, err
	}
	info := object.NewStaticObjectInfo(name, time.Now(), size, true, nil, b.filesystem)
	entry, err := b.filesystem.Put(ctx, input, info)
	if err != nil {
		return Version{}, remoteError("stage archive", err)
	}
	if entry == nil || entry.Remote() != name {
		return Version{}, ErrArchiveUploadSize
	}
	if entry.Size() != size {
		_ = entry.Remove(ctx)
		return Version{}, ErrArchiveUploadSize
	}
	return rcloneVersion(ctx, entry), nil
}
