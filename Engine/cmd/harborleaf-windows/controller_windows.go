package main

import (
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

	"github.com/Sigurd-git/harborleaf/engine/internal/attachmentarchive"
	"github.com/Sigurd-git/harborleaf/engine/internal/imageadvice"
	"github.com/Sigurd-git/harborleaf/engine/internal/imagecompare"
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
	window      uintptr
	archiveWork map[string]archiveWork
}

type request struct {
	Action        string                    `json:"action"`
	ID            string                    `json:"id"`
	View          string                    `json:"view"`
	Profile       profile                   `json:"profile"`
	Password      string                    `json:"password"`
	ClearPassword bool                      `json:"clearPassword"`
	Path          string                    `json:"path"`
	OperationID   string                    `json:"operationID"`
	Resolution    string                    `json:"resolution"`
	ServerSHA256  string                    `json:"serverSHA256"`
	LocalSHA256   string                    `json:"localSHA256"`
	ServerMtime   int64                     `json:"serverModifiedAt"`
	LocalMtime    int64                     `json:"localModifiedAt"`
	Provider      string                    `json:"provider"`
	Model         string                    `json:"model"`
	AI            aiSettings                `json:"ai"`
	Merge         store.TextMerge           `json:"merge"`
	Draft         io.Reader                 `json:"-"`
	Language      string                    `json:"language"`
	Archive       attachmentarchive.Request `json:"archive"`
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
			if err := m.closeStore(); err != nil || m.failed {
				c.failures[id] = "mount_failed"
			}
			delete(c.drives, id)
		default:
		}
	}
}

func (c *controller) state(selected, view string) any {
	views := make([]connectionView, 0, len(c.preferences.Profiles))
	for _, p := range c.preferences.Profiles {
		entry := connectionView{profile: p.profile, HasPassword: len(p.Credential) > 0, Failure: c.failures[p.ID]}
		if m := c.drives[p.ID]; m != nil {
			entry.Mounting = !m.visible()
			if !entry.Mounting {
				entry.DrivePath = m.drive
				if status, err := m.fs.store.DesktopStatus(nil, view != "archive" && (selected == "" || selected == p.ID)); err == nil {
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
	return map[string]any{"connections": views, "language": c.preferences.Language, "ai": c.preferences.AI, "version": version}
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
	if r.Action == "archive" {
		return c.runArchive(ctx, r.ID, r.Archive)
	}
	if r.Action == "modelCatalog" {
		if r.Provider != "claude" && r.Provider != "codex" {
			return nil, uiError("invalid_ai_settings")
		}
		tool, err := imageadvice.WindowsCLIEntry(r.Provider)
		if err != nil {
			return nil, uiError("catalog_cli_missing")
		}
		catalog, err := imageadvice.Catalog(ctx, r.Provider, tool)
		if err != nil {
			return map[string]any{"path": tool, "error": "catalog_unavailable"}, nil
		}
		return map[string]any{"path": tool, "catalog": catalog}, nil
	}
	// Read the reviewed sources under the mount lock. Release the lock before
	// starting the selected model so the user can still make local decisions.
	if r.Action == "imageAdvice" || r.Action == "textAdvice" || r.Action == "textDraft" {
		c.mu.Lock()
		settings := c.preferences.AI
		c.mu.Unlock()
		if r.Provider != settings.Provider || r.Model != settings.selectedModel() {
			return nil, uiError("ai_settings_changed")
		}
		if r.Language != "zh" && r.Language != "en" {
			return nil, uiError("invalid")
		}
		tool, err := imageadvice.WindowsCLIEntry(r.Provider)
		if err != nil {
			return nil, uiError("image_ai_missing")
		}
		query := r
		query.Action = "review"
		if r.Action == "imageAdvice" {
			query.Action = "reviewImages"
		}
		result, err := c.handle(ctx, query)
		if err != nil {
			return nil, err
		}
		if query.Action == "review" {
			review := result.(textReview)
			if review.Server.Hash != r.ServerSHA256 || review.Local.Hash != r.LocalSHA256 {
				return nil, store.ErrConflictChanged
			}
			reply, err := imageadvice.Text(ctx, r.Provider, tool, r.Language, r.Model, review.Server.Text, review.Local.Text, r.Action == "textDraft")
			if err != nil {
				return nil, uiError("text_ai_failed")
			}
			return reply, nil
		}
		review := result.(*imagecompare.Review)
		if review.Server.SHA256 != r.ServerSHA256 || review.Local.SHA256 != r.LocalSHA256 ||
			review.Server.ModifiedAt != r.ServerMtime || review.Local.ModifiedAt != r.LocalMtime {
			return nil, store.ErrConflictChanged
		}
		advice, err := imageadvice.Ask(ctx, r.Provider, tool, r.Language, review, r.Model)
		if err != nil {
			return nil, uiError("image_ai_failed")
		}
		return advice, nil
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	c.reap()
	switch r.Action {
	case "state":
		return c.state(r.ID, r.View), nil
	case "settings", "language":
		if !validLanguage(r.Language) {
			return nil, uiError("invalid")
		}
		next := c.preferences
		next.Language = r.Language
		if r.Action == "settings" {
			ai, err := r.AI.normalized()
			if err != nil {
				return nil, err
			}
			next.AI = ai
		}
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
		if r.Action == "save" && c.archiveWork[p.ID] != 0 {
			return nil, uiError("archive_busy")
		}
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
		if c.archiveWork[p.ID] != 0 {
			return nil, uiError("archive_busy")
		}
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
	return mountedAction(ctx, m, r)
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

func mountedAction(ctx context.Context, m *mount, r request) (any, error) {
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
	case "reviewImages":
		review, err := s.ReviewImages(ctx, r.OperationID)
		if err != nil && mountError(err) == "operation_failed" {
			return nil, uiError("image_unavailable")
		}
		return review, err
	case "resolveImages":
		return nil, s.ResolveImages(r.OperationID, r.Resolution, r.ServerSHA256, r.LocalSHA256)
	case "merge":
		if r.Draft != nil {
			return nil, s.ApplyTextMergeReader(ctx, r.OperationID, r.Merge.ServerSHA256, r.Merge.LocalSHA256, r.Draft)
		}
		return nil, s.ApplyTextMerge(r.OperationID, r.Merge)
	default:
		return nil, uiError("invalid")
	}
}

type textVersion struct {
	Text string `json:"text"`
	Hash string `json:"hash"`
}

type textReview struct {
	Server textVersion `json:"server"`
	Local  textVersion `json:"local"`
}

func versionText(s *store.Store, file *store.ConflictFile) (textVersion, error) {
	var result textVersion
	if file == nil || file.IsDirectory {
		return result, uiError("merge_text_only")
	}
	handle, err := s.Open(file.Path)
	if err != nil {
		return result, err
	}
	defer handle.Close()
	var content strings.Builder
	digest := sha256.New()
	n, err := io.Copy(io.MultiWriter(&content, digest), handle)
	if err != nil {
		return result, err
	}
	if n != file.Size {
		return result, store.ErrConflictChanged
	}
	if !utf8.ValidString(content.String()) || strings.IndexByte(content.String(), 0) != -1 {
		return result, uiError("merge_text_only")
	}
	result.Text = content.String()
	result.Hash = fmt.Sprintf("%x", digest.Sum(nil))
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
		return textReview{Server: original, Local: copy}, nil
	}
	return nil, uiError("conflict_changed")
}
