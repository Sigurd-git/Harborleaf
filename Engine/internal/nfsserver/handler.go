// Package nfsserver exposes one virtual filesystem over NFSv3.
package nfsserver

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"net"
	"os"
	"strings"

	"github.com/go-git/go-billy/v5"
	nfs "github.com/willscott/go-nfs"
	"github.com/willscott/go-nfs/file"
)

const handleSize = 16 + 8

// IdentityFS supplies persistent identities for absolute virtual paths. IDs must
// survive writes and renames, never be reused after deletion, and be resolvable
// after reopening the store. A deleted ID must return os.ErrNotExist.
type IdentityFS interface {
	NodeID(path string) (uint64, error)
	PathForID(id uint64) (string, error)
	VolumeID() [16]byte
	Usage() (total, free uint64, err error)
}

// Handler has no handle cache: handles are the volume UUID followed by a
// big-endian node ID. The filesystem and identity must describe the same store.
type Handler struct {
	fs         *filesystem
	identity   IdentityFS
	volume     [16]byte
	exportPath string
}

var _ nfs.Handler = (*Handler)(nil)
var _ nfs.CachingHandler = (*Handler)(nil)

// New creates a single-root handler. Both arguments must be non-nil. Writable
// stores must make Write durable before returning: go-nfs reports FILE_SYNC
// after Write/Close and its COMMIT implementation performs no flush.
func New(fs billy.Filesystem, identity IdentityFS, readOnly bool, exportName ...string) *Handler {
	alias := ""
	if len(exportName) == 1 && exportName[0] != "" && validExportName(exportName[0]) {
		alias = "/" + exportName[0]
	}
	return &Handler{
		fs:         &filesystem{Filesystem: fs, identity: identity, readOnly: readOnly},
		identity:   identity,
		volume:     identity.VolumeID(),
		exportPath: alias,
	}
}

// Serve uses the caller's listener (normally 127.0.0.1:0). It does not mount or
// open an OS volume. go-nfs closes the listener when Serve returns.
func Serve(listener net.Listener, fs billy.Filesystem, identity IdentityFS, readOnly bool, exportName ...string) error {
	if listener == nil || fs == nil || identity == nil {
		return fmt.Errorf("nfsserver: listener, filesystem and identity are required")
	}
	if len(exportName) > 1 || (len(exportName) == 1 && !validExportName(exportName[0])) {
		return fmt.Errorf("nfsserver: invalid export name")
	}
	return nfs.Serve(listener, New(fs, identity, readOnly, exportName...))
}

// Mount accepts the virtual root and one configured alias to that same root,
// never a real-volume or subdirectory
// path. AUTH_UNIX is advertised for Darwin; go-nfs does not enforce its UID/GID.
func (h *Handler) Mount(_ context.Context, _ net.Conn, request nfs.MountRequest) (nfs.MountStatus, billy.Filesystem, []nfs.AuthFlavor) {
	path := string(request.Dirpath)
	if path != "/" && (h.exportPath == "" || path != h.exportPath) {
		return nfs.MountStatusErrNoEnt, nil, nil
	}
	return nfs.MountStatusOk, h.fs, []nfs.AuthFlavor{nfs.AuthFlavorUnix, nfs.AuthFlavorNull}
}

func (h *Handler) Change(_ billy.Filesystem) billy.Change {
	if !billy.CapabilityCheck(h.fs, billy.WriteCapability) {
		return nil
	}
	if changer, ok := h.fs.Filesystem.(billy.Change); ok {
		return &change{Change: changer}
	}
	return nil
}

func (h *Handler) FSStat(ctx context.Context, _ billy.Filesystem, stat *nfs.FSStat) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	total, free, err := h.identity.Usage()
	if err != nil {
		return err
	}
	stat.TotalSize = total
	stat.FreeSize = free
	stat.AvailableSize = free
	return nil
}

// ToHandle cannot return an error in the upstream interface. Failure yields an
// empty handle, which FromHandle always rejects as ESTALE.
func (h *Handler) ToHandle(fs billy.Filesystem, components []string) []byte {
	if fs == nil {
		return nil
	}
	virtualPath, err := cleanPath(components...)
	if err != nil {
		return nil
	}
	id, err := h.identity.NodeID(virtualPath)
	if err != nil {
		return nil
	}
	handle := make([]byte, handleSize)
	copy(handle, h.volume[:])
	binary.BigEndian.PutUint64(handle[16:], id)
	return handle
}

func (h *Handler) handleID(handle []byte) (uint64, error) {
	if len(handle) != handleSize || !bytes.Equal(handle[:16], h.volume[:]) {
		return 0, stale(os.ErrInvalid)
	}
	return binary.BigEndian.Uint64(handle[16:]), nil
}

func stale(err error) error {
	return &nfs.NFSStatusError{NFSStatus: nfs.NFSStatusStale, WrappedErr: err}
}

// FromHandle resolves the current path on every call, including after restart
// or a parent-directory rename. No content generation is part of the handle.
func (h *Handler) FromHandle(handle []byte) (billy.Filesystem, []string, error) {
	id, err := h.handleID(handle)
	if err != nil {
		return nil, nil, err
	}
	currentPath, err := h.identity.PathForID(id)
	if err != nil {
		return nil, nil, stale(err)
	}
	currentPath, err = cleanPath(currentPath)
	if err != nil {
		return nil, nil, stale(err)
	}
	if currentPath == "/" {
		return h.fs, []string{}, nil
	}
	return h.fs, strings.Split(strings.TrimPrefix(currentPath, "/"), "/"), nil
}

// InvalidateHandle is intentionally non-destructive. Upstream invokes it after
// both rename and remove; only the store decides whether a node still exists.
func (h *Handler) InvalidateHandle(_ billy.Filesystem, handle []byte) error {
	_, err := h.handleID(handle)
	return err
}

// HandleLimit also bounds upstream READDIR pages. There is no cache to evict;
// a positive large limit avoids a zero/negative limit breaking pagination.
func (h *Handler) HandleLimit() int { return 1 << 20 }

// VerifierFor identifies a directory listing by volume, directory ID and
// sorted entry names/IDs. Unlike the upstream fallback it never hashes a path,
// and replacing an entry with a new node changes the verifier even at the same
// name. go-nfs supplies entries sorted by Name().
func (h *Handler) VerifierFor(directory string, entries []os.FileInfo) uint64 {
	directoryID, err := h.identity.NodeID(directory)
	if err != nil {
		return 0
	}
	return directoryVerifier(h.volume, directoryID, entries)
}

func directoryVerifier(volume [16]byte, directoryID uint64, entries []os.FileInfo) uint64 {
	digest := sha256.New()
	digest.Write(volume[:])
	var encoded [8]byte
	binary.BigEndian.PutUint64(encoded[:], directoryID)
	digest.Write(encoded[:])
	for _, entry := range entries {
		binary.BigEndian.PutUint64(encoded[:], uint64(len(entry.Name())))
		digest.Write(encoded[:])
		digest.Write([]byte(entry.Name()))
		var id uint64
		if stable, ok := entry.(interface{ PersistentNodeID() uint64 }); ok {
			id = stable.PersistentNodeID()
		} else {
			info := file.GetInfo(entry)
			if info == nil {
				return 0
			}
			id = info.Fileid
		}
		binary.BigEndian.PutUint64(encoded[:], id)
		digest.Write(encoded[:])
	}
	verifier := binary.BigEndian.Uint64(digest.Sum(nil)[:8])
	if verifier == 0 {
		return 1 // zero means "no verifier" in go-nfs
	}
	return verifier
}

// Reuse a prepared listing only after Store confirms its immutable revision.
// Generic filesystems still miss; mutations fall back to a fresh verifier and
// go-nfs returns BAD_COOKIE. No TTL can hide a namespace or attribute mutation.
func (h *Handler) DataForVerifier(directory string, verifier uint64) []os.FileInfo {
	if cached := h.fs.cachedDirectory(directory); cached != nil && cached.verifier == verifier {
		return append([]os.FileInfo{}, cached.entries...)
	}
	return nil
}
