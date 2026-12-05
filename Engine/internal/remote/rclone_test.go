package remote

import (
	"context"
	"errors"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	sftpprotocol "github.com/pkg/sftp"
	"github.com/rclone/rclone/backend/local"
	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/config/configmap"
)

func TestRcloneOptionsAndSSHCSV(t *testing.T) {
	command := fs.SpaceSepList{"/usr/bin/ssh", "-T", "-o", "StrictHostKeyChecking=yes", "-F", "/tmp/SSH 配置 with spaces", "-S", "/tmp/控制 socket", "fixture-alias"}.String()
	config := Config{Kind: "sftp", Name: "test", Root: "/绝对 root", Options: map[string]string{"ssh": command, "concurrency": "1", "chunk_size": "1Ki", "connections": "2", "shell_type": "unix", "disable_hashcheck": "false"}}
	options, err := rcloneOptions(config)
	if err != nil {
		t.Fatal(err)
	}
	for key, want := range map[string]string{"concurrency": "64", "chunk_size": "32Ki", "connections": "0", "shell_type": "none", "disable_hashcheck": "true"} {
		if options[key] != want {
			t.Fatalf("%s: %s want %s", key, options[key], want)
		}
	}
	var parsed fs.SpaceSepList
	if err := parsed.Set(options["ssh"]); err != nil {
		t.Fatal(err)
	}
	joined := strings.Join(parsed, "\x00")
	for _, value := range []string{"/tmp/SSH 配置 with spaces", "/tmp/控制 socket", "fixture-alias", "BatchMode=yes", "StrictHostKeyChecking=yes", "UpdateHostKeys=no", "RemoteCommand=none", "ClearAllForwardings=yes", "ForkAfterAuthentication=no", "ConnectTimeout=10"} {
		if !strings.Contains(joined, value) {
			t.Fatalf("lost SSH argument %q", value)
		}
	}
	if strings.Contains(joined, "ControlMaster") {
		t.Fatal("overrode master setting")
	}
	if config.Options["concurrency"] != "1" || config.Options["ssh"] != command {
		t.Fatal("mutated caller options")
	}
	for _, unsafe := range []fs.SpaceSepList{
		{"/usr/bin/ssh", "-o", "StrictHostKeyChecking=no", "alias"},
		{"/usr/bin/ssh", "-o", "UserKnownHostsFile=/dev/null", "alias"},
		{"/usr/bin/ssh", "-o", "ControlMaster=no", "alias"},
		{"/usr/bin/ssh", "-O", "exit", "alias"},
		{"/usr/bin/ssh", "-F", "config", "-bad-host"},
		{"/bin/sh", "-c", "ssh alias"},
	} {
		if _, err := secureSSH(unsafe.String()); err == nil {
			t.Fatalf("accepted unsafe SSH command: %v", unsafe)
		}
	}
	for _, options := range []map[string]string{{"known_hosts_file": "none"}, {"pin_host_key": "true"}, {"no_check_certificate": "true"}} {
		if _, err := rcloneOptions(Config{Kind: "sftp", Options: options}); err == nil {
			t.Fatal("accepted unsafe native SSH options")
		}
	}
	ftpOptions, err := rcloneOptions(Config{Kind: "ftp", Options: map[string]string{}})
	if err != nil {
		t.Fatal(err)
	}
	if ftpOptions["encoding"] == "" || ftpOptions["close_timeout"] == "" {
		t.Fatal("missing registry defaults")
	}
}

// Use rclone's local backend only inside a test temporary directory. This
// exercises the shared adapter's file/directory routing without real accounts.
func localBackend(t *testing.T) (*rcloneBackend, string) {
	t.Helper()
	root := t.TempDir()
	filesystem, err := local.NewFs(context.Background(), "fixture", root, configmap.Simple{})
	if err != nil {
		t.Fatal(err)
	}
	b := &rcloneBackend{filesystem: filesystem}
	t.Cleanup(func() { b.Close() })
	return b, root
}
func TestRcloneOperationsAndDirectoryMove(t *testing.T) {
	b, _ := localBackend(t)
	ctx := context.Background()
	if b.Conditional() {
		t.Fatal("rclone adapter claimed CAS")
	}
	if err := b.Mkdir(ctx, "dir 空"); err != nil {
		t.Fatal(err)
	}
	version, err := b.Put(ctx, "dir 空/文件 %", strings.NewReader("0123456789"), 10, &Version{})
	if err != nil || !version.Exists || version.Size != 10 || version.Hash != "" {
		t.Fatalf("put: %+v %v", version, err)
	}
	if got := readRemote(t, b, "dir 空/文件 %", 2, 4); got != "2345" {
		t.Fatal(got)
	}
	entries, err := b.List(ctx, "dir 空")
	if err != nil || len(entries) != 1 || entries[0].Path != "dir 空/文件 %" {
		t.Fatalf("list: %+v %v", entries, err)
	}
	if _, err := b.Put(ctx, "dir 空/文件 %", strings.NewReader("bad"), 3, &Version{}); !errors.Is(err, ErrConflict) {
		t.Fatalf("advisory create check: %v", err)
	}
	if err := b.Move(ctx, "dir 空", "renamed", nil); err != nil {
		t.Fatal(err)
	}
	if version, err := b.Stat(ctx, "renamed"); err != nil || !version.IsDir {
		t.Fatalf("directory stat: %+v %v", version, err)
	}
	if err := b.Delete(ctx, "renamed", nil); err == nil {
		t.Fatal("removed nonempty directory")
	}
	if err := b.Move(ctx, "renamed/文件 %", "renamed/new", nil); err != nil {
		t.Fatal(err)
	}
	if err := b.Delete(ctx, "renamed/new", nil); err != nil {
		t.Fatal(err)
	}
	if err := b.Delete(ctx, "renamed", nil); err != nil {
		t.Fatal(err)
	}
	if _, err := b.Stat(ctx, "renamed"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing directory: %v", err)
	}
	if _, err := b.Open(ctx, "missing", 0, -1); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing object: %v", err)
	}
	if err := b.Delete(ctx, "", nil); !errors.Is(err, ErrConflict) {
		t.Fatalf("root deletion: %v", err)
	}
}

type arrivingFileFS struct {
	fs.Fs
	root          string
	rmdirCalled   bool
	errorToReturn error
}

func (f *arrivingFileFS) Rmdir(ctx context.Context, name string) error {
	f.rmdirCalled = true
	if err := os.WriteFile(filepath.Join(f.root, name, "arrived"), []byte("keep"), 0600); err != nil {
		return err
	}
	if f.errorToReturn != nil {
		return f.errorToReturn
	}
	return f.Fs.Rmdir(ctx, name)
}
func TestRcloneRmdirProtectsArrivingFiles(t *testing.T) {
	b, root := localBackend(t)
	ctx := context.Background()
	if err := b.Mkdir(ctx, "empty"); err != nil {
		t.Fatal(err)
	}
	fixture := &arrivingFileFS{Fs: b.filesystem, root: root}
	b.filesystem = fixture
	if err := b.Delete(ctx, "empty", nil); !errors.Is(err, ErrConflict) {
		t.Fatalf("arriving file did not cancel removal: %v", err)
	}
	if !fixture.rmdirCalled {
		t.Fatal("did not call Rmdir")
	}
	data, err := os.ReadFile(filepath.Join(root, "empty", "arrived"))
	if err != nil || string(data) != "keep" {
		t.Fatalf("new file lost: %q %v", data, err)
	}
}

func TestRcloneNonemptyDirectoryErrorsAreConflicts(t *testing.T) {
	for _, test := range []struct {
		name string
		err  error
	}{
		{"rclone nonempty", fs.ErrorDirectoryNotEmpty},
		{"OS nonempty", &os.PathError{Op: "rmdir", Path: "redacted", Err: syscall.ENOTEMPTY}},
		{"SFTP directory not empty", &sftpprotocol.StatusError{Code: 18}},
	} {
		t.Run(test.name, func(t *testing.T) {
			if err := remoteError("remove directory", test.err); !errors.Is(err, ErrConflict) {
				t.Fatal(err)
			}
		})
	}
	for _, test := range []struct {
		name string
		err  error
	}{
		{"FTP 550 translated to missing", fs.ErrorDirNotFound},
		{"SFTP generic failure", &sftpprotocol.StatusError{Code: 4}},
	} {
		t.Run(test.name, func(t *testing.T) {
			b, root := localBackend(t)
			ctx := context.Background()
			if err := b.Mkdir(ctx, "empty"); err != nil {
				t.Fatal(err)
			}
			b.filesystem = &arrivingFileFS{Fs: b.filesystem, root: root, errorToReturn: test.err}
			if err := b.Delete(ctx, "empty", nil); !errors.Is(err, ErrConflict) || errors.Is(err, ErrNotFound) {
				t.Fatalf("ambiguous Rmdir did not map nonempty to conflict: %v", err)
			}
			if data, err := os.ReadFile(filepath.Join(root, "empty", "arrived")); err != nil || string(data) != "keep" {
				t.Fatalf("new file lost: %q %v", data, err)
			}
		})
	}
}

func TestSafeErrorsAndConfiguration(t *testing.T) {
	secret := errors.New("password=do-not-log-this")
	err := remoteError("put", &url.Error{Op: "PUT", URL: "https://user:password@example.invalid", Err: secret})
	if strings.Contains(err.Error(), "password") || strings.Contains(err.Error(), "example.invalid") || !errors.Is(err, secret) {
		t.Fatalf("unsafe error: %v", err)
	}
	if !errors.Is(remoteError("read", io.ErrUnexpectedEOF), ErrOffline) || !errors.Is(remoteError("read", io.ErrUnexpectedEOF), io.ErrUnexpectedEOF) {
		t.Fatal("lost EOF classification")
	}
	for _, name := range []string{"../file", "/absolute", "dir/../file", "dir//file", "file\x00"} {
		if _, err := relativePath(name); err == nil {
			t.Fatalf("accepted path %q", name)
		}
	}
	if _, err := New(context.Background(), Config{Kind: "unknown", Name: "fixture"}); !errors.Is(err, ErrUnsupported) {
		t.Fatal(err)
	}
	if _, err := New(context.Background(), Config{Kind: "webdav", Name: "fixture", Options: map[string]string{"type": "ftp"}}); err == nil {
		t.Fatal("accepted mismatched kind")
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := New(ctx, Config{Kind: "webdav", Name: "fixture"}); !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
	if !errors.Is(remoteError("timeout", context.DeadlineExceeded), ErrOffline) {
		t.Fatal("timeout not offline")
	}
	if retryDelay("999999999999999999", 0) != 30*time.Second {
		t.Fatal("unbounded retry-after")
	}
}
