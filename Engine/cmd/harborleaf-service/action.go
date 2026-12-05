package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"syscall"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	"github.com/Sigurd-git/harborleaf/engine/internal/store"
)

func actionHandler(s *store.Store, cancel context.CancelFunc, write func(http.ResponseWriter, int, any)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		var a action
		d := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20))
		d.DisallowUnknownFields()
		if e := d.Decode(&a); e != nil {
			write(w, 400, map[string]string{"error": "invalid action"})
			return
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
		case "mergeText":
			if a.Merge == nil {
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
			case errors.Is(e, store.ErrConflictChanged):
				code = "conflict_changed"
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
