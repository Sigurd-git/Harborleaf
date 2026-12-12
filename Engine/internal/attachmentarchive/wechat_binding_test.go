package attachmentarchive

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestWeChatBindingPersistsAcrossConnectionsAndSwitches(t *testing.T) {
	shared := filepath.Join(t.TempDir(), "attachment-archive")
	first, second := filepath.Join(shared, "first"), filepath.Join(shared, "second")
	for _, folder := range []string{first, second} {
		if err := os.MkdirAll(folder, 0700); err != nil {
			t.Fatal(err)
		}
	}
	a, b := strings.Repeat("a", 64), strings.Repeat("b", 64)
	release, err := bindWeChatArchive(t.Context(), first, a, false)
	if err != nil {
		t.Fatal(err)
	}
	for _, switching := range []bool{false, true} {
		if err := tryWeChatBinding(t, second, b, switching); !errors.Is(err, errWeChatBusy) {
			t.Errorf("competing operation while the backup lock is held (switching %v): %v", switching, err)
		}
	}
	release()
	if err := tryWeChatBinding(t, second, b, false); !errors.Is(err, errWeChatBound) {
		t.Fatalf("different backup after releasing the lock: %v", err)
	}
	if err := tryWeChatBinding(t, second, a, false); err != nil {
		t.Fatalf("same target through another connection: %v", err)
	}
	if err := tryWeChatBinding(t, second, b, true); err != nil {
		t.Fatalf("switch to the second target: %v", err)
	}
	if err := tryWeChatBinding(t, first, a, false); !errors.Is(err, errWeChatBound) {
		t.Fatalf("old target once the switch finishes: %v", err)
	}
	if data, err := os.ReadFile(filepath.Join(shared, weChatBindingFile)); err != nil || string(data) != b {
		t.Fatalf("read persisted target: %q, %v", data, err)
	}
}

func TestWeChatBindingUsesWeChatHistoryAcrossProfiles(t *testing.T) {
	shared := filepath.Join(t.TempDir(), "attachment-archive")
	first, second := filepath.Join(shared, "first"), filepath.Join(shared, "second")
	for _, folder := range []string{first, second} {
		if err := os.MkdirAll(folder, 0700); err != nil {
			t.Fatal(err)
		}
	}
	a, b := strings.Repeat("a", 64), strings.Repeat("b", 64)
	old := record{
		ID: "10000000-0000-4000-8000-000000000001", Source: "wechat", Target: a,
		Paths: []string{"account/msg/file/2026-01/report.pdf"}, SHA256: a, Bytes: 31, Stamp: stamp{Size: 31, Links: 1},
	}
	root, err := os.OpenRoot(first)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	lib := library{root: root, dest: destination{identity: a}}
	if inserted, err := lib.insert(old); !inserted || err != nil {
		t.Fatalf("save old WeChat record: %v", err)
	}
	if err := tryWeChatBinding(t, second, b, false); !errors.Is(err, errWeChatBound) {
		t.Fatalf("existing history on another connection: %v", err)
	}
	if _, err := os.Stat(filepath.Join(shared, weChatBindingFile)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("target persisted after rejecting a backup: %v", err)
	}
	if err := tryWeChatBinding(t, first, a, false); err != nil {
		t.Fatalf("continue backups on the existing target: %v", err)
	}
	if err := tryWeChatBinding(t, second, b, true); err != nil {
		t.Fatalf("switch away from historical target: %v", err)
	}
	if saved, err := lib.load(old.ID); err != nil || saved.Source != old.Source {
		t.Fatalf("original history after switch: %+v, %v", saved, err)
	}
}

func tryWeChatBinding(t *testing.T, folder, target string, switching bool) error {
	t.Helper()
	release, err := bindWeChatArchive(t.Context(), folder, target, switching)
	if release != nil {
		release()
	}
	return err
}
