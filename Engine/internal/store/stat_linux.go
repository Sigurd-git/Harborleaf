package store

import "syscall"

func setFileAttributes(v *syscall.Stat_t, f fileInfo) {
	v.Mtim = syscall.NsecToTimespec(f.node.Mtime)
	v.Ctim = v.Mtim
	v.Atim = v.Mtim
	v.Mode = uint32(f.Mode())
}
