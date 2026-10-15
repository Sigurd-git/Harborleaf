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
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	rclonesftp "github.com/rclone/rclone/backend/sftp"
	"github.com/rclone/rclone/fs"
	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
)

func TestExternalSSHFirstConnectionDiagnostics(t *testing.T) {
	if runtime.GOOS != "darwin" && runtime.GOOS != "linux" {
		t.Skip("requires /usr/bin/ssh")
	}
	for _, mode := range []string{"host-key", "client-key", "valid"} {
		t.Run(mode, func(t *testing.T) {
			_, clientKey, err := ed25519.GenerateKey(rand.Reader)
			if err != nil {
				t.Fatal(err)
			}
			trusted, err := ssh.NewSignerFromKey(clientKey)
			if err != nil {
				t.Fatal(err)
			}
			config, root, counters := nativeSFTPFixtureWithCounters(t, trusted.PublicKey())
			directory := t.TempDir()
			known := config.Options["known_hosts_file"]
			if mode == "host-key" {
				known = filepath.Join(directory, "private-path-sentinel-known-hosts")
				line := knownhosts.Line([]string{"127.0.0.1:" + config.Options["port"]}, trusted.PublicKey())
				if err := os.WriteFile(known, []byte(line+"\n"), 0600); err != nil {
					t.Fatal(err)
				}
			}
			if mode == "client-key" {
				_, clientKey, err = ed25519.GenerateKey(rand.Reader)
				if err != nil {
					t.Fatal(err)
				}
			}
			block, err := ssh.MarshalPrivateKey(clientKey, "isolated fixture")
			if err != nil {
				t.Fatal(err)
			}
			identity := filepath.Join(directory, "private-path-sentinel-key")
			if err := os.WriteFile(identity, pem.EncodeToMemory(block), 0600); err != nil {
				t.Fatal(err)
			}
			configuration := filepath.Join(directory, "private-path-sentinel-config")
			contents := fmt.Sprintf("Host diagnostic-fixture\n HostName 127.0.0.1\n Port %s\n User private-user-sentinel\n IdentityFile %q\n IdentitiesOnly yes\n IdentityAgent none\n UserKnownHostsFile %q\n GlobalKnownHostsFile /dev/null\n PreferredAuthentications publickey\n PasswordAuthentication no\n StrictHostKeyChecking yes\n ControlMaster no\n ControlPath none\n", config.Options["port"], identity, known)
			if err := os.WriteFile(configuration, []byte(contents), 0600); err != nil {
				t.Fatal(err)
			}
			config.Options["ssh"] = fs.SpaceSepList{"/usr/bin/ssh", "-F", configuration, "diagnostic-fixture"}.String()
			ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
			defer cancel()
			ctx, settings := fs.AddConfig(ctx)
			settings.LowLevelRetries = 10
			backend, err := New(ctx, config)
			if backend != nil {
				defer backend.Close()
			}
			if mode == "valid" {
				if err != nil || backend == nil {
					t.Fatalf("valid isolated trust/key was rejected: %v", err)
				}
				if err := os.WriteFile(filepath.Join(root, "file"), []byte("verified"), 0600); err != nil {
					t.Fatal(err)
				}
				version, err := backend.Stat(ctx, "file")
				if err != nil || version.Size != 8 {
					t.Fatalf("valid connection unusable: %+v %v", version, err)
				}
				return
			}
			want := rclonesftp.ErrSSHHostKeyVerification
			if mode == "client-key" {
				want = rclonesftp.ErrSSHPermissionDenied
			}
			if backend != nil || !errors.Is(err, want) || !strings.Contains(err.Error(), want.Error()) || errors.Is(err, ErrOffline) {
				t.Fatalf("real SSH rejection lost its observed diagnostic: %v", err)
			}
			for _, private := range []string{directory, "private-path-sentinel", "private-user-sentinel", "diagnostic-fixture"} {
				if strings.Contains(err.Error(), private) {
					t.Fatalf("private diagnostic leaked: %v", err)
				}
			}
			if counters.auth.Load() != 0 || counters.sessions.Load() != 0 {
				t.Fatal("rejected trust/client key created an authenticated session")
			}
			waitSFTPResources(t, counters, 0, 0)
			t.Logf("actual /usr/bin/ssh rejected %s: %v; no authentication/session or private path", mode, err)
		})
	}
}

func TestSSHDiagnosticErrorPreservationDoesNotInferEOF(t *testing.T) {
	for _, kind := range []error{rclonesftp.ErrSSHHostKeyVerification, rclonesftp.ErrSSHPermissionDenied} {
		err := remoteError("connect sftp", fmt.Errorf("private-path-sentinel: %w", kind))
		if !errors.Is(err, kind) || err.Error() != "connect sftp: "+kind.Error() {
			t.Fatalf("known diagnostic lost or leaked: %v", err)
		}
	}
	for _, cause := range []error{io.EOF, io.ErrUnexpectedEOF, context.DeadlineExceeded} {
		err := remoteError("connect sftp", cause)
		if !errors.Is(err, cause) || !errors.Is(err, ErrOffline) || errors.Is(err, rclonesftp.ErrSSHHostKeyVerification) || errors.Is(err, rclonesftp.ErrSSHPermissionDenied) {
			t.Fatalf("inferred authentication cause: %v", err)
		}
	}
}
