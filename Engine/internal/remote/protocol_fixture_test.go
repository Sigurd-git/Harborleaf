package remote

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/rclone/rclone/fs/config/obscure"
	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
)

// Opt-in integration against the very same Python servers as the NFS harness.
// Every server, remote file, key and subprocess belongs to this test's TempDir.
// No existing fixture, service, mount or user credentials are used.
func TestRealProtocolFixtureStagedUploads(t *testing.T) {
	if os.Getenv("CLOUDMOUNT_REAL_FIXTURE") != "1" {
		t.Skip("set CLOUDMOUNT_REAL_FIXTURE=1 to use isolated Python fixture servers")
	}
	for _, kind := range []string{"ftp", "sftp"} {
		t.Run(kind, func(t *testing.T) {
			config, root := startProtocolFixture(t, kind)
			ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
			defer cancel()
			backend, err := New(ctx, config)
			if err != nil {
				t.Fatal(err)
			}
			defer backend.Close()
			if err := backend.Mkdir(ctx, "目录 空 %"); err != nil {
				t.Fatal(err)
			}
			name := "目录 空 %/file %.txt"
			version, err := backend.Put(WithOperationID(ctx, "real-create"), name, strings.NewReader("original"), 8, &Version{})
			if err != nil {
				t.Fatalf("real %s staged create: %v", kind, err)
			}
			_, err = backend.Put(WithOperationID(ctx, "real-partial"), name, io.MultiReader(strings.NewReader("partial"), failingUploadReader{}), 9, &version)
			if err == nil {
				t.Fatal("failed stream succeeded")
			}
			assertFixtureBytes(t, root, name, []byte("original"))
			_, err = backend.Put(WithOperationID(ctx, "real-replace"), name, strings.NewReader("replacement"), 11, &version)
			if err != nil {
				t.Fatalf("real %s POSIX/RNTO replace: %v", kind, err)
			}
			assertFixtureBytes(t, root, name, []byte("replacement"))
			// A stale baseline must preserve externally changed final bytes.
			_, err = backend.Put(WithOperationID(ctx, "real-stale"), name, strings.NewReader("stale"), 5, &version)
			if !errors.Is(err, ErrConflict) {
				t.Fatalf("stale baseline: %v", err)
			}
			assertFixtureBytes(t, root, name, []byte("replacement"))
			large := bytes.Repeat([]byte("abcdefgh"), 1<<20)
			_, err = backend.Put(WithOperationID(ctx, "real-large"), "large.bin", bytes.NewReader(large), int64(len(large)), &Version{})
			if err != nil {
				t.Fatalf("8 MiB staged transfer: %v", err)
			}
			assertFixtureBytes(t, root, "large.bin", large)
			reader, err := backend.Open(ctx, "large.bin", 123, 8192)
			if err != nil {
				t.Fatal(err)
			}
			data, err := io.ReadAll(reader)
			_ = reader.Close()
			if err != nil || !bytes.Equal(data, large[123:123+8192]) {
				t.Fatalf("range read: %v", err)
			}
			var workers sync.WaitGroup
			for index := 0; index < 8; index++ {
				workers.Go(func() {
					name := fmt.Sprintf("parallel-%d.bin", index)
					_, err := backend.Put(WithOperationID(ctx, fmt.Sprintf("real-parallel-%d", index)), name, strings.NewReader("small"), 5, &Version{})
					if err != nil {
						t.Errorf("concurrent %s upload: %v", kind, err)
						return
					}
					assertFixtureBytes(t, root, name, []byte("small"))
				})
			}
			workers.Wait()
			entries, err := backend.List(ctx, "目录 空 %")
			if err != nil || len(entries) != 1 || entries[0].Path != name {
				t.Fatalf("hidden staging list: %+v %v", entries, err)
			}
			if err := backend.Delete(ctx, "目录 空 %", nil); !errors.Is(err, ErrConflict) {
				t.Fatalf("nonempty rmdir must conflict: %v", err)
			}
			t.Logf("fresh adapter: %s create/replace/interruption/stale baseline/8 MiB/range/8 parallel/Rmdir passed", kind)
		})
	}
}

func assertFixtureBytes(t *testing.T, root, name string, want []byte) {
	t.Helper()
	got, err := os.ReadFile(filepath.Join(root, name))
	if err != nil || !bytes.Equal(got, want) {
		t.Errorf("fixture bytes differ for %s (length %d, want %d): %v", name, len(got), len(want), err)
	}
}

func startProtocolFixture(t *testing.T, kind string) (Config, string) {
	t.Helper()
	_, source, _, _ := runtime.Caller(0)
	project := filepath.Clean(filepath.Join(filepath.Dir(source), "../../.."))
	work := t.TempDir()
	root := filepath.Join(work, "remote")
	if err := os.Mkdir(root, 0700); err != nil {
		t.Fatal(err)
	}
	ready := filepath.Join(work, "ready.json")
	key := filepath.Join(work, "server-key")
	log, err := os.Create(filepath.Join(work, "server.log"))
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	uv := os.Getenv("CLOUDMOUNT_UV")
	if uv == "" {
		uv = "uv"
	}
	process := exec.CommandContext(ctx, uv, "run", "python", "scripts/protocol-fixture.py", kind, "--root", root, "--port", "0", "--ready", ready, "--key", key)
	process.Dir = project
	process.Stdout = log
	process.Stderr = log
	if err := process.Start(); err != nil {
		cancel()
		_ = log.Close()
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- process.Wait() }()
	var state struct {
		PID, Port int
		Kind      string
	}
	t.Cleanup(func() {
		defer cancel()
		defer log.Close()
		var owned *os.Process
		if state.PID > 0 {
			owned, _ = os.FindProcess(state.PID)
			if owned != nil {
				_ = owned.Signal(os.Interrupt)
			}
		}
		select {
		case <-done:
		case <-time.After(3 * time.Second):
			if owned != nil {
				_ = owned.Kill()
			}
			cancel()
			<-done
			t.Error("own fixture did not stop")
		}
	})
	deadline := time.NewTimer(15 * time.Second)
	defer deadline.Stop()
	ticker := time.NewTicker(20 * time.Millisecond)
	defer ticker.Stop()
	for state.Port == 0 {
		select {
		case <-deadline.C:
			t.Fatal("isolated fixture startup timed out")
		case <-done:
			t.Fatal("isolated fixture exited before readiness")
		case <-ticker.C:
			data, err := os.ReadFile(ready)
			if err == nil {
				_ = json.Unmarshal(data, &state)
			}
		}
	}
	if state.Kind != kind || state.PID <= 0 {
		t.Fatal("invalid owned fixture readiness")
	}
	password, err := obscure.Obscure("local-fixture-only")
	if err != nil {
		t.Fatal(err)
	}
	options := map[string]string{"host": "127.0.0.1", "port": strconv.Itoa(state.Port), "user": "cloudmount-test", "pass": password}
	if kind == "sftp" {
		private, err := os.ReadFile(key)
		if err != nil {
			t.Fatal(err)
		}
		signer, err := ssh.ParsePrivateKey(private)
		if err != nil {
			t.Fatal(err)
		}
		known := filepath.Join(work, "known-hosts")
		address := fmt.Sprintf("127.0.0.1:%d", state.Port)
		if err := os.WriteFile(known, []byte(knownhosts.Line([]string{address}, signer.PublicKey())+"\n"), 0600); err != nil {
			t.Fatal(err)
		}
		options["known_hosts_file"] = known
	}
	return Config{Kind: kind, Name: "isolated-real-" + kind, Options: options}, root
}
