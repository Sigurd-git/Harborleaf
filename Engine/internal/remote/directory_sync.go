package remote

import (
	"context"
	"errors"
)

// ErrSyncTokenInvalid asks the caller to discard this collection's saved token
// and obtain a new full snapshot. It does not imply lack of sync support.
var ErrSyncTokenInvalid = errors.New("remote directory sync token is invalid")

// DirectoryDelta is an atomic, depth-one directory result. Paths use the same
// root-relative spelling as List. Full replaces the direct-child snapshot;
// otherwise Entries upsert current versions and Deleted removes named children.
// In particular, same-name replacement is an upsert, never a delete plus add.
// A directory entry describes that child, not its descendants. Callers must
// retain child contents and refresh each child collection independently.
type DirectoryDelta struct {
	Token   string
	Entries []Entry
	Deleted []string
	Full    bool
}

// DirectorySyncer is optional. An empty token requests a complete snapshot;
// a nonempty token requests changes since that collection's previous snapshot.
// Persist Token only together with successfully reconciling the entire result.
// Errors return no usable partial result. ErrUnsupported falls back to List.
type DirectorySyncer interface {
	SyncDirectory(context.Context, string, string) (DirectoryDelta, error)
}
