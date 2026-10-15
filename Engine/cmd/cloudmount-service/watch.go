package main

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"slices"
	"time"

	"github.com/Sigurd-git/cloudmount/engine/internal/store"
)

type watchEvent struct {
	Version         int               `json:"version"`
	PID             int               `json:"pid"`
	VolumeID        string            `json:"volumeID"`
	Revision        uint64            `json:"revision"`
	Reset           bool              `json:"reset"`
	Heartbeat       bool              `json:"heartbeat,omitempty"`
	Badges          map[string]string `json:"badges"`
	Removed         []string          `json:"removed"`
	Online          bool              `json:"online"`
	Paused          bool              `json:"paused"`
	Initialized     bool              `json:"initialized"`
	IdentityBlocked bool              `json:"identityBlocked"`
	OutOfSpace      bool              `json:"outOfSpace"`
	Queued          int               `json:"queued"`
	Uploading       int               `json:"uploading"`
	Errors          int               `json:"errors"`
	Conflicts       int               `json:"conflicts"`
}

func eventFromStatus(status store.Status) watchEvent {
	return watchEvent{Version: status.Version, PID: status.PID, VolumeID: status.VolumeID,
		Online: status.Online, Paused: status.Paused, Initialized: status.Initialized,
		IdentityBlocked: status.IdentityBlocked, OutOfSpace: status.OutOfSpace,
		Queued: status.Queued, Uploading: status.Uploading, Errors: status.Errors, Conflicts: status.Conflicts}
}

func statusWatchHandler(s *store.Store) http.HandlerFunc {
	// All watchers read the same local database. Bound admission even if a
	// malfunctioning client repeatedly opens subscriptions without closing them.
	slots := make(chan struct{}, 16)
	return func(w http.ResponseWriter, r *http.Request) {
		var request struct {
			Paths []string `json:"paths"`
		}
		decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 65536))
		decoder.DisallowUnknownFields()
		if err := decoder.Decode(&request); err != nil || len(request.Paths) == 0 || len(request.Paths) > 256 {
			http.Error(w, "invalid watch request", 400)
			return
		}
		var extra any
		if err := decoder.Decode(&extra); !errors.Is(err, io.EOF) {
			http.Error(w, "invalid watch request", 400)
			return
		}
		select {
		case slots <- struct{}{}:
			defer func() { <-slots }()
		default:
			w.Header().Set("Retry-After", "2")
			http.Error(w, "too many status subscriptions", http.StatusTooManyRequests)
			return
		}
		notify := s.StatusEvents()
		status, err := s.WatchedStatus(request.Paths)
		if err != nil {
			http.Error(w, "invalid watch paths", 400)
			return
		}
		flusher, ok := w.(http.Flusher)
		if !ok {
			http.Error(w, "streaming unavailable", 500)
			return
		}
		w.Header().Set("Content-Type", "application/x-ndjson")
		w.Header().Set("Cache-Control", "no-store")
		controller := http.NewResponseController(w)
		write := func(event watchEvent) bool {
			_ = controller.SetWriteDeadline(time.Now().Add(5 * time.Second))
			if json.NewEncoder(w).Encode(event) != nil {
				return false
			}
			flusher.Flush()
			return true
		}
		previous := eventFromStatus(status)
		previous.Revision = 1
		previous.Reset = true
		previous.Badges = status.Badges
		previous.Removed = []string{}
		if !write(previous) {
			return
		}
		badges := status.Badges
		revision := uint64(1)
		flags := eventFromStatus(status)
		// Mutations wake subscribers; the slow fallback catches atomic online,
		// pause and space transitions which do not necessarily execute SQL.
		heartbeat := time.NewTicker(15 * time.Second)
		defer heartbeat.Stop()
		fallback := time.NewTicker(2 * time.Second)
		defer fallback.Stop()
		for {
			beat := false
			select {
			case <-r.Context().Done():
				return
			case <-notify:
				// Coalesce busy queues without polling on idle connections.
				timer := time.NewTimer(100 * time.Millisecond)
				select {
				case <-timer.C:
				case <-r.Context().Done():
					timer.Stop()
					return
				}
			case <-fallback.C:
			case <-heartbeat.C:
				beat = true
			}
			notify = s.StatusEvents()
			status, err = s.WatchedStatus(request.Paths)
			if err != nil {
				return
			}
			event := eventFromStatus(status)
			changed := event.Online != flags.Online || event.Paused != flags.Paused || event.Initialized != flags.Initialized || event.IdentityBlocked != flags.IdentityBlocked || event.OutOfSpace != flags.OutOfSpace || event.Queued != flags.Queued || event.Uploading != flags.Uploading || event.Errors != flags.Errors || event.Conflicts != flags.Conflicts
			event.Badges = map[string]string{}
			event.Removed = []string{}
			for p, state := range status.Badges {
				if badges[p] != state {
					event.Badges[p] = state
					changed = true
				}
			}
			for p := range badges {
				if _, ok := status.Badges[p]; !ok {
					event.Removed = append(event.Removed, p)
					changed = true
				}
			}
			if !changed && !beat {
				continue
			}
			if changed {
				revision++
			}
			event.Revision = revision
			event.Heartbeat = beat && !changed
			slices.Sort(event.Removed)
			if !write(event) {
				return
			}
			badges = status.Badges
			flags = eventFromStatus(status)
		}
	}
}
