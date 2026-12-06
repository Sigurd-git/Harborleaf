package store

import (
	"os"
	"path/filepath"
	"syscall"

	"golang.org/x/sys/windows"
)

func lockStore(file *os.File) error {
	var lock windows.Overlapped
	return windows.LockFileEx(windows.Handle(file.Fd()), windows.LOCKFILE_EXCLUSIVE_LOCK|windows.LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &lock)
}

func diskUsage(path string) (total, free uint64, err error) {
	name, err := windows.UTF16PtrFromString(path)
	if err == nil {
		err = windows.GetDiskFreeSpaceEx(name, &free, &total, nil)
	}
	return total, free, err
}

func allocatedBytes(info os.FileInfo, _ int64) int64 { return info.Size() }
func (f fileInfo) Sys() any                          { return nil }

// Windows cannot flush a directory handle. Callers flush content before
// committing the SQLite journal and use a write-through move for replacement.
func syncDirectory(string) error { return nil }

func replaceFile(source, destination string) error {
	from, err := windows.UTF16PtrFromString(source)
	if err != nil {
		return err
	}
	to, err := windows.UTF16PtrFromString(destination)
	if err != nil {
		return err
	}
	return windows.MoveFileEx(from, to, windows.MOVEFILE_REPLACE_EXISTING|windows.MOVEFILE_WRITE_THROUGH)
}

func resolveLocalDestination(path string) (string, error) { return filepath.EvalSymlinks(path) }

func requireLocalDestination(dir *os.File) error {
	name := make([]uint16, 32768)
	length, err := windows.GetFinalPathNameByHandle(windows.Handle(dir.Fd()), &name[0], uint32(len(name)), 0)
	if err != nil {
		return err
	}
	if length == 0 || length >= uint32(len(name)) {
		return syscall.EINVAL
	}
	volume := filepath.VolumeName(windows.UTF16ToString(name[:length]))
	root, err := windows.UTF16PtrFromString(volume + `\`)
	if err != nil || volume == "" {
		return syscall.EINVAL
	}
	if drive := windows.GetDriveType(root); drive != windows.DRIVE_FIXED && drive != windows.DRIVE_REMOVABLE {
		return syscall.EINVAL
	}
	// A WinFsp drive may also identify itself as fixed. Keep recovery output
	// on a native filesystem so it never re-enters a mounted Harborleaf store.
	var filesystem [32]uint16
	if err := windows.GetVolumeInformationByHandle(windows.Handle(dir.Fd()), nil, 0, nil, nil, nil, &filesystem[0], uint32(len(filesystem))); err != nil {
		return err
	}
	switch windows.UTF16ToString(filesystem[:]) {
	case "NTFS", "ReFS", "exFAT", "FAT32", "FAT":
		return nil
	default:
		return syscall.EINVAL
	}
}
