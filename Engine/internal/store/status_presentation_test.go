package store

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestStatusPresentationPreservesFinderMetadataForRecovery(t *testing.T) {
	s := newMetadataTestStore(t)
	s.opts.RemoteKind = "webdav"
	file, err := s.OpenFile(".DS_Store", os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = file.Write([]byte("Finder fixture")); err != nil {
		file.Close()
		t.Fatal(err)
	}
	if err = file.Close(); err != nil {
		t.Fatal(err)
	}
	s.online.Store(true)
	status, err := s.Status()
	if err != nil || status.TransferPresentation != nil || status.Queued != 1 || status.Badges[".DS_Store"] != "pending" {
		t.Fatalf("a new upload must be visible until the server refuses it: %+v, %v", status, err)
	}
	rejectedUntil := time.Now().Add(time.Hour).UnixNano()
	watchSQL(t, s, `UPDATE ops SET state='verify',tries=2,error='MOVE HTTP 405',reason_code='unsupported',available=? WHERE path='.DS_Store'`, rejectedUntil)
	status, err = s.Status()
	if err != nil {
		t.Fatal(err)
	}
	if status.Queued != 1 || status.Errors != 1 || status.NeedsAttention != 1 ||
		len(status.Transfers) != 1 || status.Transfers[0].Error != "MOVE HTTP 405" {
		t.Fatalf("raw diagnostics changed: %+v", status)
	}
	presentation := status.TransferPresentation
	if presentation == nil || presentation.transferCounts != (transferCounts{}) || len(presentation.Transfers) != 0 {
		t.Fatalf("Finder metadata leaked into the transfer UI: %+v", presentation)
	}
	if presentation.BadgeOverrides[".DS_Store"] != "online" {
		t.Fatalf("Finder still presents the ignored upload as work: %+v", presentation.BadgeOverrides)
	}
	requireWatchedMatchesStatus(t, s, []string{".DS_Store"}, map[string]string{".DS_Store": "error"})
	wire, err := json.Marshal(status)
	if err != nil {
		t.Fatal(err)
	}
	var response struct {
		Queued, Errors, NeedsAttention int
		TransferPresentation           *struct {
			Queued, Errors, NeedsAttention int
			Transfers                      []Operation
			BadgeOverrides                 map[string]string
		}
	}
	if err := json.Unmarshal(wire, &response); err != nil {
		t.Fatal(err)
	}
	view := response.TransferPresentation
	if response.Queued != 1 || response.Errors != 1 || response.NeedsAttention != 1 ||
		view == nil || view.Queued != 0 || view.Errors != 0 || view.NeedsAttention != 0 || view.Transfers == nil || len(view.Transfers) != 0 || view.BadgeOverrides[".DS_Store"] != "online" {
		t.Fatalf("raw and presentation wire fields differ from the Swift contract: %s", wire)
	}

	recovery, err := s.ExportRecovery(context.Background(), t.TempDir())
	if err != nil || recovery.CompleteFiles != 1 {
		t.Fatalf("hidden metadata must still be recoverable: %+v, %v", recovery, err)
	}
	data, err := os.ReadFile(filepath.Join(recovery.Directory, "files", ".DS_Store"))
	if err != nil || string(data) != "Finder fixture" {
		t.Fatalf("exported content: %q, %v", data, err)
	}
	if err = s.Retry(); err != nil {
		t.Fatal(err)
	}
	var available int64
	if err = s.db.QueryRow(`SELECT available FROM ops WHERE id=?`, status.Transfers[0].ID).Scan(&available); err != nil || available >= rejectedUntil {
		t.Fatalf("retry did not reschedule the raw operation: %d, %v", available, err)
	}
	watchSQL(t, s, `UPDATE ops SET state='uploading' WHERE id=?`, status.Transfers[0].ID)
	status, err = s.Status()
	if err != nil || status.TransferPresentation == nil || status.TransferPresentation.Uploading != 0 || status.Uploading != 1 ||
		status.Badges[".DS_Store"] != "pending" || status.TransferPresentation.BadgeOverrides[".DS_Store"] != "online" {
		t.Fatalf("Finder metadata reappeared while the scheduler retried it: %+v, %v", status, err)
	}
}

func TestStatusPresentationFiltersBeforeTransferLimit(t *testing.T) {
	s := newMetadataTestStore(t)
	s.opts.RemoteKind = "webdav"
	s.online.Store(true)
	s.mu.Lock()
	fileNode := insertMetadataTestNode(t, s, 1, ".DS_Store", false)
	workNode := insertMetadataTestNode(t, s, 1, "work.txt", false)
	directory := insertMetadataTestNode(t, s, 1, "metadata-folder", true)
	directoryNamedLikeMetadata := insertMetadataTestNode(t, s, directory, ".DS_Store", true)
	s.mu.Unlock()

	type fixture struct {
		path, kind, state, reason string
		node                      int64
		tries                     int
		wait                      time.Duration
	}
	kept := []fixture{
		{".DS_Store", "upload", "conflict", "unsupported", fileNode, 2, 0},
		{".DS_Store", "move", "verify", "unsupported", fileNode, 2, 0},
		{"metadata-folder/.DS_Store", "upload", "retry", "permission_denied", directoryNamedLikeMetadata, 2, 0},
		{".DS_Store.notes", "upload", "retry", "permission_denied", fileNode, 2, 0},
		{"nested/.ds_store", "upload", "verify", "unsupported", fileNode, 2, 0},
		{".DS_Store/copy", "upload", "queued", "", fileNode, 0, 0},
		{".notes", "upload", "retry", "network", fileNode, 1, time.Hour},
		{"work.txt", "upload", "verify", "unsupported", workNode, 2, 0},
		{"private/.DS_Store", "upload", "retry", "authentication", fileNode, 2, 0},
	}
	metadata := []fixture{
		{".DS_Store", "upload", "queued", "", fileNode, 0, 0},
		{"nested/.DS_Store", "upload", "queued", "", fileNode, 0, 0},
		{".DS_Store", "upload", "verify", "unsupported", fileNode, 3, time.Hour},
		{"nested/.DS_Store", "upload", "verify", "unsupported", fileNode, 2, time.Hour},
		{"nested/.DS_Store", "upload", "verify", "permission_denied", fileNode, 1, 15 * time.Minute},
	}
	now := time.Now()
	add := func(item fixture) {
		t.Helper()
		message := ""
		if item.reason != "" {
			message = "existing fixture diagnostic"
		}
		watchSQL(t, s, `INSERT INTO ops(id,node,kind,path,base,generation,size,mtime,state,tries,error,available,reason_code,depends) VALUES(?,?,?,?,'{}',0,17,1,?,?,?,?,?,'[]')`,
			uuid(), item.node, item.kind, item.path, item.state, item.tries, message, now.Add(item.wait).UnixNano(), item.reason)
	}
	for _, item := range metadata[:2] {
		add(item)
	}
	for _, item := range kept {
		add(item)
	}
	for i := 0; i < 498; i++ {
		add(fixture{path: fmt.Sprintf("normal-%03d.txt", i), kind: "upload", state: "queued", node: fileNode})
	}
	for _, item := range metadata[2:] {
		add(item)
	}

	expectRaw := func(status Status) {
		t.Helper()
		if status.Conflicts != 1 || status.Queued != 511 || status.Errors != 10 ||
			status.Retrying != 1 || status.Verifying != 1 || status.NeedsAttention != 8 ||
			status.NextAttemptAt != now.Add(15*time.Minute).Unix() || len(status.Transfers) != 500 ||
			status.Transfers[1].Path != ".DS_Store" {
			t.Fatalf("raw counts or page changed: counts %+v conflicts %d transfers %d", status.transferCounts, status.Conflicts, len(status.Transfers))
		}
	}
	status, err := s.Status()
	if err != nil {
		t.Fatal(err)
	}
	expectRaw(status)
	v := status.TransferPresentation
	if v == nil || v.Queued != 506 || v.Errors != 7 || v.Retrying != 1 || v.Verifying != 0 ||
		v.NeedsAttention != 6 || v.NextAttemptAt != now.Add(time.Hour).Unix() || len(v.Transfers) != 500 {
		t.Fatalf("wrong transfer presentation: %+v", v)
	}
	if status.Badges["work.txt"] != "error" || status.Badges[".DS_Store"] != "conflict" ||
		status.Badges["metadata-folder/.DS_Store"] != "error" || len(v.BadgeOverrides) != 0 {
		t.Fatalf("Finder presentation masked real work, a conflict, or a directory: %+v, %+v", status.Badges, v.BadgeOverrides)
	}
	for i, want := range kept {
		if got := v.Transfers[i]; got.Path != want.path || got.State != want.state || got.Kind != want.kind {
			t.Fatalf("visible item %d changed: %+v", i, got)
		}
	}
	if got := v.Transfers[499].Path; got != "normal-490.txt" {
		t.Fatalf("filtered tasks used slots in the visible page: %s", got)
	}

	s.blocked.Store(true)
	status, err = s.Status()
	if err != nil || status.TransferPresentation != nil || !status.IdentityBlocked || status.Queued != 511 {
		t.Fatalf("a changed target must show the original write queue: %+v, %v", status, err)
	}
	s.blocked.Store(false)
	s.opts.RemoteKind = "sftp"
	status, err = s.Status()
	if err != nil || status.TransferPresentation != nil {
		t.Fatalf("same names and policy evidence changed another protocol: %+v, %v", status, err)
	}
	expectRaw(status)
}
