package remote

import (
	"context"
	"errors"
	"path"
	"strings"
)

// DirectoryDeleter is optional; Backend remains unchanged. Callers must supply
// an existing-directory baseline and a stable, unique operationID (1..128 ASCII
// letters, digits, '-' or '_'), and retain both unchanged for recovery.
// WebDAV reserves the sibling name .harborleaf-delete-<operationID> for that
// operation. Do not reuse IDs or treat these protected directories as user data.
type DirectoryDeleter interface {
	DeleteDirectory(ctx context.Context, path string, expected *Version, operationID string) error
}

const directoryDeletePrefix = ".harborleaf-delete-"

// The caller may repeat a failed preflight when neither the source nor the
// reserved name was mutated. Once MOVE starts, normal recovery rules apply.
var ErrDirectoryDeleteNotStarted = errors.New("directory removal did not start")

type directoryDeleteOperation struct {
	gate chan struct{}

	source       string
	expected     Version
	protected    Version
	versionKnown bool

	isolated         bool
	moveAttempted    bool
	deleteAttempted  bool
	restoreAttempted bool
	abort            bool
	complete         bool
}

func protectedDirectory(source, operationID string) (string, error) {
	if source == "" || strings.HasPrefix(path.Base(source), directoryDeletePrefix) || len(operationID) == 0 || len(operationID) > 128 {
		return "", ErrConflict
	}
	for _, character := range operationID {
		if !strings.ContainsRune("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-", character) {
			return "", errors.New("invalid directory deletion operation ID")
		}
	}
	parent := path.Dir(source)
	if parent == "." {
		parent = ""
	}
	return path.Join(parent, directoryDeletePrefix+operationID), nil
}

func directoryVersionMatches(actual, expected Version) bool {
	return actual.Exists && actual.IsDir && expected.Exists && expected.IsDir && actual.Size == expected.Size &&
		(expected.ModTime == 0 || actual.ModTime == expected.ModTime) && (expected.ETag == "" || normalizeETag(actual.ETag) == normalizeETag(expected.ETag))
}

func (b *webDAV) directoryState(ctx context.Context, name string) (Version, error) {
	version, err := b.Stat(ctx, name)
	if errors.Is(err, ErrNotFound) {
		return Version{}, nil
	}
	return version, err
}

// DeleteDirectory isolates the collection by MOVE with Overwrite:F, then
// deletes only the verified empty protected collection. It never DELETEs the
// original name, where a third party can create new content after the MOVE.
//
// Empty listings and collection ETags cannot universally close the CAS window:
// DAV does not require an ETag to cover children. A writer targeting the reserved
// protected name between the last check and DELETE can still race. The reserved
// namespace must be exclusive to the operation; Conditional() does not certify
// child-sensitive collection versions. Normal writes to the original name are
// isolated from DELETE, and observed protected content always cancels deletion.
//
// Recovery also works on a new adapter by inspecting the deterministic path.
// If a MOVE changed the collection's identity metadata and its response was
// lost, a new adapter cannot prove ownership and conservatively returns conflict.
// Once both paths vanish there is no durable completion receipt: after an engine
// restart, a recreated empty original with indistinguishable metadata cannot be
// distinguished from the baseline. Sync must persist completion when verified.
func (b *webDAV) DeleteDirectory(ctx context.Context, name string, expected *Version, operationID string) error {
	name, err := relativePath(name)
	if err != nil {
		return err
	}
	guard, err := protectedDirectory(name, operationID)
	if err != nil {
		return err
	}
	if expected == nil || !expected.Exists || !expected.IsDir {
		return ErrConflict
	}
	if err := ctx.Err(); err != nil {
		return remoteError("delete directory", err)
	}
	candidate := &directoryDeleteOperation{gate: make(chan struct{}, 1), source: name, expected: *expected}
	stored, _ := b.directoryDeletes.LoadOrStore(operationID, candidate)
	operation := stored.(*directoryDeleteOperation)
	select {
	case operation.gate <- struct{}{}:
	case <-ctx.Done():
		return remoteError("delete directory", ctx.Err())
	}
	defer func() { <-operation.gate }()
	if operation.source != name || operation.expected != *expected {
		return ErrConflict
	}
	protected, err := b.directoryState(ctx, guard)
	if err != nil {
		if stored == candidate {
			return errors.Join(ErrDirectoryDeleteNotStarted, err)
		}
		return err
	}
	original, err := b.directoryState(ctx, name)
	if err != nil {
		if !protected.Exists && !operation.isolated && !operation.moveAttempted {
			return errors.Join(ErrDirectoryDeleteNotStarted, err)
		}
		return err
	}
	if protected.Exists {
		if !protected.IsDir || operation.complete {
			return ErrConflict
		}
		if !operation.isolated && !directoryVersionMatches(protected, *expected) {
			return ErrConflict
		}
		operation.isolated = true
		if original.Exists {
			operation.abort = true
			return ErrConflict
		}
		return b.finishDirectoryDelete(ctx, name, guard, operation)
	}
	if operation.isolated || operation.deleteAttempted || operation.restoreAttempted || operation.complete {
		if original.Exists || operation.abort || operation.restoreAttempted {
			return ErrConflict
		}
		operation.complete = true
		return nil
	}
	if !original.Exists {
		operation.complete = true
		return nil
	}
	if operation.abort || !directoryVersionMatches(original, *expected) {
		return ErrConflict
	}
	entries, err := b.list(ctx, name, true)
	if err != nil {
		return errors.Join(ErrDirectoryDeleteNotStarted, err)
	}
	if len(entries) != 0 {
		operation.abort = true
		return ErrConflict
	}
	current, err := b.directoryState(ctx, name)
	if err != nil {
		return errors.Join(ErrDirectoryDeleteNotStarted, err)
	}
	if !directoryVersionMatches(current, original) {
		return ErrConflict
	}
	operation.moveAttempted = true
	if err := b.moveProtectedDirectory(ctx, name, guard, current); err != nil {
		if errors.Is(err, ErrConflict) || errors.Is(err, ErrNotFound) || errors.Is(err, ErrUnsupported) {
			operation.abort = true
			return ErrConflict
		}
		return err // An ambiguous response is recovered by inspecting both paths.
	}
	operation.isolated = true
	return b.finishDirectoryDelete(ctx, name, guard, operation)
}

func (b *webDAV) moveProtectedDirectory(ctx context.Context, source, destination string, version Version) error {
	target, err := b.target(source, true)
	if err != nil {
		return err
	}
	dest, err := b.target(destination, true)
	if err != nil {
		return err
	}
	request, err := b.request(ctx, "MOVE", target, nil)
	if err != nil {
		return err
	}
	request.Header.Set("Destination", dest.String())
	request.Header.Set("Overwrite", "F")
	if err := b.conditions(ctx, request, source, &version); err != nil {
		return err
	}
	_, err = b.mutation(request)
	return err
}

func (b *webDAV) finishDirectoryDelete(ctx context.Context, source, guard string, operation *directoryDeleteOperation) error {
	before, err := b.directoryState(ctx, guard)
	if err != nil {
		return err
	}
	if !before.Exists {
		return b.verifyDirectoryDelete(ctx, source, guard, operation)
	}
	if !before.IsDir {
		return ErrConflict
	}
	entries, err := b.list(ctx, guard, true)
	if err != nil {
		if errors.Is(err, ErrNotFound) {
			return b.verifyDirectoryDelete(ctx, source, guard, operation)
		}
		return err
	}
	if len(entries) != 0 || operation.abort || (operation.versionKnown && !directoryVersionMatches(before, operation.protected)) {
		operation.abort = true
		return b.restoreProtectedDirectory(ctx, source, guard, operation)
	}
	operation.protected = before
	operation.versionKnown = true
	current, err := b.directoryState(ctx, guard)
	if err != nil {
		return err
	}
	if !directoryVersionMatches(current, before) {
		operation.abort = true
		return b.restoreProtectedDirectory(ctx, source, guard, operation)
	}
	original, err := b.directoryState(ctx, source)
	if err != nil {
		return err
	}
	if original.Exists {
		operation.abort = true
		return ErrConflict
	}
	// Check again after inspecting the original name, so a newly observed child
	// never goes through to the recursive DAV DELETE.
	entries, err = b.list(ctx, guard, true)
	if err != nil {
		if errors.Is(err, ErrNotFound) {
			return b.verifyDirectoryDelete(ctx, source, guard, operation)
		}
		return err
	}
	if len(entries) != 0 {
		operation.abort = true
		return b.restoreProtectedDirectory(ctx, source, guard, operation)
	}
	latest, err := b.directoryState(ctx, guard)
	if err != nil {
		return err
	}
	if !directoryVersionMatches(latest, current) {
		operation.abort = true
		return b.restoreProtectedDirectory(ctx, source, guard, operation)
	}
	target, err := b.target(guard, true)
	if err != nil {
		return err
	}
	request, err := b.request(ctx, "DELETE", target, nil)
	if err != nil {
		return err
	}
	if err := b.conditions(ctx, request, guard, &latest); err != nil {
		if errors.Is(err, ErrUnsupported) {
			operation.abort = true
			return ErrConflict
		}
		return err
	}
	operation.protected = latest
	operation.deleteAttempted = true
	_, err = b.mutation(request)
	if errors.Is(err, ErrNotFound) {
		return b.verifyDirectoryDelete(ctx, source, guard, operation)
	}
	if errors.Is(err, ErrConflict) {
		operation.abort = true
		return b.restoreProtectedDirectory(ctx, source, guard, operation)
	}
	if err != nil {
		return err
	}
	return b.verifyDirectoryDelete(ctx, source, guard, operation)
}

func (b *webDAV) verifyDirectoryDelete(ctx context.Context, source, guard string, operation *directoryDeleteOperation) error {
	protected, err := b.directoryState(ctx, guard)
	if err != nil {
		return err
	}
	if protected.Exists {
		operation.abort = true
		return ErrConflict
	}
	original, err := b.directoryState(ctx, source)
	if err != nil {
		return err
	}
	if original.Exists {
		operation.abort = true
		return ErrConflict
	}
	if operation.abort || operation.restoreAttempted {
		return ErrConflict
	}
	operation.complete = true
	return nil
}

func (b *webDAV) restoreProtectedDirectory(ctx context.Context, source, guard string, operation *directoryDeleteOperation) error {
	original, err := b.directoryState(ctx, source)
	if err != nil {
		return &operationError{operation: "verify directory restoration", kind: ErrConflict, cause: err}
	}
	if original.Exists {
		return ErrConflict
	}
	version, err := b.directoryState(ctx, guard)
	if err != nil {
		return &operationError{operation: "verify protected directory", kind: ErrConflict, cause: err}
	}
	if !version.Exists || !version.IsDir {
		return ErrConflict
	}
	// Restoring moves all children intact. Check its current state and use the
	// latest strong precondition if available; never overwrite the original name.
	current, err := b.directoryState(ctx, guard)
	if err != nil {
		return &operationError{operation: "verify protected directory", kind: ErrConflict, cause: err}
	}
	if !directoryVersionMatches(current, version) {
		return ErrConflict
	}
	operation.restoreAttempted = true
	err = b.moveProtectedDirectory(ctx, guard, source, current)
	return &operationError{operation: "directory deletion cancelled", kind: ErrConflict, cause: err}
}

var _ DirectoryDeleter = (*webDAV)(nil)
