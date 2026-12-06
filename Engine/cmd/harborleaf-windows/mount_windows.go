package main

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"sync"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	"github.com/Sigurd-git/harborleaf/engine/internal/store"
	"github.com/winfsp/cgofuse/fuse"
	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

type mount struct {
	drive     string
	fs        *driveFS
	host      *fuse.FileSystemHost
	done      chan struct{}
	failed    bool
	closeOnce sync.Once
	closeErr  error
}

func checkWinFsp() error {
	key, err := registry.OpenKey(registry.LOCAL_MACHINE, `Software\WinFsp`, registry.QUERY_VALUE|registry.WOW64_32KEY)
	if err != nil {
		return uiError("winfsp")
	}
	defer key.Close()
	root, _, err := key.GetStringValue("InstallDir")
	if err != nil || root == "" {
		return uiError("winfsp")
	}
	if _, err = os.Stat(filepath.Join(root, "bin", "winfsp-x86.dll")); err != nil {
		return uiError("winfsp")
	}
	return nil
}

func driveLetter(requested string, occupied uint32) (string, error) {
	if requested != "" {
		if occupied&(1<<(requested[0]-'A')) != 0 {
			return "", uiError("drive_taken")
		}
		return requested + ":", nil
	}
	for letter := byte('Z'); letter >= 'D'; letter-- {
		if occupied&(1<<(letter-'A')) == 0 {
			return string(letter) + ":", nil
		}
	}
	return "", uiError("drive_unavailable")
}

func openStore(root string, p savedProfile) (*store.Store, error) {
	return store.Open(store.Options{
		Path: filepath.Join(root, "volumes", p.ID), Volume: p.ID, Identity: p.target(),
		RemoteKind: p.Protocol, ReadOnly: p.ReadOnly, CacheBytes: 8 << 30,
		DirectoryTTL: time.Minute, Transfers: 4,
	})
}

func prepareMount(root string, p savedProfile, drive string) (*mount, error) {
	config, err := p.remoteConfig()
	if err != nil {
		return nil, err
	}
	local, err := openStore(root, p)
	if err != nil {
		return nil, err
	}
	if err = local.Start(func(ctx context.Context) (remote.Backend, error) { return connectRemote(ctx, config) }); err != nil {
		_ = local.Close()
		return nil, err
	}
	fs := &driveFS{store: local, ready: make(chan struct{}), files: make(map[uint64]*openFile), readOnly: p.ReadOnly}
	host := fuse.NewFileSystemHost(fs)
	host.SetCapReaddirPlus(true)
	m := &mount{drive: drive, fs: fs, host: host, done: make(chan struct{})}
	go m.run(p.ReadOnly)
	return m, nil
}

func connectRemote(ctx context.Context, config remote.Config) (remote.Backend, error) {
	if config.Kind == "sftp" {
		home, err := os.UserHomeDir()
		if err != nil {
			return nil, uiError("host_trust")
		}
		if _, err = os.Stat(filepath.Join(home, ".ssh", "known_hosts")); err != nil {
			return nil, uiError("host_trust")
		}
	}
	return remote.New(ctx, config)
}

func (m *mount) run(readOnly bool) {
	defer close(m.done)
	// cgofuse reports an incompatible/missing runtime by panicking before Init.
	defer func() {
		if recover() != nil {
			m.failed = true
		}
	}()
	options := []string{"--FileSystemName=Harborleaf", "-o", "uid=-1,gid=-1,volname=Harborleaf"}
	if readOnly {
		options = append(options, "-o", "ro")
	}
	m.failed = !m.host.Mount(m.drive, options)
}

func (m *mount) waitReady() error {
	ticker := time.NewTicker(60 * time.Millisecond)
	defer ticker.Stop()
	timeout := time.NewTimer(8 * time.Second)
	defer timeout.Stop()
	select {
	case <-m.fs.ready:
	case <-m.done:
		return uiError("mount_failed")
	case <-timeout.C:
		return uiError("mount_pending")
	}
	for {
		if used, err := windows.GetLogicalDrives(); err == nil && used&(1<<(m.drive[0]-'A')) != 0 {
			return nil
		}
		select {
		case <-m.done:
			return uiError("mount_failed")
		case <-timeout.C:
			return uiError("mount_pending")
		case <-ticker.C:
		}
	}
}

func (m *mount) visible() bool {
	select {
	case <-m.fs.ready:
		used, err := windows.GetLogicalDrives()
		return err == nil && used&(1<<(m.drive[0]-'A')) != 0
	default:
		return false
	}
}

func (m *mount) disconnect() error {
	select {
	case <-m.done:
		return m.closeStore()
	default:
	}
	select {
	case <-m.fs.ready:
	default:
		return uiError("mount_pending")
	}
	m.fs.mu.Lock()
	if len(m.fs.files) != 0 {
		m.fs.mu.Unlock()
		return uiError("drive_busy")
	}
	m.fs.stopping = true
	m.fs.mu.Unlock()
	err := m.fs.store.Flush()
	if err == nil {
		if m.host.Unmount() {
			<-m.done
			return m.closeStore()
		}
		select {
		case <-m.done:
			return m.closeStore()
		default:
			err = uiError("drive_busy")
		}
	}
	m.fs.mu.Lock()
	m.fs.stopping = false
	m.fs.mu.Unlock()
	return err
}

func (m *mount) closeStore() error {
	m.closeOnce.Do(func() { m.closeErr = m.fs.store.Close() })
	return m.closeErr
}

func mountError(err error) string {
	var known uiError
	switch {
	case errors.As(err, &known):
		return string(known)
	case errors.Is(err, store.ErrNeedsNetwork):
		return "needs_network"
	case errors.Is(err, store.ErrConflictChanged):
		return "conflict_changed"
	case errors.Is(err, os.ErrNotExist):
		return "not_found"
	}
	if code := remote.DiagnosticCode(err); code != "" {
		return code
	}
	return "operation_failed"
}
