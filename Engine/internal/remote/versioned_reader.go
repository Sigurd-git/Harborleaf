package remote

import (
	"context"
	"io"
)

// VersionedReader is optional; Backend remains unchanged. A successful open
// binds the returned bytes to expected using a server-enforced precondition.
// The caller must still read the stream to completion and handle read errors.
// WebDAV requires Conditional() and an existing file with a strong ETag. It
// returns ErrUnsupported without a request otherwise, including when ordinary
// writes have been explicitly allowed on an ignoring server. Callers then use
// their usual Stat-before/Open/Stat-after path.
type VersionedReader interface {
	OpenVersioned(ctx context.Context, path string, offset, length int64, expected *Version) (io.ReadCloser, error)
}

// OpenVersioned neither probes nor stats: the caller has already established
// the capability through a previous Stat/List. Every healthy read is one GET.
func (b *webDAV) OpenVersioned(ctx context.Context, name string, offset, length int64, expected *Version) (io.ReadCloser, error) {
	if expected == nil || !expected.Exists || expected.IsDir || !b.Conditional() {
		return nil, ErrUnsupported
	}
	etag := normalizeETag(expected.ETag)
	if !strongETag(etag) {
		return nil, ErrUnsupported
	}
	return b.open(ctx, name, offset, length, etag)
}

var _ VersionedReader = (*webDAV)(nil)
