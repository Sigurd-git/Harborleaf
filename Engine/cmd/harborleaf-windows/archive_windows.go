package main

import (
	"context"
	"path/filepath"
	"runtime"
	"slices"
	"syscall"
	"time"
	"unsafe"

	"github.com/Sigurd-git/harborleaf/engine/internal/attachmentarchive"
	"golang.org/x/sys/windows"
)

type archiveWork uint8

const (
	archiveWrite archiveWork = 1 << iota
	archivePreview
	archiveChoose
)

func (c *controller) runArchive(ctx context.Context, id string, query attachmentarchive.Request) (any, error) {
	if !profileID.MatchString(id) {
		return nil, uiError("not_found")
	}
	var work archiveWork
	switch query.Action {
	case "configure", "inspect", "backup", "rebuild", "wechatSwitch":
		work = archiveWrite
	case "preview":
		work = archivePreview
	case "chooseFolder":
		work = archiveChoose
	case "gallery":
	default:
		return nil, uiError("archive_invalid")
	}
	c.mu.Lock()
	i := slices.IndexFunc(c.preferences.Profiles, func(p savedProfile) bool { return p.ID == id })
	if i == -1 || c.preferences.Profiles[i].ReadOnly {
		c.mu.Unlock()
		return nil, uiError("archive_invalid")
	}
	p := c.preferences.Profiles[i]
	window := c.window
	active := c.archiveWork[id]
	if active&work != 0 || query.Action == "configure" && active&archivePreview != 0 {
		c.mu.Unlock()
		return nil, uiError("archive_busy")
	}
	if work != 0 {
		if c.archiveWork == nil {
			c.archiveWork = make(map[string]archiveWork)
		}
		c.archiveWork[id] = active | work
	}
	c.mu.Unlock()
	if work != 0 {
		defer func() {
			c.mu.Lock()
			c.archiveWork[id] &^= work
			if c.archiveWork[id] == 0 {
				delete(c.archiveWork, id)
			}
			c.mu.Unlock()
		}()
	}
	if query.Action == "chooseFolder" {
		folder, err := chooseArchiveFolder(window)
		return map[string]string{"folder": folder}, err
	}
	config, err := p.remoteConfig()
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, 6*time.Hour)
	defer cancel()
	result, err := attachmentarchive.Run(ctx, config, filepath.Join(c.root, "attachment-archive", p.ID), query)
	if err != nil {
		return nil, uiError(attachmentarchive.ErrorCode(err))
	}
	if query.Action == "preview" {
		name, err := windows.UTF16PtrFromString(result.Preview)
		if err != nil || windows.ShellExecute(windows.Handle(window), nil, name, nil, nil, windows.SW_SHOWNORMAL) != nil {
			return nil, uiError("archive_no_viewer")
		}
		return nil, nil
	}
	return result, nil
}

var browseForFolder = windows.NewLazySystemDLL("shell32.dll").NewProc("SHBrowseForFolderW")
var pathFromItemID = windows.NewLazySystemDLL("shell32.dll").NewProc("SHGetPathFromIDListEx")
var taskMemFree = windows.NewLazySystemDLL("ole32.dll").NewProc("CoTaskMemFree")

func chooseArchiveFolder(owner uintptr) (string, error) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	if err := windows.CoInitializeEx(0, windows.COINIT_APARTMENTTHREADED); err != nil && err != syscall.Errno(windows.S_FALSE) {
		return "", uiError("archive_failed")
	}
	defer windows.CoUninitialize()
	var display [windows.MAX_PATH]uint16
	info := struct {
		owner   uintptr
		root    uintptr
		display *uint16
		title   *uint16
		flags   uint32
		fn      uintptr
		data    uintptr
		image   int32
	}{owner: owner, display: &display[0], flags: 0x0001 | 0x0040 | 0x0200} // filesystem folders, new dialog, hide New Folder
	item, _, _ := browseForFolder.Call(uintptr(unsafe.Pointer(&info)))
	if item == 0 {
		return "", nil // The user dismissed the folder chooser.
	}
	defer taskMemFree.Call(item)
	var path [32768]uint16
	if ok, _, _ := pathFromItemID.Call(item, uintptr(unsafe.Pointer(&path[0])), uintptr(len(path)), 0); ok == 0 {
		return "", uiError("archive_invalid")
	}
	return windows.UTF16ToString(path[:]), nil
}
