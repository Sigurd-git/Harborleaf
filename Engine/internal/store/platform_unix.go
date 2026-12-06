//go:build darwin || linux

package store

import (
	"os"
	"syscall"
)

func lockStore(file *os.File) error {
	return syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
}

func diskUsage(path string) (total, free uint64, err error) {
	var stat syscall.Statfs_t
	if err = syscall.Statfs(path, &stat); err != nil {
		return 0, 0, err
	}
	return stat.Blocks * uint64(stat.Bsize), stat.Bavail * uint64(stat.Bsize), nil
}

func allocatedBytes(info os.FileInfo, fallback int64) int64 {
	if stat, ok := info.Sys().(*syscall.Stat_t); ok {
		return stat.Blocks * 512
	}
	return fallback
}

func (f fileInfo) Sys() any {
	stat := &syscall.Stat_t{Ino: uint64(f.node.ID), Uid: uint32(os.Getuid()), Gid: uint32(os.Getgid()), Nlink: 1, Size: f.Size()}
	setFileAttributes(stat, f)
	return stat
}

func syncDirectory(path string) error {
	dir, err := os.Open(path)
	if err != nil {
		return err
	}
	defer dir.Close()
	return dir.Sync()
}

func replaceFile(source, destination string) error {
	return os.Rename(source, destination)
}
