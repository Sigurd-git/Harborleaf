package remote

import (
	"context"
	"errors"
	"io"
	"net"
	"os"
	"path"
	"path/filepath"
	"strings"
	"testing"

	sftpprotocol "github.com/pkg/sftp"
	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/lib/encoder"
)

type uploadFaultFS struct {
	fs.Fs
	root                                               string
	putNames, moveNames                                []string
	destructiveReadFailure, noMove, failMove, loseMove bool
	afterUpload                                        func()
}

func (f *uploadFaultFS) Put(ctx context.Context, input io.Reader, info fs.ObjectInfo, options ...fs.OpenOption) (fs.Object, error) {
	f.putNames = append(f.putNames, info.Remote())
	if f.destructiveReadFailure {
		// Emulate FTP STOR/SFTP OpenFile truncation and Remove on read failure.
		file, err := os.Create(filepath.Join(f.root, info.Remote()))
		if err != nil {
			return nil, err
		}
		_, err = io.Copy(file, input)
		_ = file.Close()
		if err != nil {
			_ = os.Remove(file.Name())
			return nil, err
		}
	}
	object, err := f.Fs.Put(ctx, input, info, options...)
	if err == nil && f.afterUpload != nil {
		f.afterUpload()
	}
	return object, err
}

func (f *uploadFaultFS) Features() *fs.Features {
	features := *f.Fs.Features()
	if f.noMove {
		features.Move = nil
		return &features
	}
	move := features.Move
	features.Move = func(ctx context.Context, source fs.Object, destination string) (fs.Object, error) {
		f.moveNames = append(f.moveNames, source.Remote()+" -> "+destination)
		if f.failMove {
			return nil, io.EOF
		}
		committed, err := move(ctx, source, destination)
		if err == nil && f.loseMove {
			return nil, io.EOF
		}
		return committed, err
	}
	return &features
}

type failingUploadReader struct{}

func (failingUploadReader) Read([]byte) (int, error) { return 0, io.ErrUnexpectedEOF }

func TestRclonePreflightedUploadRechecksDestinationBeforeCommit(t *testing.T) {
	b, root := localBackend(t)
	fault := &uploadFaultFS{Fs: b.filesystem, root: root}
	b.filesystem = fault
	ctx := WithOperationID(context.Background(), "prepared-create")
	// An external creator races the already successful store baseline check.
	// The final check must still preserve its content after our temporary PUT.
	fault.afterUpload = func() {
		if err := os.WriteFile(filepath.Join(root, "destination"), []byte("other client"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	_, err := b.PutPreflighted(ctx, "destination", strings.NewReader("ours"), 4, &Version{})
	if !errors.Is(err, ErrConflict) {
		t.Fatalf("prepared upload ignored concurrent creation: %v", err)
	}
	if bytes, err := os.ReadFile(filepath.Join(root, "destination")); err != nil || string(bytes) != "other client" {
		t.Fatalf("concurrent destination lost: %q %v", bytes, err)
	}
	if len(fault.moveNames) != 0 {
		t.Fatalf("conflicting upload reached rename: %v", fault.moveNames)
	}
	if _, err := b.PutPreflighted(context.Background(), "unowned", strings.NewReader("ours"), 4, &Version{}); !errors.Is(err, ErrUnsupported) {
		t.Fatalf("preflight shortcut accepted non-journal caller: %v", err)
	}
}

func TestRcloneStagedUploadProtectsOriginal(t *testing.T) {
	for _, scenario := range []string{"stream-error", "changed-destination", "rename-error", "lost-rename-response", "success", "no-move"} {
		t.Run(scenario, func(t *testing.T) {
			b, root := localBackend(t)
			if err := os.WriteFile(filepath.Join(root, "file 空 %"), []byte("original"), 0600); err != nil {
				t.Fatal(err)
			}
			ctx := WithOperationID(context.Background(), "stable-upload-1")
			expected, err := b.Stat(ctx, "file 空 %")
			if err != nil {
				t.Fatal(err)
			}
			fixture := &uploadFaultFS{Fs: b.filesystem, root: root}
			b.filesystem = fixture
			var input io.Reader = strings.NewReader("new content")
			want := "original"
			switch scenario {
			case "stream-error":
				fixture.destructiveReadFailure = true
				input = io.MultiReader(strings.NewReader("partial"), failingUploadReader{})
			case "changed-destination":
				want = "externally changed content"
				fixture.afterUpload = func() {
					if err := os.WriteFile(filepath.Join(root, "file 空 %"), []byte(want), 0600); err != nil {
						t.Error(err)
					}
				}
			case "rename-error":
				fixture.failMove = true
			case "lost-rename-response":
				fixture.loseMove = true
				want = "new content"
			case "success":
				want = "new content"
			case "no-move":
				fixture.noMove = true
			}
			version, err := b.Put(ctx, "file 空 %", input, 11, &expected)
			switch scenario {
			case "changed-destination":
				if !errors.Is(err, ErrConflict) {
					t.Fatalf("version change did not stop commit: %v", err)
				}
			case "no-move":
				if !errors.Is(err, ErrUnsupported) || len(fixture.putNames) != 0 {
					t.Fatalf("unsupported overwrite uploaded: %v", err)
				}
			case "success":
				if err != nil || !version.Exists || version.Size != 11 {
					t.Fatalf("commit: %+v %v", version, err)
				}
			default:
				if !errors.Is(err, ErrOffline) {
					t.Fatalf("ambiguous/failed upload: %v", err)
				}
			}
			data, readErr := os.ReadFile(filepath.Join(root, "file 空 %"))
			if readErr != nil || string(data) != want {
				t.Fatalf("original lost or modified: %q %v want %q", data, readErr, want)
			}
			temporary, _ := uploadTemporaryPath(ctx, "file 空 %")
			for _, uploaded := range fixture.putNames {
				if uploaded != temporary || !reservedUpload(uploaded) {
					t.Fatalf("uploaded directly to user path: %s", uploaded)
				}
			}
			if scenario == "stream-error" || scenario == "changed-destination" {
				if len(fixture.moveNames) != 0 {
					t.Fatal("committed a failed or stale upload")
				}
			}
			if scenario == "lost-rename-response" && len(fixture.moveNames) != 1 {
				t.Fatal("ambiguous rename was replayed")
			}
			entries, listErr := b.List(ctx, "")
			if listErr != nil || len(entries) != 1 || entries[0].Path != "file 空 %" {
				t.Fatalf("temporary upload exposed to pin: %+v %v", entries, listErr)
			}
		})
	}
}

func TestRcloneStagedUploadRetryReusesPathAcrossAdapters(t *testing.T) {
	b, root := localBackend(t)
	ctx := WithOperationID(context.Background(), "stable-retry")
	fixture := &uploadFaultFS{Fs: b.filesystem, root: root, failMove: true}
	b.filesystem = fixture
	if _, err := b.Put(ctx, "new", strings.NewReader("complete"), 8, &Version{}); !errors.Is(err, ErrOffline) {
		t.Fatal(err)
	}
	fixture.failMove = false
	b = &rcloneBackend{filesystem: fixture}
	if _, err := b.Put(ctx, "new", strings.NewReader("complete"), 8, &Version{}); err != nil {
		t.Fatal(err)
	}
	if len(fixture.putNames) != 2 || fixture.putNames[0] != fixture.putNames[1] {
		t.Fatalf("retry created a second temporary name: %v", fixture.putNames)
	}
	if data, err := os.ReadFile(filepath.Join(root, "new")); err != nil || string(data) != "complete" {
		t.Fatalf("retry content: %q %v", data, err)
	}
	if _, err := os.Stat(filepath.Join(root, fixture.putNames[0])); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("successful commit left temporary data")
	}
}

func TestRcloneDirectoryRemovalProtectsHiddenUpload(t *testing.T) {
	b, root := localBackend(t)
	ctx := WithOperationID(context.Background(), "pending-upload")
	if err := b.Mkdir(ctx, "parent"); err != nil {
		t.Fatal(err)
	}
	fixture := &uploadFaultFS{Fs: b.filesystem, root: root, failMove: true}
	b.filesystem = fixture
	if _, err := b.Put(ctx, "parent/new", strings.NewReader("retain"), 6, &Version{}); !errors.Is(err, ErrOffline) {
		t.Fatal(err)
	}
	if entries, err := b.List(ctx, "parent"); err != nil || len(entries) != 0 {
		t.Fatalf("hidden staging listing: %+v %v", entries, err)
	}
	if err := b.Delete(ctx, "parent", nil); !errors.Is(err, ErrConflict) {
		t.Fatalf("deleted a directory with an unfinished upload: %v", err)
	}
	if data, err := os.ReadFile(filepath.Join(root, fixture.putNames[0])); err != nil || string(data) != "retain" {
		t.Fatalf("pending data removed: %q %v", data, err)
	}
}

func TestUploadOperationNames(t *testing.T) {
	ctx := WithOperationID(context.Background(), "op-1")
	a, _ := uploadTemporaryPath(ctx, "dir 空/file %")
	b, _ := uploadTemporaryPath(ctx, "dir 空/file %")
	c, _ := uploadTemporaryPath(ctx, "dir 空/other")
	if a != b || a == c || path.Dir(a) != "dir 空" || !strings.HasSuffix(a, ".tmp") {
		t.Fatalf("unstable or unrelated name: %q %q %q", a, b, c)
	}
	for _, id := range []string{"", "../bad", strings.Repeat("a", 129)} {
		if _, err := uploadTemporaryPath(WithOperationID(ctx, id), "file"); err == nil {
			t.Fatalf("invalid ID accepted: %q", id)
		}
	}
	a, _ = uploadTemporaryPath(context.Background(), "file")
	b, _ = uploadTemporaryPath(context.Background(), "file")
	if a == b {
		t.Fatal("unidentified operations reused a temporary name")
	}
}

type posixClientFixture struct {
	supported                    bool
	working, source, destination string
	calls                        int
}

func (c *posixClientFixture) HasExtension(string) (string, bool) { return "1", c.supported }
func (c *posixClientFixture) Getwd() (string, error)             { return c.working, nil }
func (c *posixClientFixture) PosixRename(source, destination string) error {
	c.source, c.destination = source, destination
	c.calls++
	return nil
}

func TestSFTPUploadCommitRequiresPOSIXRename(t *testing.T) {
	client := &posixClientFixture{working: "/home/space 空"}
	if err := sftpPosixMove(client, "relative root", "dir/temp", "dir/final", encoder.MultiEncoder(0), nil); !errors.Is(err, ErrUnsupported) || client.calls != 0 {
		t.Fatalf("non-POSIX rename attempted: %v", err)
	}
	client.supported = true
	if err := sftpPosixMove(client, "relative root", "dir 空/temp %", "dir 空/final %", encoder.MultiEncoder(0), nil); err != nil {
		t.Fatal(err)
	}
	if client.source != "/home/space 空/relative root/dir 空/temp %" || client.destination != "/home/space 空/relative root/dir 空/final %" || client.calls != 1 {
		t.Fatalf("relative root commit: %+v", client)
	}
	if err := sftpPosixMove(client, "/absolute root 空", "temp", "final", encoder.MultiEncoder(0), nil); err != nil || client.destination != "/absolute root 空/final" {
		t.Fatalf("absolute root commit: %+v %v", client, err)
	}
}

func TestSFTPPosixProtocolPreservesDestinationOnFailure(t *testing.T) {
	root := t.TempDir()
	serverConnection, clientConnection := net.Pipe()
	server, err := sftpprotocol.NewServer(serverConnection, sftpprotocol.WithServerWorkingDirectory(root))
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- server.Serve() }()
	client, err := sftpprotocol.NewClientPipe(clientConnection, clientConnection)
	if err != nil {
		_ = server.Close()
		t.Fatal(err)
	}
	defer func() { _ = client.Close(); _ = server.Close(); <-done }()
	if err := os.WriteFile(filepath.Join(root, "original 空"), []byte("preserve"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := sftpPosixMove(client, root, "missing", "original 空", encoder.MultiEncoder(0), nil); err == nil {
		t.Fatal("missing source rename succeeded")
	}
	if data, err := os.ReadFile(filepath.Join(root, "original 空")); err != nil || string(data) != "preserve" {
		t.Fatalf("failed rename removed destination: %q %v", data, err)
	}
	if err := os.WriteFile(filepath.Join(root, ".cloudmount-upload-test.tmp"), []byte("replace"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := sftpPosixMove(client, root, ".cloudmount-upload-test.tmp", "original 空", encoder.MultiEncoder(0), func() error { return ErrConflict }); !errors.Is(err, ErrConflict) {
		t.Fatal(err)
	}
	if data, _ := os.ReadFile(filepath.Join(root, "original 空")); string(data) != "preserve" {
		t.Fatal("failed final preflight changed destination")
	}
	if err := sftpPosixMove(client, root, ".cloudmount-upload-test.tmp", "original 空", encoder.MultiEncoder(0), nil); err != nil {
		t.Fatal(err)
	}
	if data, err := os.ReadFile(filepath.Join(root, "original 空")); err != nil || string(data) != "replace" {
		t.Fatalf("POSIX replacement: %q %v", data, err)
	}
}
