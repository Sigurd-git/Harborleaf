package store_test

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/store"
)

const crashExitCode = 73

type recoveryWitness struct {
	OriginalID, DeletedID, CreatedID, ReplacementID uint64
	Volume                                          [16]byte
}

func recoveryBackend() *memoryBackend {
	b := newMemoryBackend(false)
	b.seed("目录/original.txt", "baseline", false)
	b.seed("目录/delete.txt", "delete baseline", false)
	return b
}

func recoveryOptions(directory string) store.Options {
	return store.Options{Path: directory, Volume: testVolume, Identity: "memory-server:/root", CacheBytes: 64 << 20, MinFreeBytes: 1, DirectoryTTL: time.Hour, Transfers: 1}
}

func writeWitness(t *testing.T, directory string, witness recoveryWitness) {
	t.Helper()
	data, err := json.Marshal(witness)
	if err != nil {
		t.Fatal(err)
	}
	file, err := os.OpenFile(filepath.Join(directory, "test-witness.json"), os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0600)
	if err != nil {
		t.Fatal(err)
	}
	_, writeErr := file.Write(data)
	syncErr := file.Sync()
	closeErr := file.Close()
	if writeErr != nil || syncErr != nil || closeErr != nil {
		t.Fatalf("write witness: write=%v sync=%v close=%v", writeErr, syncErr, closeErr)
	}
}

// This helper runs in a fresh copy of the test binary. os.Exit intentionally
// bypasses Store.Close, transaction rollback, WAL checkpoints and all defers.
func TestStoreCrashHelper(t *testing.T) {
	directory := os.Getenv("HARBORLEAF_STORE_TEST_CRASH_DIR")
	if directory == "" {
		t.Skip("subprocess crash fixture")
	}
	stage := os.Getenv("HARBORLEAF_STORE_TEST_CRASH_STAGE")
	opts := recoveryOptions(directory)
	if stage != "acknowledged" {
		opts.Failpoint = func(name string) {
			if name == stage {
				os.Exit(crashExitCode)
			}
		}
	}
	s, err := store.Open(opts)
	if err != nil {
		t.Fatal(err)
	}
	if err := s.Pause(true); err != nil {
		t.Fatal(err)
	}
	b := recoveryBackend()
	if err := s.Start(b.factory); err != nil {
		t.Fatal(err)
	}
	requireRead(t, s, "目录/original.txt", "baseline")
	originalID, err := s.NodeID("目录/original.txt")
	if err != nil {
		t.Fatal(err)
	}
	deletedID, err := s.NodeID("目录/delete.txt")
	if err != nil {
		t.Fatal(err)
	}
	witness := recoveryWitness{OriginalID: originalID, DeletedID: deletedID, Volume: s.VolumeID()}
	writeWitness(t, directory, witness)
	b.setOnline(false)
	if err := s.Sync(""); err == nil {
		t.Fatal("fixture did not enter offline mode")
	}
	switch stage {
	case "before-write-commit", "after-write-commit":
		opened, err := s.OpenFile("目录/original.txt", os.O_RDWR, 0600)
		if err != nil {
			t.Fatal(err)
		}
		// The failpoint is in Write itself, with no preceding truncate event.
		if _, err := opened.Write([]byte("changed!")); err != nil {
			t.Fatal(err)
		}
	case "before-rename-commit", "after-rename-commit":
		if err := s.Rename("目录", "重命名"); err != nil {
			t.Fatal(err)
		}
	case "before-delete-commit", "after-delete-commit":
		if err := s.Remove("目录/delete.txt"); err != nil {
			t.Fatal(err)
		}
	case "acknowledged":
		opened, err := s.OpenFile("目录/original.txt", os.O_RDWR, 0600)
		if err != nil {
			t.Fatal(err)
		}
		if count, err := opened.Write([]byte("changed!")); err != nil || count != len("changed!") {
			t.Fatalf("acknowledged Write = %d, %v", count, err)
		}
		// Do not Close this file: Write's successful return must be sufficient.
		if err := s.Rename("目录", "重命名"); err != nil {
			t.Fatal(err)
		}
		if err := s.Remove("重命名/delete.txt"); err != nil {
			t.Fatal(err)
		}
		requireWrite(t, s, "重命名/delete.txt", "new node, same name")
		witness.ReplacementID, err = s.NodeID("重命名/delete.txt")
		if err != nil {
			t.Fatal(err)
		}
		if err := s.MkdirAll("created/sub", 0700); err != nil {
			t.Fatal(err)
		}
		requireWrite(t, s, "created/sub/new.txt", "acknowledged creation")
		witness.CreatedID, err = s.NodeID("created/sub/new.txt")
		if err != nil {
			t.Fatal(err)
		}
		writeWitness(t, directory, witness)
		os.Exit(crashExitCode)
	default:
		t.Fatalf("unknown crash stage %q", stage)
	}
	t.Fatalf("failpoint %q was not reached", stage)
}

func runCrashChild(t *testing.T, directory, stage string) recoveryWitness {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	command := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestStoreCrashHelper$", "-test.count=1")
	// Clear inherited fixture selectors so a nested test invocation cannot
	// accidentally reuse an unrelated crash directory or stage.
	for _, value := range os.Environ() {
		if !strings.HasPrefix(value, "HARBORLEAF_STORE_TEST_CRASH_") {
			command.Env = append(command.Env, value)
		}
	}
	command.Env = append(command.Env, "HARBORLEAF_STORE_TEST_CRASH_DIR="+directory, "HARBORLEAF_STORE_TEST_CRASH_STAGE="+stage)
	output, err := command.CombinedOutput()
	var exited *exec.ExitError
	if !errors.As(err, &exited) || exited.ExitCode() != crashExitCode {
		t.Fatalf("crash child %s: %v\n%s", stage, err, output)
	}
	data, err := os.ReadFile(filepath.Join(directory, "test-witness.json"))
	if err != nil {
		t.Fatal(err)
	}
	var witness recoveryWitness
	if err := json.Unmarshal(data, &witness); err != nil {
		t.Fatal(err)
	}
	return witness
}

func TestStoreSQLiteCrashRecoveryAcknowledgedWritesAndNamespace(t *testing.T) {
	stages := []string{"acknowledged", "before-write-commit", "after-write-commit", "before-rename-commit", "after-rename-commit", "before-delete-commit", "after-delete-commit"}
	for _, stage := range stages {
		t.Run(stage, func(t *testing.T) {
			directory := t.TempDir()
			witness := runCrashChild(t, directory, stage)
			s, err := store.Open(recoveryOptions(directory))
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() {
				if err := s.Close(); err != nil {
					t.Errorf("recovered Close: %v", err)
				}
			})
			b := recoveryBackend()
			b.setOnline(false)
			if err := s.Start(b.factory); err != nil {
				t.Fatalf("initialized SQLite state did not start offline: %v", err)
			}
			status := requireStatus(t, s)
			if !status.Initialized || status.Online || !status.Paused || s.VolumeID() != witness.Volume {
				t.Fatalf("recovered status/volume incorrect: %+v", status)
			}
			if strings.HasPrefix(stage, "before-") && len(status.Transfers) != 0 {
				t.Fatalf("uncommitted mutation left an orphan queue operation: %+v", status.Transfers)
			}
			if strings.HasPrefix(stage, "after-") {
				kind := "upload"
				if stage == "after-rename-commit" {
					kind = "move"
				} else if stage == "after-delete-commit" {
					kind = "delete"
				}
				if len(status.Transfers) != 1 || status.Transfers[0].Kind != kind || status.Transfers[0].State != "queued" {
					t.Fatalf("committed mutation lost its durable replay operation: stage=%s transfers=%+v", stage, status.Transfers)
				}
			}
			parent := "目录"
			if stage == "acknowledged" || stage == "after-rename-commit" {
				parent = "重命名"
			}
			name := parent + "/original.txt"
			contents := "baseline"
			if stage == "acknowledged" || stage == "after-write-commit" {
				contents = "changed!"
			}
			requireRead(t, s, name, contents)
			id, err := s.NodeID(name)
			if err != nil || id != witness.OriginalID {
				t.Fatalf("recovered inode changed: %d -> %d, %v", witness.OriginalID, id, err)
			}
			resolved, err := s.PathForID(witness.OriginalID)
			if err != nil || strings.TrimPrefix(resolved, "/") != name {
				t.Fatalf("recovered renamed inode resolves to %q, %v; want %q", resolved, err, name)
			}
			if stage == "acknowledged" || stage == "after-delete-commit" {
				if _, err := s.PathForID(witness.DeletedID); !errors.Is(err, os.ErrNotExist) {
					t.Fatalf("deleted ID resurrected after SQLite recovery: %v", err)
				}
			} else if _, err := s.PathForID(witness.DeletedID); err != nil {
				t.Fatalf("uncommitted deletion lost original ID: %v", err)
			}
			if stage == "acknowledged" {
				requireRead(t, s, "重命名/delete.txt", "new node, same name")
				requireRead(t, s, "created/sub/new.txt", "acknowledged creation")
				for name, expected := range map[string]uint64{"重命名/delete.txt": witness.ReplacementID, "created/sub/new.txt": witness.CreatedID} {
					id, err := s.NodeID(name)
					if err != nil || id != expected || id == witness.DeletedID {
						t.Fatalf("recreated/new node identity not durable: %q id=%d expected=%d deleted=%d err=%v", name, id, expected, witness.DeletedID, err)
					}
				}
			} else if stage == "after-delete-commit" {
				if _, err := s.Stat("目录/delete.txt"); !errors.Is(err, os.ErrNotExist) {
					t.Fatalf("committed deletion not durable: %v", err)
				}
			}
		})
	}
}

func TestStoreFreshOfflineStartDoesNotInventBaseline(t *testing.T) {
	b := newMemoryBackend(false)
	b.setOnline(false)
	s, err := store.Open(recoveryOptions(t.TempDir()))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { s.Close() })
	if err := s.Start(b.factory); err == nil {
		t.Fatal("first-ever startup accepted an unavailable remote baseline")
	}
	if status := requireStatus(t, s); status.Initialized || status.Online {
		t.Fatalf("offline fresh store falsely claims baseline: %+v", status)
	}
	if entries, err := s.ReadDir(""); err == nil || len(entries) != 0 {
		t.Fatalf("offline fresh root fabricated listing: %v, %v", entries, err)
	}
	if file, err := s.Create("new.txt"); err == nil {
		if file != nil {
			io.Copy(io.Discard, file)
			file.Close()
		}
		t.Fatal("created without initial root baseline")
	}
}
