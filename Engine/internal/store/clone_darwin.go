package store

import (
	"errors"
	"golang.org/x/sys/unix"
	"io"
	"os"
)

// APFS snapshots share unchanged blocks. A small edit to a large cached file
// therefore copies only the edited extents, while the uploader owns an immutable
// file. Other volumes use the same bounded streaming fallback.
func baseSnapshot(source, destination string) (*os.File, error) {
	if err := os.Remove(destination); err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	err := unix.Clonefile(source, destination, unix.CLONE_NOFOLLOW)
	if err == nil {
		return os.OpenFile(destination, os.O_RDWR, 0600)
	}
	if !errors.Is(err, os.ErrNotExist) && !errors.Is(err, unix.ENOTSUP) && !errors.Is(err, unix.EXDEV) && !errors.Is(err, unix.ENOSYS) && !errors.Is(err, unix.EINVAL) {
		return nil, err
	}
	target, err := os.OpenFile(destination, os.O_CREATE|os.O_EXCL|os.O_RDWR, 0600)
	if err != nil {
		return nil, err
	}
	base, err := os.Open(source)
	if errors.Is(err, os.ErrNotExist) {
		return target, nil
	}
	if err == nil {
		_, err = io.CopyBuffer(target, base, make([]byte, 256<<10))
		base.Close()
	}
	if err != nil {
		target.Close()
		return nil, err
	}
	return target, nil
}
