package main

import (
	"context"
	"database/sql"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	"github.com/Sigurd-git/harborleaf/engine/internal/store"
)

func TestMacStatusWithLargeWebDAVNamespace(t *testing.T) {
	root := t.TempDir()
	s, err := store.Open(store.Options{Path: root, Volume: "00112233-4455-4677-8899-aabbccddeeff", Identity: "status-fixture", RemoteKind: "webdav", MinFreeBytes: 1})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = s.Close() })
	if err = s.Pause(true); err != nil {
		t.Fatal(err)
	}
	if err = s.Start(func(context.Context) (remote.Backend, error) { return actionBackend{}, nil }); err != nil {
		t.Fatal(err)
	}
	db, err := sql.Open("sqlite3", filepath.Join(root, "state.sqlite")+"?_busy_timeout=5000")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	seed := func(query string) {
		t.Helper()
		if _, err := db.Exec(query); err != nil {
			t.Fatal(err)
		}
	}
	seed(`INSERT INTO nodes (parent,name,dir,mtime) VALUES (1,'project',1,1);
		INSERT INTO nodes (parent,name,dir,mtime,complete) SELECT id,'upload',0,1,1 FROM nodes WHERE name='project';
		INSERT INTO nodes (parent,name,dir,mtime,conflict) SELECT id,'changed',0,1,1 FROM nodes WHERE name='project';
		INSERT INTO ops (id,node,kind,path,base,generation,size,mtime,state)
		SELECT printf('operation-%d',id),id,'upload','project/'||name,'{}',1,17,1,
			CASE name WHEN 'upload' THEN 'verify' ELSE 'conflict' END FROM nodes WHERE name IN ('upload','changed')`)
	write := func(w http.ResponseWriter, code int, value any) {
		w.WriteHeader(code)
		if err := json.NewEncoder(w).Encode(value); err != nil {
			t.Error(err)
		}
	}
	handler := statusHandler(s, write)
	request := func(query string) *httptest.ResponseRecorder {
		t.Helper()
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, httptest.NewRequest(http.MethodGet, "/v1/status"+query, nil))
		if w.Code != http.StatusOK {
			t.Fatalf("status %s: %d", query, w.Code)
		}
		return w
	}
	decode := func(w *httptest.ResponseRecorder) store.Status {
		t.Helper()
		var status store.Status
		if err := json.Unmarshal(w.Body.Bytes(), &status); err != nil {
			t.Fatal(err)
		}
		return status
	}
	if small := decode(request("?mac=1")); small.CachedFileCount != nil || len(small.Cached) != 2 || small.Badges["project/changed"] != "conflict" {
		t.Fatal("small-volume response lost existing details")
	}

	seed(`WITH RECURSIVE numbers(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM numbers WHERE i<95000)
		INSERT INTO nodes (parent,name,dir,mtime,complete)
		SELECT p.id,printf('dependency-%0120d',i),0,1,i%2 FROM numbers JOIN nodes p ON p.name='project'`)
	full, compact, summary := request(""), request("?mac=1"), request("?desktop=1&transfers=0")
	if full.Body.Len() <= maxMacStatusBytes || compact.Body.Len() > maxMacStatusBytes || summary.Body.Len() > 4096 {
		t.Fatalf("expected oversized full, bounded macOS and small summary responses: %d, %d, %d bytes", full.Body.Len(), compact.Body.Len(), summary.Body.Len())
	}
	t.Logf("full response %d bytes; macOS %d bytes; identity summary %d bytes", full.Body.Len(), compact.Body.Len(), summary.Body.Len())
	visible := decode(compact)
	if !visible.Initialized || !visible.Online || !visible.Paused || visible.Version != 2 || visible.PID <= 0 || visible.VolumeID == "" ||
		visible.Queued != 1 || visible.Verifying != 1 || visible.Conflicts != 1 || len(visible.Transfers) != 2 || visible.Transfers[0].State != "conflict" {
		t.Fatalf("lost identity, live state or transfer details: %+v", visible)
	}
	if visible.Badges["project/changed"] != "conflict" || visible.Badges["project/upload"] != "pending" || visible.Badges["project"] != "online" ||
		!visible.Cached["project/upload"] || visible.CachedFileCount == nil || *visible.CachedFileCount != 47501 {
		t.Fatalf("lost important Finder badges or cache status: badges=%v, cached=%v, count=%v", visible.Badges, visible.Cached, visible.CachedFileCount)
	}
	if brief := decode(summary); brief.VolumeID != visible.VolumeID || brief.PID != visible.PID || brief.Queued != visible.Queued || len(brief.Badges)+len(brief.Transfers) != 0 {
		t.Fatalf("summary lost identity or counts, or included details: %+v", brief)
	}
}
