package main

import (
	"encoding/json"
	"net/http"
	"strings"

	"github.com/Sigurd-git/harborleaf/engine/internal/store"
)

// The macOS control client rejects responses above this byte limit.
const maxMacStatusBytes = 16 << 20

func statusHandler(s *store.Store, write func(http.ResponseWriter, int, any)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		query := r.URL.Query()
		var status store.Status
		var err error
		if query.Get("desktop") == "1" {
			var folder *string
			if query.Has("folder") {
				path := query.Get("folder")
				folder = &path
			}
			status, err = s.DesktopStatus(folder, query.Get("transfers") == "1")
		} else {
			status, err = s.Status()
		}
		if err != nil {
			write(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
			return
		}
		if query.Get("mac") != "1" {
			write(w, http.StatusOK, status)
			return
		}
		data, err := json.Marshal(status)
		if err == nil && len(data) > maxMacStatusBytes {
			data, err = json.Marshal(compactMacStatus(status, true))
			if err == nil && len(data) > maxMacStatusBytes {
				data, err = json.Marshal(compactMacStatus(status, false))
			}
		}
		if err != nil || len(data) > maxMacStatusBytes {
			write(w, http.StatusInternalServerError, map[string]string{"error": "status_over_limit"})
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(data)
	}
}

// Keep every aggregate and the transfer page. In a large namespace, give
// Finder useful badges first and keep the parent badges it needs for rollup.
// A path omitted from the result is unknown, never inferred to be synced.
func compactMacStatus(status store.Status, keepSpecialBadges bool) store.Status {
	badges := make(map[string]string)
	cached := make(map[string]bool)
	complete := 0
	for _, ready := range status.Cached {
		if ready {
			complete++
		}
	}
	if status.Cached != nil {
		status.CachedFileCount = &complete
	}
	addBadge := func(path string) {
		for {
			if _, kept := badges[path]; kept {
				return
			}
			if badge, ok := status.Badges[path]; ok {
				badges[path] = badge
			}
			if path == "" {
				return
			}
			if slash := strings.LastIndexByte(path, '/'); slash >= 0 {
				path = path[:slash]
			} else {
				path = ""
			}
		}
	}
	addTransfer := func(transfer store.Operation) {
		path := transfer.Path
		if ready, ok := status.Cached[path]; ok {
			cached[path] = ready
		}
		addBadge(path)
		if transfer.Dest != "" {
			addBadge(transfer.Dest)
		}
		if transfer.ConflictCopy != nil {
			addBadge(transfer.ConflictCopy.Path)
		}
	}
	if keepSpecialBadges {
		for path, badge := range status.Badges {
			if badge != "online" {
				addBadge(path)
			}
		}
	}
	addBadge("")
	for _, transfer := range status.Transfers {
		addTransfer(transfer)
	}
	if original := status.TransferPresentation; original != nil {
		for _, transfer := range original.Transfers {
			addTransfer(transfer)
		}
		presentation := *original
		presentation.BadgeOverrides = nil
		for path, badge := range original.BadgeOverrides {
			if _, kept := badges[path]; kept {
				if presentation.BadgeOverrides == nil {
					presentation.BadgeOverrides = make(map[string]string)
				}
				presentation.BadgeOverrides[path] = badge
			}
		}
		status.TransferPresentation = &presentation
	}
	status.Badges, status.Cached = badges, cached
	return status
}
