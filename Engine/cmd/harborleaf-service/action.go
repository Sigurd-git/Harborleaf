package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"mime"
	"net/http"
	"os"
	"strings"
	"syscall"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	"github.com/Sigurd-git/harborleaf/engine/internal/store"
)

// Storage actions affect the entire authenticated volume. Require exactly
// one action field, including on clients that send a null or empty path.
// Decoding directly into action loses both duplicate keys and empty fields.
func storageActionOnly(body []byte, name string) bool {
	d := json.NewDecoder(bytes.NewReader(body))
	for _, want := range []json.Token{json.Delim('{'), "action", name, json.Delim('}')} {
		if got, err := d.Token(); err != nil || got != want {
			return false
		}
	}
	_, err := d.Token()
	return err == io.EOF
}

func actionHandler(s *store.Store, cancel context.CancelFunc, write func(http.ResponseWriter, int, any)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		var a action
		streamMerge := r.URL.Query().Get("action") == "mergeText"
		if streamMerge {
			media, params, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
			if err != nil || media != "text/plain" || (params["charset"] != "" && !strings.EqualFold(params["charset"], "utf-8")) {
				write(w, http.StatusUnsupportedMediaType, map[string]string{"error": "expected UTF-8 text/plain"})
				return
			}
			// The raw draft can outlive the service's ordinary JSON read timeout.
			// Authentication and the header deadline have already run in ServeHTTP.
			if err := http.NewResponseController(w).SetReadDeadline(time.Time{}); err != nil && !errors.Is(err, http.ErrNotSupported) {
				write(w, 500, map[string]string{"error": "could not receive merge draft"})
				return
			}
			query := r.URL.Query()
			a.Action = "mergeText"
			a.OperationID = query.Get("operationID")
			a.ServerSHA256 = query.Get("serverSHA256")
			a.LocalSHA256 = query.Get("localSHA256")
		} else {
			body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 1<<20))
			d := json.NewDecoder(bytes.NewReader(body))
			d.DisallowUnknownFields()
			if err != nil || d.Decode(&a) != nil {
				write(w, 400, map[string]string{"error": "invalid action"})
				return
			}
			switch a.Action {
			case "storageReport", "reclaimStorage", "releaseCache":
				if r.URL.RawQuery != "" || !storageActionOnly(body, a.Action) {
					write(w, 400, map[string]string{"error": "invalid storage action"})
					return
				}
				report, err := s.ManageStorage(r.Context(), a.Action)
				if err != nil {
					code := "storage_failed"
					if errors.Is(err, store.ErrIdentity) {
						code = "identity_changed"
					}
					write(w, 409, map[string]string{"code": code, "error": "storage action failed"})
					return
				}
				write(w, http.StatusOK, map[string]any{"ok": true, "storage": report})
				return
			}
		}
		var e error
		var item *store.TrashItem
		var deletion *store.DeleteReceipt
		switch a.Action {
		case "export":
			var receipt store.ExportResult
			receipt, e = s.ExportRecovery(r.Context(), a.Path)
			if e == nil {
				write(w, http.StatusOK, receipt)
				return
			}
		case "trash":
			write(w, 409, map[string]string{"error": "trash is no longer supported; use explicit delete for permanent deletion", "code": "trash_disabled"})
			return
		case "delete":
			var receipt store.DeleteReceipt
			receipt, e = s.DeleteWithID(a.Path, a.OperationID)
			deletion = &receipt
		case "restore":
			var receipt store.TrashItem
			receipt, e = s.Restore(a.OperationID)
			item = &receipt
		case "pin":
			e = s.Pin(a.Path)
		case "unpin":
			e = s.Unpin(a.Path)
		case "evict":
			var result store.EvictionResult
			result, e = s.EvictWithResult(a.Path)
			if e == nil {
				write(w, http.StatusOK, map[string]any{"ok": true, "eviction": result})
				return
			}
		case "pause":
			e = s.Pause(true)
		case "resume":
			e = s.Pause(false)
		case "retry":
			e = s.Retry()
		case "sync":
			e = s.Sync(a.Path)
		case "import":
			e = s.Import(a.Source, a.Path)
		case "resolve":
			e = s.Resolve(a.OperationID, a.Resolution)
		case "reviewDeleteRemainder":
			remainder, err := s.ReviewDeleteRemainder(r.Context(), a.OperationID)
			if err == nil {
				write(w, http.StatusOK, map[string]any{"ok": true, "remainder": remainder})
				return
			}
			e = err
		case "confirmDeleteRemainder":
			result, err := s.ConfirmDeleteRemainder(r.Context(), a.OperationID, a.Token, a.Excluded)
			if err == nil {
				write(w, http.StatusOK, map[string]any{"ok": true, "result": result})
				return
			}
			e = err
		case "reviewImages":
			review, err := s.ReviewImages(r.Context(), a.OperationID)
			if err == nil {
				write(w, http.StatusOK, map[string]any{"ok": true, "review": review})
				return
			}
			e = err
		case "resolveImages":
			e = s.ResolveImages(a.OperationID, a.Resolution, a.ServerSHA256, a.LocalSHA256)
		case "mergeText":
			if streamMerge {
				e = s.ApplyTextMergeReader(r.Context(), a.OperationID, a.ServerSHA256, a.LocalSHA256, r.Body)
			} else if a.Merge == nil {
				e = syscall.EINVAL
			} else {
				e = s.ApplyTextMerge(a.OperationID, *a.Merge)
			}
		case "flush":
			e = s.Flush()
		case "shutdown":
			e = s.Flush()
		default:
			e = errors.New("unknown action")
		}
		if e != nil {
			code := "action_failed"
			switch {
			case errors.Is(e, store.ErrEvictPinned), errors.Is(e, store.ErrEvictPinnedChildren),
				errors.Is(e, store.ErrEvictPending), errors.Is(e, store.ErrEvictConflict),
				errors.Is(e, store.ErrEvictInUse), errors.Is(e, store.ErrEvictMixed):
				code = e.Error()
			case errors.Is(e, store.ErrIdentity), errors.Is(e, remote.ErrIdentityChanged):
				code = "identity_changed"
			case errors.Is(e, store.ErrImageUnavailable):
				code = "image_unavailable"
			case errors.Is(e, store.ErrConflictChanged):
				code = "conflict_changed"
			case errors.Is(e, store.ErrFolderNotEmpty):
				code = "folder_not_empty"
			case errors.Is(e, store.ErrRemainderChanged):
				code = "remainder_changed"
			case errors.Is(e, store.ErrRemainderTooLarge):
				code = "remainder_too_large"
			case errors.Is(e, store.ErrNeedsNetwork):
				code = "needs_network"
			case errors.Is(e, os.ErrExist), errors.Is(e, syscall.EEXIST):
				code = "exists"
			case errors.Is(e, os.ErrNotExist):
				code = "not_found"
			case errors.Is(e, syscall.EBUSY):
				code = "busy"
			case errors.Is(e, syscall.EINVAL):
				code = "invalid"
			case errors.Is(e, syscall.EPERM):
				code = "forbidden"
			case errors.Is(e, syscall.EROFS):
				code = "read_only"
			case a.Action == "evict":
				code = "evict_failed"
			}
			write(w, 409, map[string]string{"error": e.Error(), "code": code})
			return
		}
		if deletion != nil {
			write(w, 200, map[string]any{"ok": true, "item": deletion})
		} else if item != nil {
			write(w, 200, map[string]any{"ok": true, "item": item})
		} else {
			write(w, 200, map[string]bool{"ok": true})
		}
		if a.Action == "shutdown" {
			go func() { time.Sleep(20 * time.Millisecond); cancel() }()
		}
	}
}
