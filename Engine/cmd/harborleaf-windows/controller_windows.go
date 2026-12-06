package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	"github.com/Sigurd-git/harborleaf/engine/internal/store"
	"golang.org/x/sys/windows"
)

type uiError string

func (e uiError) Error() string { return string(e) }

type controller struct {
	mu          sync.Mutex
	root        string
	preferences preferences
	drives      map[string]*mount
	failures    map[string]string
}

type request struct {
	Action        string          `json:"action"`
	ID            string          `json:"id"`
	Profile       profile         `json:"profile"`
	Password      string          `json:"password"`
	ClearPassword bool            `json:"clearPassword"`
	Path          string          `json:"path"`
	OperationID   string          `json:"operationID"`
	Resolution    string          `json:"resolution"`
	Merge         store.TextMerge `json:"merge"`
	Language      string          `json:"language"`
}

type connectionView struct {
	profile
	DrivePath   string      `json:"drivePath,omitempty"`
	Mounting    bool        `json:"mounting,omitempty"`
	HasPassword bool        `json:"hasPassword"`
	Failure     string      `json:"failure,omitempty"`
	Status      *statusView `json:"status,omitempty"`
}

type statusView struct {
	Online          bool              `json:"online"`
	Paused          bool              `json:"paused"`
	IdentityBlocked bool              `json:"identityBlocked"`
	OutOfSpace      bool              `json:"outOfSpace"`
	Queued          int               `json:"queued"`
	Uploading       int               `json:"uploading"`
	Retrying        int               `json:"retrying"`
	Verifying       int               `json:"verifying"`
	Conflicts       int               `json:"conflicts"`
	Errors          int               `json:"errors"`
	BytesUsed       int64             `json:"bytesUsed"`
	PinTotal        int               `json:"pinTotal"`
	PinReady        int               `json:"pinReady"`
	Transfers       []store.Operation `json:"transfers"`
}

func (c *controller) reap() {
	for id, m := range c.drives {
		select {
		case <-m.done:
			if err := m.fs.store.Close(); err != nil || m.failed {
				c.failures[id] = "mount_failed"
			}
			delete(c.drives, id)
		default:
		}
	}
}

func (c *controller) state() any {
	views := make([]connectionView, 0, len(c.preferences.Profiles))
	for _, p := range c.preferences.Profiles {
		entry := connectionView{profile: p.profile, HasPassword: len(p.Credential) > 0, Failure: c.failures[p.ID]}
		if m := c.drives[p.ID]; m != nil {
			entry.Mounting = !m.visible()
			if !entry.Mounting {
				entry.DrivePath = m.drive
				if status, err := m.fs.store.Status(); err == nil {
					entry.Status = &statusView{
						Online: status.Online, Paused: status.Paused, IdentityBlocked: status.IdentityBlocked,
						OutOfSpace: status.OutOfSpace, Queued: status.Queued, Uploading: status.Uploading,
						Retrying: status.Retrying, Verifying: status.Verifying, Conflicts: status.Conflicts,
						Errors: status.Errors, BytesUsed: status.BytesUsed, PinTotal: status.PinTotal, PinReady: status.PinReady,
					}
					for _, operation := range status.Transfers {
						// Protocol errors can include server-provided text. Only the transfer
						// state, file information and fixed reason code go to the UI.
						operation.Error = ""
						entry.Status.Transfers = append(entry.Status.Transfers, operation)
					}
				}
			}
		}
		views = append(views, entry)
	}
	return map[string]any{"connections": views, "language": c.preferences.Language, "version": version}
}

func (c *controller) storePreferences(next preferences) error {
	if err := writePreferences(c.root, next); err != nil {
		return err
	}
	c.preferences = next
	return nil
}

func (c *controller) draft(r request, previous savedProfile) (savedProfile, error) {
	p, err := normalizeProfile(r.Profile)
	if err != nil {
		return savedProfile{}, err
	}
	p.ID = previous.ID
	if p.ID != "" && p.target() != previous.target() {
		return savedProfile{}, uiError("target_change")
	}
	result := savedProfile{profile: p, Credential: previous.Credential}
	if r.Password != "" {
		if len(r.Password) > 4096 || strings.ContainsRune(r.Password, 0) {
			return savedProfile{}, uiError("credential")
		}
		result.Credential, err = credential([]byte(r.Password), true)
	} else if r.ClearPassword {
		result.Credential = nil
	}
	return result, err
}

func (c *controller) handle(ctx context.Context, r request) (any, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.reap()
	switch r.Action {
	case "state":
		return c.state(), nil
	case "language":
		if !validLanguage(r.Language) {
			return nil, uiError("invalid")
		}
		next := c.preferences
		next.Language = r.Language
		return nil, c.storePreferences(next)
	}

	index := slices.IndexFunc(c.preferences.Profiles, func(p savedProfile) bool { return p.ID == r.ID })
	var p savedProfile
	if index != -1 {
		p = c.preferences.Profiles[index]
	} else if r.ID != "" || (r.Action != "save" && r.Action != "test") {
		return nil, uiError("not_found")
	}
	m := c.drives[p.ID]
	switch r.Action {
	case "test", "save":
		if r.Action == "save" && m != nil {
			return nil, uiError("disconnect_first")
		}
		draft, err := c.draft(r, p)
		if err != nil {
			return nil, err
		}
		if r.Action == "test" {
			return nil, probe(ctx, draft)
		}
		next := c.preferences
		next.Profiles = slices.Clone(next.Profiles)
		if index == -1 {
			draft.ID = newProfileID()
			next.Profiles = append(next.Profiles, draft)
		} else {
			next.Profiles[index] = draft
		}
		if err = c.storePreferences(next); err != nil {
			return nil, err
		}
		delete(c.failures, draft.ID)
		return map[string]string{"id": draft.ID}, nil
	case "remove":
		if m != nil {
			return nil, uiError("disconnect_first")
		}
		if err := c.canRemove(p); err != nil {
			return nil, err
		}
		next := c.preferences
		next.Profiles = slices.Delete(slices.Clone(next.Profiles), index, index+1)
		delete(c.failures, p.ID)
		return nil, c.storePreferences(next)
	case "connect":
		if m != nil {
			return nil, uiError("mount_pending")
		}
		return nil, c.connect(p)
	case "disconnect":
		if m == nil {
			return nil, nil
		}
		if err := m.disconnect(); err != nil {
			return nil, err
		}
		delete(c.drives, p.ID)
		return nil, nil
	}
	if m == nil || !m.visible() {
		return nil, uiError("not_connected")
	}
	return mountedAction(m, r)
}

func (c *controller) connect(p savedProfile) error {
	if err := checkWinFsp(); err != nil {
		return err
	}
	used, err := windows.GetLogicalDrives()
	if err != nil {
		return err
	}
	for _, m := range c.drives {
		used |= 1 << (m.drive[0] - 'A')
	}
	drive, err := driveLetter(p.Drive, used)
	if err != nil {
		return err
	}
	delete(c.failures, p.ID)
	m, err := prepareMount(c.root, p, drive)
	if err != nil {
		return err
	}
	c.drives[p.ID] = m
	return m.waitReady()
}

func (c *controller) canRemove(p savedProfile) error {
	if _, err := os.Stat(filepath.Join(c.root, "volumes", p.ID, "state.sqlite")); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	local, err := openStore(c.root, p)
	if err != nil {
		return err
	}
	defer local.Close()
	status, err := local.Status()
	if err != nil {
		return err
	}
	if status.Queued+status.Uploading+status.Conflicts+status.Errors+status.Retrying+status.Verifying > 0 {
		return uiError("pending_remove")
	}
	return nil
}

func probe(ctx context.Context, p savedProfile) error {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	config, err := p.remoteConfig()
	if err != nil {
		return err
	}
	backend, err := connectRemote(ctx, config)
	if err != nil {
		return err
	}
	defer backend.Close()
	root, err := backend.Stat(ctx, "")
	if err != nil {
		return err
	}
	if !root.Exists || !root.IsDir {
		return remote.ErrNotFound
	}
	_, err = backend.List(ctx, "")
	return err
}

func mountedAction(m *mount, r request) (any, error) {
	s := m.fs.store
	switch r.Action {
	case "open":
		path, err := windows.UTF16PtrFromString(m.drive + `\`)
		if err != nil {
			return nil, err
		}
		return nil, windows.ShellExecute(0, nil, path, nil, nil, windows.SW_SHOWNORMAL)
	case "pin", "unpin":
		path, err := drivePath(strings.ReplaceAll(strings.TrimSpace(r.Path), `\`, "/"))
		if err != nil {
			return nil, uiError("path_invalid")
		}
		if r.Action == "pin" {
			_, err := s.Stat(path)
			if err != nil {
				return nil, err
			}
			return nil, s.Pin(path)
		}
		return nil, s.Unpin(path)
	case "pause":
		return nil, s.Pause(true)
	case "resume":
		return nil, s.Pause(false)
	case "retry":
		return nil, s.Retry()
	case "resolve":
		return nil, s.Resolve(r.OperationID, r.Resolution)
	case "review":
		return reviewConflict(s, r.OperationID)
	case "merge":
		return nil, s.ApplyTextMerge(r.OperationID, r.Merge)
	default:
		return nil, uiError("invalid")
	}
}

type textVersion struct {
	Text string `json:"text"`
	Hash string `json:"hash"`
}

func versionText(s *store.Store, file *store.ConflictFile) (textVersion, error) {
	var result textVersion
	if file == nil || file.IsDirectory || file.Size > 48<<10 {
		return result, uiError("merge_text_only")
	}
	handle, err := s.Open(file.Path)
	if err != nil {
		return result, err
	}
	defer handle.Close()
	data, err := io.ReadAll(io.LimitReader(handle, (48<<10)+1))
	if err != nil {
		return result, err
	}
	if int64(len(data)) != file.Size || !utf8.Valid(data) || bytes.IndexByte(data, 0) != -1 {
		return result, uiError("merge_text_only")
	}
	result.Text = string(data)
	result.Hash = fmt.Sprintf("%x", sha256.Sum256(data))
	return result, nil
}

func reviewConflict(s *store.Store, id string) (any, error) {
	status, err := s.Status()
	if err != nil {
		return nil, err
	}
	for _, op := range status.Transfers {
		if op.ID != id || op.State != "conflict" {
			continue
		}
		original, err := versionText(s, op.ConflictOriginal)
		if err != nil {
			return nil, err
		}
		copy, err := versionText(s, op.ConflictCopy)
		if err != nil {
			return nil, err
		}
		return map[string]textVersion{"server": original, "local": copy}, nil
	}
	return nil, uiError("conflict_changed")
}
