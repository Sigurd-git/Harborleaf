package remote

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/rclone/rclone/fs"
	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
)

// Regression for cancellation while the constructor owns a stalled connection.
// The test owns every socket/config file; it never closes a shared transport.
func TestRcloneSFTPFactoryCancellationDiagnostic(t *testing.T) {
	for _, mode := range []string{"native", "external"} {
		t.Run(mode, func(t *testing.T) {
			if mode == "external" && runtime.GOOS == "windows" {
				t.Skip("external adapter uses /usr/bin/ssh")
			}
			listener, err := net.Listen("tcp4", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = listener.Close() })
			accepted := make(chan net.Conn, 1)
			go func() {
				connection, err := listener.Accept()
				if err == nil {
					accepted <- connection
				}
			}()
			_, key, err := ed25519.GenerateKey(rand.Reader)
			if err != nil {
				t.Fatal(err)
			}
			signer, err := ssh.NewSignerFromKey(key)
			if err != nil {
				t.Fatal(err)
			}
			known := filepath.Join(t.TempDir(), "known_hosts")
			if err := os.WriteFile(known, []byte(knownhosts.Line([]string{listener.Addr().String()}, signer.PublicKey())+"\n"), 0600); err != nil {
				t.Fatal(err)
			}
			host, port, _ := net.SplitHostPort(listener.Addr().String())
			config := Config{Kind: "sftp", Name: "isolated-cancel-diagnostic", Root: "/", Options: map[string]string{"host": host, "port": port, "user": "fixture", "known_hosts_file": known}}
			var sshConfiguration string
			if mode == "external" {
				sshConfiguration = filepath.Join(t.TempDir(), "ssh_config")
				contents := fmt.Sprintf("Host cancel-fixture\n HostName %s\n Port %s\n User fixture\n UserKnownHostsFile %q\n StrictHostKeyChecking yes\n", host, port, known)
				if err := os.WriteFile(sshConfiguration, []byte(contents), 0600); err != nil {
					t.Fatal(err)
				}
				config.Options["ssh"] = fs.SpaceSepList{"/usr/bin/ssh", "-F", sshConfiguration, "cancel-fixture"}.String()
			}
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			ctx, settings := fs.AddConfig(ctx)
			// A canceled constructor must not use its ordinary retry allowance.
			settings.LowLevelRetries = 10
			done := make(chan error, 1)
			go func() {
				backend, err := New(ctx, config)
				if backend != nil {
					_ = backend.Close()
				}
				done <- err
			}()
			var connection net.Conn
			select {
			case connection = <-accepted:
			case err := <-done:
				t.Fatalf("factory did not reach fixture: %v", err)
			case <-time.After(2 * time.Second):
				t.Fatal("fixture connection not established")
			}
			defer connection.Close()
			// The fixture accepts TCP but deliberately sends no SSH banner.
			cancel()
			started := time.Now()
			select {
			case err := <-done:
				if !errors.Is(err, context.Canceled) {
					t.Fatalf("unexpected early factory result: %v", err)
				}
				t.Logf("factory now honors cancellation after %s", time.Since(started))
			case <-time.After(time.Second):
				_ = connection.Close()
				t.Fatal("factory ignored cancellation for one second")
			}
			if mode == "external" {
				pgrep, err := exec.LookPath("pgrep")
				if err != nil {
					t.Fatal("pgrep required for owned-child absence check")
				}
				output, err := exec.Command(pgrep, "-f", sshConfiguration).Output()
				var exit *exec.ExitError
				if !errors.As(err, &exit) || exit.ExitCode() != 1 || len(strings.TrimSpace(string(output))) != 0 {
					t.Fatalf("owned SSH child remains after factory returned: pids=%q err=%v", output, err)
				}
				t.Log("no owned external SSH child remains; no master/control command used")
			}
		})
	}
}

func TestSFTPFactoryCancellationDuringInitialization(t *testing.T) {
	for _, mode := range []string{"native", "external-master"} {
		for _, stage := range []string{"version", "limits", "root"} {
			for _, reason := range []string{"cancel", "deadline"} {
				t.Run(mode+"/"+stage+"/"+reason, func(t *testing.T) {
					var config Config
					var counters *sftpFixtureCounters
					var checkMaster func()
					if mode == "native" {
						config, _, counters = nativeSFTPFixtureAtStage(t, stage)
					} else {
						config, _, counters, checkMaster = externalSFTPFixtureAtStage(t, stage)
					}
					timeout := 5 * time.Second
					if reason == "deadline" {
						timeout = 500 * time.Millisecond
					}
					ctx, cancel := context.WithTimeout(context.Background(), timeout)
					defer cancel()
					ctx, settings := fs.AddConfig(ctx)
					settings.LowLevelRetries = 10
					done := make(chan error, 1)
					go func() {
						backend, err := New(ctx, config)
						if backend != nil {
							_ = backend.Close()
						}
						done <- err
					}()
					select {
					case <-counters.initializationStalled:
					case err := <-done:
						t.Fatalf("factory did not reach %s: %v", stage, err)
					case <-time.After(time.Second):
						counters.dropConnections()
						t.Fatal("factory did not reach fixture initialization barrier")
					}
					started := time.Now()
					want := context.Canceled
					if reason == "cancel" {
						cancel()
					} else {
						want = context.DeadlineExceeded
					}
					select {
					case err := <-done:
						if !errors.Is(err, want) {
							t.Fatalf("factory returned %v, expected %v", err, want)
						}
					case <-time.After(time.Second):
						counters.dropConnections()
						t.Fatal("factory left a blocked constructor after cancellation/deadline")
					}
					if counters.sessions.Load() != 1 {
						t.Fatalf("canceled initialization retried: sessions=%d", counters.sessions.Load())
					}
					if mode == "native" {
						waitSFTPResources(t, counters, 0, 0)
					} else {
						waitSFTPResources(t, counters, 1, 0)
						checkMaster()
					}
					t.Logf("%s initialization %s returned in %s; no retry or owned session left", stage, reason, time.Since(started))
				})
			}
		}
	}
}

func TestSFTPFactorySuccessDetachesContext(t *testing.T) {
	for _, mode := range []string{"native", "external-master"} {
		t.Run(mode, func(t *testing.T) {
			var config Config
			var root string
			var counters *sftpFixtureCounters
			var checkMaster func()
			if mode == "native" {
				config, root, counters = nativeSFTPFixtureWithCounters(t)
			} else {
				config, root, counters, checkMaster = externalSFTPFixture(t)
			}
			if err := os.WriteFile(filepath.Join(root, "existing"), []byte("data"), 0600); err != nil {
				t.Fatal(err)
			}
			factoryCtx, cancel := context.WithCancel(context.Background())
			defer cancel()
			backend, err := New(factoryCtx, config)
			if err != nil {
				t.Fatal(err)
			}
			defer backend.Close()
			beforeSessions, beforeAuth := counters.sessions.Load(), counters.auth.Load()
			cancel()
			ctx, stop := context.WithTimeout(context.Background(), 5*time.Second)
			defer stop()
			version, err := backend.Stat(ctx, "existing")
			if err != nil || version.Size != 4 {
				t.Fatalf("factory cancel closed ready client: %+v %v", version, err)
			}
			reader, err := backend.Open(ctx, "existing", 0, -1)
			if err != nil {
				t.Fatal(err)
			}
			data, err := io.ReadAll(reader)
			closeErr := reader.Close()
			if err != nil || closeErr != nil || string(data) != "data" {
				t.Fatalf("ready read after cancel: %q %v %v", data, err, closeErr)
			}
			if counters.sessions.Load() != beforeSessions || counters.auth.Load() != beforeAuth {
				t.Fatal("ready client was replaced after factory ctx cancellation")
			}
			_, err = backend.Put(WithOperationID(ctx, "detached-factory"), "created", strings.NewReader("new"), 3, &Version{})
			if err != nil {
				t.Fatal(err)
			}
			if counters.sessions.Load() != beforeSessions+1 {
				t.Fatalf("expected one lazy committer only; sessions=%d baseline=%d", counters.sessions.Load(), beforeSessions)
			}
			if err := backend.Close(); err != nil {
				t.Fatal(err)
			}
			if mode == "native" {
				waitSFTPResources(t, counters, 0, 0)
			} else {
				waitSFTPResources(t, counters, 1, 0)
				checkMaster()
			}
		})
	}
}
