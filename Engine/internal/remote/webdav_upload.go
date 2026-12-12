package remote

import (
	"context"
	"errors"
	"io"
)

// DAV If-Match applies to the request URI, not MOVE's Destination. Probe the
// separate RFC 4918 tagged If header read-only before claiming destination CAS.
func (b *webDAV) destinationConditions(ctx context.Context, name, etag string) error {
	if state := b.destinationConditional.Load(); state != 0 {
		if state == 2 || b.allowUnconditionalWrites {
			return nil
		}
		return ErrUnsupported
	}
	select {
	case b.destinationProbeGate <- struct{}{}:
	case <-ctx.Done():
		return remoteError("probe destination conditions", ctx.Err())
	}
	defer func() { <-b.destinationProbeGate }()
	if state := b.destinationConditional.Load(); state != 0 {
		if state == 2 || b.allowUnconditionalWrites {
			return nil
		}
		return ErrUnsupported
	}
	target, err := b.target(name, false)
	if err != nil {
		return err
	}
	probe := `"harborleaf-destination-probe"`
	if probe == etag {
		probe = `"harborleaf-destination-probe-2"`
	}
	value := "<" + target.String() + "> ([" + probe + "])"
	status, err := b.readOnlyCondition(ctx, "HEAD", target, "If", value)
	if err != nil {
		return err
	}
	if status == 405 || status == 501 {
		status, err = b.readOnlyCondition(ctx, "PROPFIND", target, "If", value)
		if err != nil {
			return err
		}
	}
	if status == 412 {
		b.destinationConditional.Store(2)
		return nil
	}
	if status >= 200 && status < 300 || status == 405 || status == 501 {
		b.destinationConditional.Store(-1)
		b.conditional.Store(-1)
		if b.allowUnconditionalWrites {
			return nil
		}
		return ErrUnsupported
	}
	return statusError("probe destination conditions", status)
}

func (b *webDAV) checkUploadExpected(ctx context.Context, name string, expected *Version) error {
	actual, err := b.Stat(ctx, name)
	if errors.Is(err, ErrNotFound) {
		if expected == nil || !expected.Exists {
			return nil
		}
		return ErrConflict
	}
	if err != nil {
		return err
	}
	if actual.IsDir {
		return ErrConflict
	}
	if expected == nil {
		return nil
	}
	if !expected.Exists || expected.IsDir || expected.Size != actual.Size ||
		(expected.ModTime != 0 && expected.ModTime != actual.ModTime) ||
		(expected.ETag != "" && normalizeETag(expected.ETag) != actual.ETag) {
		return ErrConflict
	}
	return nil
}

// A journal-owned temporary PUT protects the original during body streaming.
// Strong destination conditions use tagged If, after a read-only rejection.
// Weak versions or an explicitly allowed ignoring server still have a metadata
// check-to-MOVE CAS window. Never DELETE the destination or retry ambiguous MOVE.
func (b *webDAV) putStaged(ctx context.Context, name string, input io.Reader, size int64, expected *Version) (Version, error) {
	return b.putStagedAfterPreflight(ctx, name, input, size, expected, false)
}

func (b *webDAV) putStagedAfterPreflight(ctx context.Context, name string, input io.Reader, size int64, expected *Version, preflighted bool) (Version, error) {
	name, err := relativePath(name)
	if err != nil {
		return Version{}, err
	}
	if name == "" || reservedUpload(name) || size < -1 || expected != nil && expected.IsDir {
		return Version{}, ErrConflict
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
		if err := b.checkUploadExpected(ctx, name, expected); err != nil {
			return Version{}, err
		}
	}
	replacing := expected != nil && expected.Exists
	if replacing && b.moveCannotReplace.Load() {
		return b.putContent(ctx, name, input, size, expected, false)
	}
	if replacing && strongETag(normalizeETag(expected.ETag)) {
		if err := b.destinationConditions(ctx, name, normalizeETag(expected.ETag)); err != nil {
			return Version{}, err
		}
	}
	staged, err := b.putTemporary(ctx, temporary, input, size)
	if err != nil {
		return Version{}, err
	}
	// A final server condition subsumes the second metadata check, including
	// changes while streaming. Ignoring/weak servers retain the post-PUT check.
	commitCondition := expected != nil && b.Conditional() && (!expected.Exists || strongETag(normalizeETag(expected.ETag)) && b.destinationConditional.Load() == 2)
	if !commitCondition {
		if err := b.checkUploadExpected(ctx, name, expected); err != nil {
			return Version{}, err
		}
	}
	source, err := b.target(temporary, false)
	if err != nil {
		return Version{}, err
	}
	destination, err := b.target(name, false)
	if err != nil {
		return Version{}, err
	}
	request, err := b.request(ctx, "MOVE", source, nil)
	if err != nil {
		return Version{}, err
	}
	request.Header.Set("Destination", destination.String())
	request.Header.Set("Overwrite", "T")
	if expected != nil && !expected.Exists {
		request.Header.Set("Overwrite", "F")
	}
	if expected != nil && expected.Exists && strongETag(normalizeETag(expected.ETag)) && b.destinationConditional.Load() == 2 {
		request.Header.Set("If", "<"+destination.String()+"> (["+normalizeETag(expected.ETag)+"])")
	}
	if err := b.conditions(ctx, request, temporary, &staged); err != nil {
		return Version{}, err
	}
	response, err := b.mutation(request)
	if replacing && errors.Is(err, ErrUnsupported) {
		b.moveCannotReplace.Store(true)
		return b.replaceFromTemporary(ctx, name, temporary, staged, expected)
	}
	if err != nil {
		return Version{}, err
	}
	version, err := b.Stat(ctx, name)
	if err != nil {
		return Version{}, err
	}
	if version.IsDir || version.Size != staged.Size ||
		(normalizeETag(response.Header.Get("ETag")) != "" && normalizeETag(response.Header.Get("ETag")) != version.ETag) {
		return Version{}, ErrConflict
	}
	return version, nil
}

// replaceFromTemporary finishes a replacement after the server refused to MOVE
// the staged bytes onto the existing destination. The refused MOVE left the
// destination untouched, so recheck it and PUT the staged bytes directly. The
// check-to-PUT window is the same one allow_unconditional_writes accepts.
func (b *webDAV) replaceFromTemporary(ctx context.Context, name, temporary string, staged Version, expected *Version) (Version, error) {
	if err := b.checkUploadExpected(ctx, name, expected); err != nil {
		return Version{}, err
	}
	reader, err := b.Open(ctx, temporary, 0, -1)
	if err != nil {
		return Version{}, err
	}
	version, err := b.putContent(ctx, name, reader, staged.Size, expected, false)
	_ = reader.Close()
	if err != nil {
		return Version{}, err
	}
	// The temporary belongs to this operation. A failed cleanup leaves only a
	// hidden sibling, which a retry of the same operation would overwrite.
	_ = b.Delete(ctx, temporary, &staged)
	return version, nil
}
