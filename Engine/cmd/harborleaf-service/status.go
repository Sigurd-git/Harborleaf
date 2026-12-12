package main

import (
	"encoding/json"
	"io"
	"net/http"

	"github.com/Sigurd-git/harborleaf/engine/internal/store"
)

func statusHandler(s *store.Store, write func(http.ResponseWriter, int, any)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		query := r.URL.Query()
		var status store.Status
		var err error
		if query.Get("mac") == "1" {
			status, err = s.MacStatus()
		} else if query.Get("desktop") == "1" {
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
		write(w, http.StatusOK, status)
	}
}

func finderStatusHandler(s *store.Store, write func(http.ResponseWriter, int, any)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		var request struct {
			Paths []string `json:"paths"`
		}
		decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20))
		if decoder.Decode(&request) != nil || request.Paths == nil || len(request.Paths) > 256 || decoder.Decode(new(any)) != io.EOF {
			write(w, http.StatusBadRequest, map[string]string{"error": "invalid_finder_paths"})
			return
		}
		status, err := s.FinderStatus(request.Paths)
		if err != nil {
			write(w, http.StatusBadRequest, map[string]string{"error": "finder_status_unavailable"})
			return
		}
		write(w, http.StatusOK, status)
	}
}
