package remote

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/rclone/rclone/backend/sftp"
	"github.com/rclone/rclone/fs"
)

func identityProbeCommand(t *testing.T, contents string) (string, string) {
	t.Helper()
	configuration := filepath.Join(t.TempDir(), "ssh config 空")
	if err := os.WriteFile(configuration, []byte(contents), 0600); err != nil {
		t.Fatal(err)
	}
	command, err := secureSSH(fs.SpaceSepList{"/usr/bin/ssh", "-F", configuration, "identity-fixture"}.String())
	if err != nil {
		t.Fatal(err)
	}
	return command, configuration
}

func TestSSHIdentityConfigurationChangesFailClosed(t *testing.T) {
	const common = "Host identity-fixture\n HostName 127.0.0.1\n User original\n Port 12222\n IdentityFile /tmp/original-key\n ControlPath /tmp/original-control\n IdentityAgent /tmp/original-agent\n CertificateFile /tmp/original-certificate\n"
	// ProxyJump and ProxyCommand compete for the same route. Exercise each
	// with only its own directive so the other one cannot mask the change.
	for _, change := range []struct {
		before, after, proxy string
	}{
		{"127.0.0.1", "127.0.0.2", ""},
		{"User original", "User different", ""},
		{"12222", "12223", ""},
		{"original-key", "different-key", ""},
		{"ProxyJump none", "ProxyJump other", " ProxyJump none\n"},
		{"original-control", "different-control", ""},
		{"ProxyCommand none", "ProxyCommand /usr/bin/false", " ProxyCommand none\n"},
		{"original-agent", "different-agent", ""},
		{"original-certificate", "different-certificate", ""},
	} {
		t.Run(change.before, func(t *testing.T) {
			base := common + change.proxy
			command, configuration := identityProbeCommand(t, base)
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			guard, _, err := newSSHIdentityGuard(ctx, command, nil)
			if err != nil {
				t.Fatal(err)
			}
			if err := guard.check(ctx); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(configuration, []byte(strings.Replace(base, change.before, change.after, 1)), 0600); err != nil {
				t.Fatal(err)
			}
			if err := guard.check(ctx); !errors.Is(err, ErrIdentityChanged) {
				t.Fatalf("changed effective target accepted: %v", err)
			}
			if err := os.WriteFile(configuration, []byte(base), 0600); err != nil {
				t.Fatal(err)
			}
			if err := guard.check(ctx); !errors.Is(err, ErrIdentityChanged) {
				t.Fatalf("old backend silently unblocked: %v", err)
			}
			if _, _, err := newSSHIdentityGuard(ctx, command, guard.expected); err != nil {
				t.Fatalf("new verified original target rejected: %v", err)
			}
		})
	}
}

func TestSSHIdentityIncludeAndSuppliedBaseline(t *testing.T) {
	include := filepath.Join(t.TempDir(), "included 空")
	if err := os.WriteFile(include, []byte("Host identity-fixture\n HostName 127.0.0.1\n User original\n Port 12345\n IdentityFile /tmp/key-one\n IdentityFile /tmp/key-two\n"), 0600); err != nil {
		t.Fatal(err)
	}
	command, _ := identityProbeCommand(t, "Include \""+include+"\"\n")
	ctx := context.Background()
	guard, _, err := newSSHIdentityGuard(ctx, command, nil)
	if err != nil {
		t.Fatal(err)
	}
	if guard.expected["identityfile"] != "/tmp/key-one\n/tmp/key-two" {
		t.Fatalf("repeated fields lost: %+v", guard.expected)
	}
	supplied := map[string]string{}
	for key, value := range guard.expected {
		supplied[key] = value
	}
	second, _, err := newSSHIdentityGuard(ctx, command, supplied)
	if err != nil {
		t.Fatal(err)
	}
	supplied["hostname"] = "elsewhere"
	if err := second.check(ctx); err != nil {
		t.Fatalf("caller mutated frozen baseline: %v", err)
	}
	if err := os.WriteFile(include, []byte("Host identity-fixture\n HostName 127.0.0.2\n User original\n Port 12345\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, _, err := newSSHIdentityGuard(ctx, command, guard.expected); !errors.Is(err, ErrIdentityChanged) {
		t.Fatalf("constructor accepted changed Include: %v", err)
	}
}

func TestSSHIdentityPinnedControlPathSpelling(t *testing.T) {
	command, _ := identityProbeCommand(t, "Host identity-fixture\n HostName 127.0.0.1\n User original\n Port 12345\n ControlPath \"/tmp/Harborleaf 空-%C-%%\"\n")
	guard, pinned, err := newSSHIdentityGuard(context.Background(), command, nil)
	if err != nil {
		t.Fatal(err)
	}
	var arguments fs.SpaceSepList
	if err := arguments.Set(pinned); err != nil {
		t.Fatal(err)
	}
	actual, err := resolveSSHIdentity(context.Background(), arguments)
	if err != nil {
		t.Fatalf("pinned fixture ControlPath %q: %v", guard.expected["controlpath"], err)
	}
	if actual["controlpath"] != guard.expected["controlpath"] {
		t.Fatalf("ControlPath changed on pinning: %q -> %q", guard.expected["controlpath"], actual["controlpath"])
	}
}

func externalConfigurationPath(t *testing.T, command string) string {
	t.Helper()
	var arguments fs.SpaceSepList
	if err := arguments.Set(command); err != nil {
		t.Fatal(err)
	}
	for index, argument := range arguments {
		if argument == "-F" && index+1 < len(arguments) {
			return arguments[index+1]
		}
	}
	t.Fatal("missing isolated -F")
	return ""
}

func TestSSHIdentityPinsCheckToSpawnAndLazyConnections(t *testing.T) {
	config, root, counters, checkMaster := externalSFTPFixture(t)
	configuration := externalConfigurationPath(t, config.Options["ssh"])
	original, err := os.ReadFile(configuration)
	if err != nil {
		t.Fatal(err)
	}
	defer os.WriteFile(configuration, original, 0600)
	options, err := rcloneOptions(config)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	guard, pinned, err := newSSHIdentityGuard(ctx, options["ssh"], nil)
	if err != nil {
		t.Fatal(err)
	}
	// Simulate a change after a successful check, before either SSH consumer
	// spawns. The edited target cannot authenticate/connect; fixed argv must
	// retain the original target, user, port and existing master path.
	changed := "Host fixture-committer\n HostName 127.0.0.2\n Port 1\n User changed\n ControlPath none\n"
	if err := os.WriteFile(configuration, []byte(changed), 0600); err != nil {
		t.Fatal(err)
	}
	options["ssh"] = pinned
	filesystem, err := sftp.NewFs(ctx, config.Name, root, options)
	if err != nil {
		t.Fatalf("rclone lazy connection followed edited config: %v", err)
	}
	defer filesystem.Features().Shutdown(context.Background())
	session, err := openExternalSFTPCommitSession(ctx, options, root)
	if err != nil {
		t.Fatalf("safe committer followed edited config: %v", err)
	}
	session.close()
	if counters.auth.Load() != 1 {
		t.Fatalf("pinned connection replaced existing master: auth=%d", counters.auth.Load())
	}
	if err := guard.check(ctx); !errors.Is(err, ErrIdentityChanged) {
		t.Fatalf("unpinned probe missed change: %v", err)
	}
	if err := filesystem.Features().Shutdown(ctx); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(configuration, original, 0600); err != nil {
		t.Fatal(err)
	}
	waitSFTPResources(t, counters, 1, 0)
	checkMaster()
}

func TestSSHIdentityBlocksEveryExternalMutationAndNewCommitter(t *testing.T) {
	config, root, counters, checkMaster := externalSFTPFixture(t)
	configuration := externalConfigurationPath(t, config.Options["ssh"])
	original, err := os.ReadFile(configuration)
	if err != nil {
		t.Fatal(err)
	}
	defer os.WriteFile(configuration, original, 0600)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	backend, err := New(ctx, config)
	if err != nil {
		t.Fatal(err)
	}
	defer backend.Close()
	b := backend.(*rcloneBackend)
	config.SSHIdentity = b.sshIdentity.expected
	if err := os.WriteFile(filepath.Join(root, "keep"), []byte("original"), 0600); err != nil {
		t.Fatal(err)
	}
	changed := strings.ReplaceAll(string(original), "User fixture", "User changed")
	if err := os.WriteFile(configuration, []byte(changed), 0600); err != nil {
		t.Fatal(err)
	}
	before := counters.sessions.Load()
	_, putErr := b.Put(WithOperationID(ctx, "identity-mismatch"), "keep", strings.NewReader("new"), 3, nil)
	for _, err := range []error{putErr, b.Mkdir(ctx, "new-dir"), b.Move(ctx, "keep", "moved", nil), b.Delete(ctx, "keep", nil)} {
		if !errors.Is(err, ErrIdentityChanged) {
			t.Fatalf("mutation accepted changed target: %v", err)
		}
	}
	if _, err := b.sftpPool.acquire(ctx); !errors.Is(err, ErrIdentityChanged) {
		t.Fatalf("lazy committer accepted changed target: %v", err)
	}
	if _, err := New(ctx, config); !errors.Is(err, ErrIdentityChanged) {
		t.Fatalf("new backend accepted stale baseline: %v", err)
	}
	if counters.sessions.Load() != before {
		t.Fatal("changed identity opened another remote channel")
	}
	assertFixtureBytes(t, root, "keep", []byte("original"))
	entries, err := os.ReadDir(root)
	if err != nil || len(entries) != 1 {
		t.Fatalf("identity block mutated remote root: %v %v", entries, err)
	}
	if err := backend.Close(); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(configuration, original, 0600); err != nil {
		t.Fatal(err)
	}
	waitSFTPResources(t, counters, 1, 0)
	checkMaster()
}
