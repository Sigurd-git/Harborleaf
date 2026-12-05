package remote

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/rclone/rclone/fs"
	"golang.org/x/crypto/ssh"
)

func TestSFTPCommitPool4096ReusesAuthenticatedClients(t *testing.T) {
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
			options, err := rcloneOptions(config)
			if err != nil {
				t.Fatal(err)
			}
			var opened atomic.Int64
			pool := newSFTPCommitPool(func(ctx context.Context) (*sftpCommitSession, error) {
				opened.Add(1)
				if mode == "native" {
					return openNativeSFTPCommitSession(ctx, options, root)
				}
				return openExternalSFTPCommitSession(ctx, options, root)
			})
			defer pool.close()
			if opened.Load() != 0 {
				t.Fatal("pool eagerly authenticated")
			}
			ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
			defer cancel()
			var first atomic.Int64
			warm := make(chan struct{})
			var workers sync.WaitGroup
			var committed atomic.Int64
			for worker := 0; worker < 8; worker++ {
				workers.Go(func() {
					for index := 0; index < 512; index++ {
						source := fmt.Sprintf("temp-%d", worker)
						destination := fmt.Sprintf("final 空 %%-%d", worker)
						if err := os.WriteFile(filepath.Join(root, source), []byte{byte(index)}, 0600); err != nil {
							t.Error(err)
							return
						}
						err := pool.run(ctx, func(ctx context.Context, session *sftpCommitSession) error {
							if index == 0 {
								if first.Add(1) == 8 {
									close(warm)
								}
								select {
								case <-warm:
								case <-ctx.Done():
									return ctx.Err()
								}
							}
							expected := Version{Exists: index != 0, Size: 1}
							return sftpPosixMove(session.client, session.root, source, destination, session.encoding, func() error { return session.checkExpected(destination, &expected) })
						})
						if err != nil {
							t.Errorf("commit %d/%d: %v", worker, index, err)
							return
						}
						committed.Add(1)
					}
				})
			}
			workers.Wait()
			if committed.Load() != 4096 || opened.Load() != 8 || counters.sessions.Load() != 8 {
				t.Fatalf("unbounded/repeated setup: commits=%d clients=%d sessions=%d", committed.Load(), opened.Load(), counters.sessions.Load())
			}
			wantAuth := int64(8)
			if mode == "external-master" {
				wantAuth = 1
			}
			if counters.auth.Load() != wantAuth {
				t.Fatalf("authentication per file: got %d want %d", counters.auth.Load(), wantAuth)
			}
			for worker := 0; worker < 8; worker++ {
				assertFixtureBytes(t, root, fmt.Sprintf("final 空 %%-%d", worker), []byte{255})
			}
			pool.close()
			if mode == "native" {
				waitSFTPResources(t, counters, 0, 0)
			} else {
				waitSFTPResources(t, counters, 1, 0)
				checkMaster()
			}
			if err := pool.run(ctx, func(context.Context, *sftpCommitSession) error { return nil }); !errors.Is(err, ErrOffline) {
				t.Fatalf("closed pool accepted lease: %v", err)
			}
			t.Logf("4096 commits: %d authentications, %d pooled SFTP clients; owned sessions closed", counters.auth.Load(), opened.Load())
		})
	}
}

func TestSFTPCommitPoolReconnectsWithoutReplayingRename(t *testing.T) {
	config, root, counters := nativeSFTPFixtureWithCounters(t)
	options, err := rcloneOptions(config)
	if err != nil {
		t.Fatal(err)
	}
	pool := newSFTPCommitPool(func(ctx context.Context) (*sftpCommitSession, error) {
		return openNativeSFTPCommitSession(ctx, options, root)
	})
	defer pool.close()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := os.WriteFile(filepath.Join(root, "source"), []byte("new"), 0600); err != nil {
		t.Fatal(err)
	}
	renames := 0
	err = pool.run(ctx, func(ctx context.Context, session *sftpCommitSession) error {
		renames++
		if err := session.client.PosixRename(filepath.Join(root, "source"), filepath.Join(root, "destination")); err != nil {
			return err
		}
		return remoteError("lost rename response", io.EOF)
	})
	if !errors.Is(err, ErrOffline) || renames != 1 {
		t.Fatalf("ambiguous rename was replayed: %v calls=%d", err, renames)
	}
	assertFixtureBytes(t, root, "destination", []byte("new"))
	err = pool.run(ctx, func(ctx context.Context, session *sftpCommitSession) error {
		return session.checkExpected("destination", &Version{Exists: true, Size: 3})
	})
	if err != nil || counters.auth.Load() != 2 {
		t.Fatalf("failed session not recreated: %v auth=%d", err, counters.auth.Load())
	}
	counters.dropConnections()
	err = pool.run(ctx, func(ctx context.Context, session *sftpCommitSession) error {
		return session.checkExpected("destination", &Version{Exists: true, Size: 3})
	})
	if err == nil {
		t.Fatal("dead transport accepted metadata")
	}
	err = pool.run(ctx, func(ctx context.Context, session *sftpCommitSession) error {
		return session.checkExpected("destination", &Version{Exists: true, Size: 3})
	})
	if err != nil || counters.auth.Load() != 3 {
		t.Fatalf("dropped transport not recreated: %v auth=%d", err, counters.auth.Load())
	}
	// A logical conflict keeps the healthy, authenticated client reusable.
	err = pool.run(ctx, func(ctx context.Context, session *sftpCommitSession) error {
		return session.checkExpected("destination", &Version{Exists: true, Size: 999})
	})
	if !errors.Is(err, ErrConflict) {
		t.Fatalf("missing conflict: %v", err)
	}
	err = pool.run(ctx, func(ctx context.Context, session *sftpCommitSession) error {
		return session.checkExpected("destination", &Version{Exists: true, Size: 3})
	})
	if err != nil || counters.auth.Load() != 3 {
		t.Fatalf("conflict evicted healthy session: %v auth=%d", err, counters.auth.Load())
	}
}

func TestSFTPCommitPoolCancellationAndClose(t *testing.T) {
	config, root, counters := nativeSFTPFixtureWithCounters(t)
	options, err := rcloneOptions(config)
	if err != nil {
		t.Fatal(err)
	}
	pool := newSFTPCommitPool(func(ctx context.Context) (*sftpCommitSession, error) {
		return openNativeSFTPCommitSession(ctx, options, root)
	})
	defer pool.close()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Millisecond)
	err = pool.run(ctx, func(ctx context.Context, session *sftpCommitSession) error { <-ctx.Done(); return ctx.Err() })
	cancel()
	if !errors.Is(err, ErrOffline) {
		t.Fatalf("deadline: %v", err)
	}
	waitSFTPResources(t, counters, 0, 0)
	ctx, cancel = context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if err := pool.run(ctx, func(context.Context, *sftpCommitSession) error { return nil }); err != nil {
		t.Fatal(err)
	}
	// Close a busy client: Wait reads the actual transport until it is closed.
	started := make(chan struct{})
	done := make(chan error, 1)
	go func() {
		done <- pool.run(ctx, func(ctx context.Context, session *sftpCommitSession) error {
			close(started)
			return remoteError("wait for owned SFTP transport", session.client.Wait())
		})
	}()
	<-started
	pool.close()
	select {
	case err := <-done:
		if !errors.Is(err, ErrOffline) {
			t.Fatalf("busy close: %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("busy client did not stop")
	}
	pool.close()
	waitSFTPResources(t, counters, 0, 0)
}

func TestRcloneCloseReleasesPooledSFTPClients(t *testing.T) {
	for _, mode := range []string{"native", "external-master"} {
		t.Run(mode, func(t *testing.T) {
			var config Config
			var counters *sftpFixtureCounters
			var checkMaster func()
			if mode == "native" {
				config, _, counters = nativeSFTPFixtureWithCounters(t)
			} else {
				config, _, counters, checkMaster = externalSFTPFixture(t)
			}
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			backend, err := New(ctx, config)
			if err != nil {
				t.Fatal(err)
			}
			defer backend.Close()
			for index := 0; index < 8; index++ {
				_, err := backend.Put(WithOperationID(ctx, fmt.Sprintf("close-%d", index)), fmt.Sprintf("file-%d", index), strings.NewReader("data"), 4, &Version{})
				if err != nil {
					t.Fatal(err)
				}
			}
			// Sequential calls need only one lazy committer, plus rclone's client.
			if counters.sessions.Load() != 2 {
				t.Fatalf("committer recreated per upload: sessions=%d", counters.sessions.Load())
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

func TestRcloneExternalSSHSessionLossAndClose(t *testing.T) {
	config, root, counters, checkMaster := externalSFTPFixture(t)
	if err := os.WriteFile(filepath.Join(root, "existing"), []byte("data"), 0600); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	backend, err := New(ctx, config)
	if err != nil {
		t.Fatal(err)
	}
	defer backend.Close()
	for round := 0; round < 8; round++ {
		// Closing only server-side subsystem channels makes the actual OpenSSH
		// multiplex child exit. Its existing master/transport remains alive.
		done := make(chan error, 1)
		go func() { _, err := backend.Stat(ctx, "existing"); done <- err }()
		counters.dropSessions()
		select {
		case <-done: // Stat may finish before the drop, or fail with lost response.
		case <-time.After(time.Second):
			t.Fatal("in-flight Stat hung after subsystem disconnect")
		}
		var version Version
		for attempt := 0; attempt < 3; attempt++ {
			version, err = backend.Stat(ctx, "existing")
			if err == nil {
				break
			}
		}
		if err != nil || version.Size != 4 {
			t.Fatalf("could not reconnect after channel loss: %+v %v", version, err)
		}
		checkMaster()
	}
	if counters.auth.Load() != 1 {
		t.Fatalf("reconnection replaced shared authentication/master: %d", counters.auth.Load())
	}
	if err := backend.Close(); err != nil {
		t.Fatal(err)
	}
	waitSFTPResources(t, counters, 1, 0)
	checkMaster()
	t.Logf("8 subsystem disconnects/reconnects, %d authentications; owned clients closed, existing master alive", counters.auth.Load())
}

type completingUploadReader func([]byte) (int, error)

func (r completingUploadReader) Read(buffer []byte) (int, error) { return r(buffer) }

func TestSFTPStagedUploadChecksVersionOnPooledCommitter(t *testing.T) {
	config, root, counters := nativeSFTPFixtureWithCounters(t)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	backend, err := New(ctx, config)
	if err != nil {
		t.Fatal(err)
	}
	defer backend.Close()
	version, err := backend.Put(WithOperationID(ctx, "pool-original"), "destination", strings.NewReader("original"), 8, &Version{})
	if err != nil {
		t.Fatal(err)
	}
	input := io.MultiReader(strings.NewReader("replacement"), completingUploadReader(func([]byte) (int, error) {
		if err := os.WriteFile(filepath.Join(root, "destination"), []byte("concurrent external update"), 0600); err != nil {
			return 0, err
		}
		return 0, io.EOF
	}))
	_, err = backend.Put(WithOperationID(ctx, "pool-conflict"), "destination", input, 11, &version)
	if !errors.Is(err, ErrConflict) {
		t.Fatalf("post-upload pooled preflight missed mutation: %v", err)
	}
	assertFixtureBytes(t, root, "destination", []byte("concurrent external update"))
	if counters.sessions.Load() != 2 {
		t.Fatalf("conflict opened another session: %d", counters.sessions.Load())
	}
}

func waitSFTPResources(t *testing.T, counters *sftpFixtureCounters, transports, sessions int64) {
	t.Helper()
	deadline := time.Now().Add(time.Second)
	for counters.activeTransports.Load() != transports || counters.activeSessions.Load() != sessions {
		if time.Now().After(deadline) {
			t.Fatalf("resource leak: transports=%d sessions=%d want %d/%d", counters.activeTransports.Load(), counters.activeSessions.Load(), transports, sessions)
		}
		time.Sleep(time.Millisecond)
	}
}

func externalSFTPFixture(t *testing.T) (Config, string, *sftpFixtureCounters, func()) {
	return externalSFTPFixtureAtStage(t, "")
}

func externalSFTPFixtureAtStage(t *testing.T, stage string) (Config, string, *sftpFixtureCounters, func()) {
	t.Helper()
	if runtime.GOOS != "darwin" && runtime.GOOS != "linux" {
		t.Skip("requires /usr/bin/ssh")
	}
	_, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(private)
	if err != nil {
		t.Fatal(err)
	}
	config, root, counters := nativeSFTPFixtureAtStage(t, stage, signer.PublicKey())
	block, err := ssh.MarshalPrivateKey(private, "isolated-fixture")
	if err != nil {
		t.Fatal(err)
	}
	identity := filepath.Join(t.TempDir(), "identity")
	if err := os.WriteFile(identity, pem.EncodeToMemory(block), 0600); err != nil {
		t.Fatal(err)
	}
	configuration := filepath.Join(t.TempDir(), "ssh config 空")
	// Unix control sockets have a short path limit; testing.T.TempDir includes
	// the long test name and can exceed it on macOS.
	controlDirectory, err := os.MkdirTemp("/tmp", "cm-ssh-pool-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(controlDirectory) })
	control := filepath.Join(controlDirectory, "master")
	text := fmt.Sprintf("Host fixture-committer\n HostName 127.0.0.1\n Port %s\n User fixture\n IdentityFile %q\n IdentitiesOnly yes\n UserKnownHostsFile %q\n GlobalKnownHostsFile /dev/null\n StrictHostKeyChecking yes\n ControlPath %q\n", config.Options["port"], identity, config.Options["known_hosts_file"], control)
	if err := os.WriteFile(configuration, []byte(text), 0600); err != nil {
		t.Fatal(err)
	}
	// This foreground master is created solely by this test. Backend.Close must
	// leave it running; the fixture cleanup owns its process afterwards.
	master := exec.Command("/usr/bin/ssh", "-T", "-M", "-N", "-F", configuration, "fixture-committer")
	master.Stderr = io.Discard
	if err := master.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = master.Process.Kill(); _ = master.Wait() })
	check := func() {
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		defer cancel()
		if err := exec.CommandContext(ctx, "/usr/bin/ssh", "-F", configuration, "-O", "check", "fixture-committer").Run(); err != nil {
			t.Fatalf("owned fixture master was closed: %v", err)
		}
	}
	deadline := time.Now().Add(3 * time.Second)
	for {
		if _, err := os.Stat(control); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("owned fixture master startup timed out")
		}
		time.Sleep(time.Millisecond)
	}
	check()
	config.Options = map[string]string{"ssh": fs.SpaceSepList{"/usr/bin/ssh", "-F", configuration, "fixture-committer"}.String()}
	if strings.Contains(config.Options["ssh"], "ControlMaster") {
		t.Fatal("overrode master policy")
	}
	return config, root, counters, check
}
