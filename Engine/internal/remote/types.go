package remote

import (
	"context"
	"errors"
	"io"
)

var (
	ErrNotFound        = errors.New("remote entry does not exist")
	ErrConflict        = errors.New("remote entry changed")
	ErrOffline         = errors.New("remote is unavailable")
	ErrUnsupported     = errors.New("remote operation is unsupported")
	ErrIdentityChanged = errors.New("SSH effective target changed; offline replay is paused")
)

// ModTime uses Unix nanoseconds. Hash is a locally verified SHA-256, never an
// assumed server checksum. Empty ETags are deliberately not treated as versions.
type Version struct {
	Exists  bool   `json:"exists"`
	IsDir   bool   `json:"isDir"`
	Size    int64  `json:"size"`
	ModTime int64  `json:"modTime"`
	ETag    string `json:"etag,omitempty"`
	Hash    string `json:"hash,omitempty"`
}

type Entry struct {
	Path string `json:"path"`
	Version
}

// ReadVerifier checks the current remote pathname on the open reader's own
// session, under the context supplied to Open. Call it before closing the reader.
// It must observe pathname replacement, not just attributes of the open handle.
type ReadVerifier interface {
	CurrentVersion() (Version, error)
}

type Config struct {
	Kind    string            `json:"kind"`
	Name    string            `json:"name"`
	Root    string            `json:"root"`
	Options map[string]string `json:"options"`
	// SSHIdentity contains the original ssh -G values, before target pinning.
	// Repeated identityfile/certificatefile values are joined with newlines.
	SSHIdentity map[string]string `json:"sshIdentity,omitempty"`
}

// Paths are relative to the configured root and retain their exact spelling.
// expected==nil means an explicitly unconditional operation; Exists==false
// requests creation without overwriting an existing entry where supported.
type Backend interface {
	List(context.Context, string) ([]Entry, error)
	Stat(context.Context, string) (Version, error)
	Open(context.Context, string, int64, int64) (io.ReadCloser, error)
	Put(context.Context, string, io.Reader, int64, *Version) (Version, error)
	Mkdir(context.Context, string) error
	Move(context.Context, string, string, *Version) error
	Delete(context.Context, string, *Version) error
	Conditional() bool
	Close() error
}
