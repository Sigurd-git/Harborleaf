package store

import (
	"os"
	"path/filepath"
	"strings"
	"syscall"

	"golang.org/x/sys/unix"
)

// Check mount boundaries before inspecting path components: even a metadata
// lookup on a CloudMount/NFS destination could otherwise contact its server.
func resolveLocalDestination(p string) (string, error) {
	count, err := unix.Getfsstat(nil, unix.MNT_NOWAIT)
	if err != nil {
		return "", err
	}
	var mounts []unix.Statfs_t
	for {
		mounts = make([]unix.Statfs_t, count+8)
		count, err = unix.Getfsstat(mounts, unix.MNT_NOWAIT)
		if err != nil {
			return "", err
		}
		if count < len(mounts) {
			mounts = mounts[:count]
			break
		}
	}
	var excluded []string
	for _, fs := range mounts {
		if fs.Flags&unix.MNT_LOCAL == 0 || unix.ByteSliceToString(fs.Fstypename[:]) == "autofs" {
			excluded = append(excluded, unix.ByteSliceToString(fs.Mntonname[:]))
		}
	}
	parts := strings.Split(filepath.Clean(p), "/")
	current := "/"
	links := 0
	for len(parts) > 0 {
		component := parts[0]
		parts = parts[1:]
		if component == "" || component == "." {
			continue
		}
		if component == ".." {
			current = filepath.Dir(current)
			continue
		}
		current = filepath.Join(current, component)
		for _, mount := range excluded {
			if mount != "" && (current == mount || strings.HasPrefix(current, mount+"/")) {
				return "", syscall.EINVAL
			}
		}
		info, err := os.Lstat(current)
		if err != nil {
			return "", err
		}
		if info.Mode()&os.ModeSymlink != 0 {
			if links++; links > 40 {
				return "", syscall.ELOOP
			}
			target, err := os.Readlink(current)
			if err != nil {
				return "", err
			}
			if filepath.IsAbs(target) {
				current = "/"
			} else {
				current = filepath.Dir(current)
			}
			parts = append(strings.Split(target, "/"), parts...)
		}
	}
	return current, nil
}

func requireLocalDestination(dir *os.File) error {
	var fs unix.Statfs_t
	if err := unix.Fstatfs(int(dir.Fd()), &fs); err != nil {
		return err
	}
	if fs.Flags&unix.MNT_LOCAL == 0 {
		return syscall.EINVAL
	}
	return nil
}
