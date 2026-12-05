package nfsserver

import (
	"os"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/go-git/go-billy/v5"
	"github.com/willscott/go-nfs/file"
)

// cleanPath interprets all paths inside the virtual root. Check traversal
// before cleaning so Join cannot silently erase an attempt to cross the root.
// Names retain their original Unicode spelling and case.
func cleanPath(elements ...string) (string, error) {
	components := make([]string, 0)
	for _, element := range elements {
		if strings.ContainsRune(element, 0) {
			return "", os.ErrInvalid
		}
		for _, component := range strings.Split(element, "/") {
			switch component {
			case "", ".":
			case "..":
				if len(components) == 0 {
					return "", billy.ErrCrossedBoundary
				}
				components = components[:len(components)-1]
			default:
				components = append(components, component)
			}
		}
	}
	return "/" + strings.Join(components, "/"), nil
}

// filesystem guards RPC paths/mutations and supplies persistent inode numbers
// even when the underlying billy implementation has no useful FileInfo.Sys().
type filesystem struct {
	billy.Filesystem
	identity    IdentityFS
	readOnly    bool
	directoryMu sync.Mutex
	directory   *preparedDirectory
}

type directoryRevisionFS interface {
	CachedDirectoryRevision(string) (uint64, uint64, error)
}

// One immutable prepared listing, bounded like Store's directory cache. Each
// reuse asks the Store for its current token, including pending SQL mutations.
type preparedDirectory struct {
	path                   string
	id, revision, verifier uint64
	entries                []os.FileInfo
}

func (f *filesystem) cachedDirectory(name string) *preparedDirectory {
	revisions, ok := f.Filesystem.(directoryRevisionFS)
	if !ok {
		return nil
	}
	id, revision, err := revisions.CachedDirectoryRevision(name)
	if err != nil {
		return nil
	}
	f.directoryMu.Lock()
	defer f.directoryMu.Unlock()
	cached := f.directory
	if cached == nil || cached.path != name || cached.id != id || cached.revision != revision {
		return nil
	}
	return cached
}

var _ billy.Capable = (*filesystem)(nil)

func (f *filesystem) Capabilities() billy.Capability {
	capabilities := billy.Capabilities(f.Filesystem)
	if f.readOnly {
		capabilities &^= billy.WriteCapability | billy.ReadAndWriteCapability | billy.TruncateCapability
	}
	return capabilities
}

func (f *filesystem) writable() error {
	if !billy.CapabilityCheck(f, billy.WriteCapability) {
		return billy.ErrReadOnly
	}
	return nil
}

func (f *filesystem) Join(elements ...string) string {
	virtualPath, err := cleanPath(elements...)
	if err != nil {
		// billy.Join cannot return errors. All subsequent operations reject NUL.
		return "\x00"
	}
	return virtualPath
}

func (f *filesystem) Root() string { return "/" }

func (f *filesystem) Chroot(name string) (billy.Filesystem, error) {
	virtualPath, err := cleanPath(name)
	if err != nil {
		return nil, err
	}
	if virtualPath != "/" {
		return nil, billy.ErrNotSupported
	}
	return f, nil
}

func (f *filesystem) Open(name string) (billy.File, error) {
	return f.OpenFile(name, os.O_RDONLY, 0)
}

func (f *filesystem) OpenFile(name string, flags int, mode os.FileMode) (billy.File, error) {
	if flags&(os.O_WRONLY|os.O_RDWR|os.O_CREATE|os.O_TRUNC|os.O_APPEND) != 0 {
		if err := f.writable(); err != nil {
			return nil, err
		}
	}
	virtualPath, err := cleanPath(name)
	if err != nil {
		return nil, err
	}
	opened, err := f.Filesystem.OpenFile(virtualPath, flags, mode)
	if err != nil {
		return nil, err
	}
	if !billy.CapabilityCheck(f, billy.WriteCapability) {
		return readOnlyFile{File: opened}, nil
	}
	return closingFile{File: opened}, nil
}

func (f *filesystem) Create(name string) (billy.File, error) {
	return f.OpenFile(name, os.O_RDWR|os.O_CREATE|os.O_TRUNC, 0666)
}

func (f *filesystem) TempFile(directory, prefix string) (billy.File, error) {
	if err := f.writable(); err != nil {
		return nil, err
	}
	directory, err := cleanPath(directory)
	if err != nil {
		return nil, err
	}
	if strings.ContainsAny(prefix, "/\x00") {
		return nil, os.ErrInvalid
	}
	return f.Filesystem.TempFile(directory, prefix)
}

func (f *filesystem) Stat(name string) (os.FileInfo, error) {
	return f.stat(name, f.Filesystem.Stat)
}

func (f *filesystem) Lstat(name string) (os.FileInfo, error) {
	return f.stat(name, f.Filesystem.Lstat)
}

func (f *filesystem) stat(name string, stat func(string) (os.FileInfo, error)) (os.FileInfo, error) {
	virtualPath, err := cleanPath(name)
	if err != nil {
		return nil, err
	}
	info, err := stat(virtualPath)
	if err != nil {
		return nil, err
	}
	return f.withIdentity(virtualPath, info)
}

func (f *filesystem) withIdentity(virtualPath string, info os.FileInfo) (os.FileInfo, error) {
	var id uint64
	if stable, ok := info.(interface{ PersistentNodeID() uint64 }); ok {
		// A directory listing already contains persistent IDs. Avoid a fresh
		// namespace lookup for every entry in a large directory.
		id = stable.PersistentNodeID()
		if id == 0 {
			return nil, os.ErrInvalid
		}
		// Defer Sys/ownership extraction until go-nfs emits this entry's page.
		// The cookie verifier needs only names and persistent IDs.
		return nodeInfo{FileInfo: info, id: id}, nil
	} else {
		var err error
		id, err = f.identity.NodeID(virtualPath)
		if err != nil {
			return nil, err
		}
	}
	if id == 0 {
		return nil, os.ErrInvalid
	}
	metadata := identityMetadata(info, id)
	return nodeInfo{FileInfo: info, id: id, metadata: &metadata}, nil
}

func identityMetadata(info os.FileInfo, id uint64) file.FileInfo {
	metadata := file.FileInfo{Nlink: 1}
	if info.IsDir() {
		metadata.Nlink = 2
	}
	if original := file.GetInfo(info); original != nil {
		metadata = *original
	}
	metadata.Fileid = id
	return metadata
}

type nodeInfo struct {
	os.FileInfo
	id       uint64
	metadata *file.FileInfo
}

// go-nfs returns immediately when Seek or Write fails. Closing here releases
// the store's open-file protection even on disk-full and invalid-offset errors.
type closingFile struct{ billy.File }

func (f closingFile) Seek(offset int64, whence int) (int64, error) {
	position, err := f.File.Seek(offset, whence)
	if err != nil {
		_ = f.File.Close()
	}
	return position, err
}
func (f closingFile) Write(data []byte) (int, error) {
	count, err := f.File.Write(data)
	if err != nil {
		_ = f.File.Close()
	}
	return count, err
}

func (info nodeInfo) PersistentNodeID() uint64 { return info.id }
func (info nodeInfo) Sys() any {
	if info.metadata != nil {
		metadata := *info.metadata
		return &metadata
	}
	metadata := identityMetadata(info.FileInfo, info.id)
	return &metadata
}

func (f *filesystem) ReadDir(name string) ([]os.FileInfo, error) {
	directory, err := cleanPath(name)
	if err != nil {
		return nil, err
	}
	if cached := f.cachedDirectory(directory); cached != nil {
		return append([]os.FileInfo{}, cached.entries...), nil
	}
	var directoryID, revision uint64
	revisions, versioned := f.Filesystem.(directoryRevisionFS)
	if versioned {
		directoryID, revision, _ = revisions.CachedDirectoryRevision(directory)
	}
	entries, err := f.Filesystem.ReadDir(directory)
	if err != nil {
		return nil, err
	}
	result := make([]os.FileInfo, len(entries))
	for index, entry := range entries {
		// A billy directory entry must be a single filename.
		if entry.Name() == "." || entry.Name() == ".." || entry.Name() == "" || strings.ContainsAny(entry.Name(), "/\x00") {
			return nil, os.ErrInvalid
		}
		// Store listings already carry persistent identities. Do not clean and
		// allocate a full path for every entry on every READDIR page.
		virtualPath := ""
		if _, stable := entry.(interface{ PersistentNodeID() uint64 }); !stable {
			virtualPath = f.Join(directory, entry.Name())
		}
		result[index], err = f.withIdentity(virtualPath, entry)
		if err != nil {
			return nil, err
		}
	}
	if !sort.SliceIsSorted(result, func(i, j int) bool { return result[i].Name() < result[j].Name() }) {
		sort.Slice(result, func(i, j int) bool { return result[i].Name() < result[j].Name() })
	}
	if versioned && revision != 0 && len(result) <= 16384 {
		// The read and wrapping ran outside Store.mu. Admit the cache only
		// when the same snapshot existed on both sides of that work.
		idAfter, revisionAfter, err := revisions.CachedDirectoryRevision(directory)
		if err == nil && idAfter == directoryID && revisionAfter == revision {
			cached := &preparedDirectory{path: directory, id: directoryID, revision: revision,
				entries: append([]os.FileInfo{}, result...), verifier: directoryVerifier(f.identity.VolumeID(), directoryID, result)}
			f.directoryMu.Lock()
			f.directory = cached
			f.directoryMu.Unlock()
		}
	}
	return result, nil
}

func (f *filesystem) Rename(oldName, newName string) error {
	if err := f.writable(); err != nil {
		return err
	}
	oldPath, err := cleanPath(oldName)
	if err != nil {
		return err
	}
	newPath, err := cleanPath(newName)
	if err != nil {
		return err
	}
	return f.Filesystem.Rename(oldPath, newPath)
}

func (f *filesystem) Remove(name string) error {
	if err := f.writable(); err != nil {
		return err
	}
	virtualPath, err := cleanPath(name)
	if err != nil {
		return err
	}
	return f.Filesystem.Remove(virtualPath)
}

func (f *filesystem) MkdirAll(name string, mode os.FileMode) error {
	if err := f.writable(); err != nil {
		return err
	}
	virtualPath, err := cleanPath(name)
	if err != nil {
		return err
	}
	return f.Filesystem.MkdirAll(virtualPath, mode)
}

func (f *filesystem) Symlink(target, name string) error {
	if err := f.writable(); err != nil {
		return err
	}
	virtualPath, err := cleanPath(name)
	if err != nil {
		return err
	}
	// Relative targets are interpreted from the link's parent. Validation does
	// not rewrite the stored target; actual link resolution belongs to the store.
	parent := virtualPath[:strings.LastIndex(virtualPath, "/")+1]
	if strings.HasPrefix(target, "/") {
		parent = "/"
	}
	if _, err := cleanPath(parent, target); err != nil {
		return err
	}
	return f.Filesystem.Symlink(target, virtualPath)
}

func (f *filesystem) Readlink(name string) (string, error) {
	virtualPath, err := cleanPath(name)
	if err != nil {
		return "", err
	}
	return f.Filesystem.Readlink(virtualPath)
}

type readOnlyFile struct{ billy.File }

func (readOnlyFile) Write([]byte) (int, error) { return 0, billy.ErrReadOnly }
func (readOnlyFile) Truncate(int64) error      { return billy.ErrReadOnly }

// change is only returned for a writable store that actually implements
// billy.Change. Attribute paths receive the same traversal checks as RPC I/O.
type change struct{ billy.Change }

func (c *change) Chmod(name string, mode os.FileMode) error {
	virtualPath, err := cleanPath(name)
	if err != nil {
		return err
	}
	return c.Change.Chmod(virtualPath, mode)
}

func (c *change) Chown(name string, uid, gid int) error {
	virtualPath, err := cleanPath(name)
	if err != nil {
		return err
	}
	return c.Change.Chown(virtualPath, uid, gid)
}

func (c *change) Lchown(name string, uid, gid int) error {
	virtualPath, err := cleanPath(name)
	if err != nil {
		return err
	}
	return c.Change.Lchown(virtualPath, uid, gid)
}

func (c *change) Chtimes(name string, atime, mtime time.Time) error {
	virtualPath, err := cleanPath(name)
	if err != nil {
		return err
	}
	return c.Change.Chtimes(virtualPath, atime, mtime)
}
