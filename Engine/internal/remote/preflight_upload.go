package remote

import (
	"context"
	"io"
)

// PreflightUploader avoids repeating a baseline read immediately after the
// durable sync worker has checked the same target, including weak-version
// hashes. Implementations still protect the final commit and audit its result.
// Ordinary callers must use Backend.Put, which performs its own preflight.
type PreflightUploader interface {
	PutPreflighted(context.Context, string, io.Reader, int64, *Version) (Version, error)
}

func (b *webDAV) PutPreflighted(ctx context.Context, name string, input io.Reader, size int64, expected *Version) (Version, error) {
	if _, supplied := ctx.Value(operationIDKey{}).(string); !supplied {
		return Version{}, ErrUnsupported
	}
	return b.putStagedAfterPreflight(ctx, name, input, size, expected, true)
}

func (b *rcloneBackend) PutPreflighted(ctx context.Context, name string, input io.Reader, size int64, expected *Version) (Version, error) {
	if _, supplied := ctx.Value(operationIDKey{}).(string); !supplied {
		return Version{}, ErrUnsupported
	}
	// The store just checked this target, including the small-file hash. The
	// post-stream comparison on the commit connection remains mandatory.
	return b.putAfterPreflight(ctx, name, input, size, expected, true)
}
