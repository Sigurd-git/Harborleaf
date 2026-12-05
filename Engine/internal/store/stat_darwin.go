package store

import "syscall"

func setFileAttributes(v *syscall.Stat_t, f fileInfo) {
	v.Mtimespec = syscall.NsecToTimespec(f.node.Mtime)
	v.Ctimespec = v.Mtimespec
	v.Atimespec = v.Mtimespec
	v.Mode = uint16(f.Mode())
}
