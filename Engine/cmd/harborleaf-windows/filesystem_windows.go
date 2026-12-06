package main

import (
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"

	"github.com/Sigurd-git/harborleaf/engine/internal/store"
	"github.com/go-git/go-billy/v5"
	"github.com/winfsp/cgofuse/fuse"
	"golang.org/x/sys/windows"
)

const noHandle = ^uint64(0)

type openFile struct {
	mu   sync.Mutex
	file billy.File
}

type driveFS struct {
	fuse.FileSystemBase
	store    *store.Store
	ready    chan struct{}
	mu       sync.Mutex
	files    map[uint64]*openFile
	next     uint64
	stopping bool
	readOnly bool
}

func (fs *driveFS) Init() { close(fs.ready) }

func (fs *driveFS) Destroy() {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	for id, f := range fs.files {
		_ = f.file.Close()
		delete(fs.files, id)
	}
}

func filesystemError(err error) int {
	switch {
	case err == nil:
		return 0
	case errors.Is(err, store.ErrNeedsNetwork), errors.Is(err, store.ErrIdentity):
		return -fuse.EIO
	case errors.Is(err, os.ErrNotExist):
		return -fuse.ENOENT
	case errors.Is(err, os.ErrExist):
		return -fuse.EEXIST
	case errors.Is(err, os.ErrPermission):
		return -fuse.EACCES
	case errors.Is(err, os.ErrInvalid), errors.Is(err, syscall.EINVAL):
		return -fuse.EINVAL
	case errors.Is(err, syscall.EROFS):
		return -fuse.EROFS
	case errors.Is(err, syscall.ENOTDIR):
		return -fuse.ENOTDIR
	case errors.Is(err, syscall.EISDIR):
		return -fuse.EISDIR
	case errors.Is(err, syscall.ENOTEMPTY):
		return -fuse.ENOTEMPTY
	case errors.Is(err, syscall.EBUSY):
		return -fuse.EBUSY
	case errors.Is(err, syscall.ENOSPC), errors.Is(err, windows.ERROR_DISK_FULL):
		return -fuse.ENOSPC
	default:
		return -fuse.EIO
	}
}

func windowsName(name string) bool {
	return name != "" && name != "." && name != ".." && filepath.IsLocal(name) &&
		!strings.ContainsAny(name, "/\\:*?\"<>|\x00") && !strings.HasSuffix(name, ".") &&
		!strings.HasSuffix(name, " ") && strings.IndexFunc(name, func(r rune) bool { return r < 32 }) == -1
}

func drivePath(name string) (string, error) {
	name = strings.TrimPrefix(name, "/")
	if name == "" {
		return "", nil
	}
	for _, part := range strings.Split(name, "/") {
		if !windowsName(part) {
			return "", os.ErrInvalid
		}
	}
	return name, nil
}

func (fs *driveFS) Getattr(name string, stat *fuse.Stat_t, _ uint64) int {
	name, err := drivePath(name)
	if err != nil {
		return filesystemError(err)
	}
	info, err := fs.store.Stat(name)
	if err != nil {
		return filesystemError(err)
	}
	fs.attributes(stat, info)
	return 0
}

func (fs *driveFS) attributes(stat *fuse.Stat_t, info os.FileInfo) {
	stat.Mode = fuse.S_IFREG | 0600
	stat.Nlink = 1
	if info.IsDir() {
		stat.Mode = fuse.S_IFDIR | 0700
		stat.Nlink = 2
	}
	if fs.readOnly {
		stat.Mode &^= 0222
	}
	stat.Ino = info.(interface{ PersistentNodeID() uint64 }).PersistentNodeID()
	stat.Size = info.Size()
	stat.Mtim = fuse.NewTimespec(info.ModTime())
	stat.Atim, stat.Ctim, stat.Birthtim = stat.Mtim, stat.Mtim, stat.Mtim
}

func (fs *driveFS) Statfs(_ string, stat *fuse.Statfs_t) int {
	total, free, err := fs.store.Usage()
	if err != nil {
		return filesystemError(err)
	}
	const unit = 4096
	stat.Bsize, stat.Frsize, stat.Namemax = unit, unit, 255
	stat.Blocks, stat.Bfree, stat.Bavail = total/unit, free/unit, free/unit
	return 0
}

func (fs *driveFS) Opendir(name string) (int, uint64) {
	var stat fuse.Stat_t
	if code := fs.Getattr(name, &stat, noHandle); code != 0 {
		return code, noHandle
	}
	if stat.Mode&fuse.S_IFMT != fuse.S_IFDIR {
		return -fuse.ENOTDIR, noHandle
	}
	return 0, noHandle
}

func (fs *driveFS) Readdir(name string, fill func(string, *fuse.Stat_t, int64) bool, _ int64, _ uint64) int {
	name, err := drivePath(name)
	if err != nil {
		return filesystemError(err)
	}
	entries, err := fs.store.ReadDir(name)
	if err != nil {
		return filesystemError(err)
	}
	if !fill(".", nil, 0) || !fill("..", nil, 0) {
		return 0
	}
	for _, entry := range entries {
		if !windowsName(entry.Name()) {
			continue
		}
		var stat fuse.Stat_t
		fs.attributes(&stat, entry)
		if !fill(entry.Name(), &stat, 0) {
			break
		}
	}
	return 0
}

func (fs *driveFS) Releasedir(string, uint64) int { return 0 }

func (fs *driveFS) Mkdir(name string, _ uint32) int {
	if fs.readOnly {
		return -fuse.EROFS
	}
	name, err := drivePath(name)
	if err != nil {
		return filesystemError(err)
	}
	if _, err = fs.store.Stat(name); err == nil {
		return -fuse.EEXIST
	} else if !errors.Is(err, os.ErrNotExist) {
		return filesystemError(err)
	}
	return filesystemError(fs.store.MkdirAll(name, 0700))
}

func (fs *driveFS) Unlink(name string) int { return fs.remove(name, false) }
func (fs *driveFS) Rmdir(name string) int  { return fs.remove(name, true) }

func (fs *driveFS) remove(name string, directory bool) int {
	name, err := drivePath(name)
	if err != nil {
		return filesystemError(err)
	}
	info, err := fs.store.Stat(name)
	if err != nil {
		return filesystemError(err)
	}
	if info.IsDir() && !directory {
		return -fuse.EISDIR
	}
	if !info.IsDir() && directory {
		return -fuse.ENOTDIR
	}
	return filesystemError(fs.store.Remove(name))
}

func (fs *driveFS) Rename(from, to string) int {
	from, err := drivePath(from)
	if err != nil {
		return filesystemError(err)
	}
	to, err = drivePath(to)
	if err != nil {
		return filesystemError(err)
	}
	return filesystemError(fs.store.Rename(from, to))
}

func (fs *driveFS) Utimens(name string, times []fuse.Timespec) int {
	name, err := drivePath(name)
	if err != nil {
		return filesystemError(err)
	}
	if len(times) != 2 {
		return -fuse.EINVAL
	}
	return filesystemError(fs.store.Chtimes(name, times[0].Time(), times[1].Time()))
}

func (fs *driveFS) Create(name string, flags int, _ uint32) (int, uint64) {
	return fs.open(name, flags|fuse.O_CREAT)
}

func (fs *driveFS) Open(name string, flags int) (int, uint64) { return fs.open(name, flags) }

func (fs *driveFS) open(name string, flags int) (int, uint64) {
	name, err := drivePath(name)
	if err != nil {
		return filesystemError(err), noHandle
	}
	var mode int
	switch flags & fuse.O_ACCMODE {
	case fuse.O_WRONLY:
		mode = os.O_WRONLY
	case fuse.O_RDWR:
		mode = os.O_RDWR
	default:
		mode = os.O_RDONLY
	}
	if flags&fuse.O_CREAT != 0 {
		mode |= os.O_CREATE
	}
	if flags&fuse.O_EXCL != 0 {
		mode |= os.O_EXCL
	}
	if flags&fuse.O_TRUNC != 0 {
		mode |= os.O_TRUNC
	}

	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.stopping {
		return -fuse.EBUSY, noHandle
	}
	file, err := fs.store.OpenFile(name, mode, 0600)
	if err != nil {
		return filesystemError(err), noHandle
	}
	fs.next++
	fs.files[fs.next] = &openFile{file: file}
	return 0, fs.next
}

func (fs *driveFS) handle(id uint64) *openFile {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	return fs.files[id]
}

func (fs *driveFS) Read(_ string, buffer []byte, offset int64, id uint64) int {
	file := fs.handle(id)
	if file == nil {
		return -fuse.EBADF
	}
	n, err := file.file.ReadAt(buffer, offset)
	if err != nil && n == 0 && !errors.Is(err, io.EOF) {
		return filesystemError(err)
	}
	return n
}

func (fs *driveFS) Write(_ string, buffer []byte, offset int64, id uint64) int {
	file := fs.handle(id)
	if file == nil {
		return -fuse.EBADF
	}
	file.mu.Lock()
	defer file.mu.Unlock()
	if _, err := file.file.Seek(offset, io.SeekStart); err != nil {
		return filesystemError(err)
	}
	n, err := file.file.Write(buffer)
	if err != nil && n == 0 {
		return filesystemError(err)
	}
	return n
}

func (fs *driveFS) Truncate(name string, size int64, id uint64) int {
	if id != noHandle {
		file := fs.handle(id)
		if file == nil {
			return -fuse.EBADF
		}
		return filesystemError(file.file.Truncate(size))
	}
	name, err := drivePath(name)
	if err != nil {
		return filesystemError(err)
	}
	if size == 0 {
		file, err := fs.store.OpenFile(name, os.O_WRONLY|os.O_TRUNC, 0600)
		if err != nil {
			return filesystemError(err)
		}
		return filesystemError(file.Close())
	}
	file, err := fs.store.OpenFile(name, os.O_WRONLY, 0600)
	if err != nil {
		return filesystemError(err)
	}
	return filesystemError(errors.Join(file.Truncate(size), file.Close()))
}

// Each successful Write / Truncate has already committed its SQLite journal.
func (fs *driveFS) Flush(string, uint64) int       { return 0 }
func (fs *driveFS) Fsync(string, bool, uint64) int { return filesystemError(fs.store.Flush()) }

func (fs *driveFS) Release(_ string, id uint64) int {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	file := fs.files[id]
	if file == nil {
		return -fuse.EBADF
	}
	delete(fs.files, id)
	return filesystemError(file.file.Close())
}
