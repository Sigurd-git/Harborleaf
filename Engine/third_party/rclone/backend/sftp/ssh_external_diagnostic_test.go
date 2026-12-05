//go:build !plan9

package sftp

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/rclone/rclone/fs"
)

func TestSSHExternalDiagnosticHelper(t *testing.T) {
	mode := os.Getenv("RCLONE_TEST_SSH_DIAGNOSTIC")
	if mode == "" {
		return
	}
	_ = os.Stdout.Close()
	if ready := os.Getenv("RCLONE_TEST_SSH_READY"); ready != "" {
		_ = os.WriteFile(ready, []byte("ready"), 0600)
	}
	switch mode {
	case "host-late":
		_, _ = os.Stderr.Write(bytes.Repeat([]byte("private-path-sentinel/"), 4096))
		_, _ = fmt.Fprint(os.Stderr, "\nHost key verifi")
		time.Sleep(100 * time.Millisecond)
		_, _ = fmt.Fprintln(os.Stderr, "cation failed.")
	case "permission":
		_, _ = fmt.Fprintln(os.Stderr, "private-user@private-host: Permission denied (publickey).")
	case "other-status", "success":
		_, _ = fmt.Fprintln(os.Stderr, "Host key verification failed.")
		if mode == "success" {
			os.Exit(0)
		}
		os.Exit(7)
	case "unknown":
		_, _ = fmt.Fprintln(os.Stderr, "private-path-sentinel: unexpected EOF")
	case "cancel":
		time.Sleep(time.Minute)
	}
	os.Exit(255)
}

func diagnosticExternalFs() *Fs {
	return &Fs{opt: Options{SSH: fs.SpaceSepList{os.Args[0], "-test.run=^TestSSHExternalDiagnosticHelper$", "--"},
		Subsystem: "sftp", ChunkSize: 32768, Concurrency: 64}}
}

func TestSSHExternalInitializationDiagnostic(t *testing.T) {
	for _, mode := range []string{"host-late", "permission", "unknown", "other-status", "success"} {
		t.Run(mode, func(t *testing.T) {
			t.Setenv("RCLONE_TEST_SSH_DIAGNOSTIC", mode)
			t.Setenv("GORACE", "atexit_sleep_ms=0")
			f := diagnosticExternalFs()
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			client, err := f.newSSHClientExternal(ctx)
			if err != nil {
				t.Fatal(err)
			}
			defer client.Close()
			_, err = f.newSftpClient(client)
			if err == nil {
				t.Fatal("helper without SFTP handshake was accepted")
			}
			session := client.(*sshClientExternal).session
			if !session.exited() || session.cmd.ProcessState == nil {
				t.Fatal("initialization returned before owned child exit and stderr drain")
			}
			want := error(nil)
			if mode == "host-late" {
				want = ErrSSHHostKeyVerification
			} else if mode == "permission" {
				want = ErrSSHPermissionDenied
			}
			if want != nil {
				var exit *exec.ExitError
				if !errors.Is(err, want) || !errors.As(err, &exit) || exit.ExitCode() != 255 {
					t.Fatalf("lost observed classification or actual exit: %v", err)
				}
			} else if errors.Is(err, ErrSSHHostKeyVerification) || errors.Is(err, ErrSSHPermissionDenied) {
				t.Fatalf("inferred authentication failure without qualifying evidence: %v", err)
			}
			for _, private := range []string{"private-path-sentinel", "private-user", "private-host"} {
				if strings.Contains(err.Error(), private) {
					t.Fatalf("raw stderr leaked: %v", err)
				}
			}
		})
	}
}

func TestSSHExternalDiagnosticCancellation(t *testing.T) {
	t.Setenv("RCLONE_TEST_SSH_DIAGNOSTIC", "cancel")
	t.Setenv("GORACE", "atexit_sleep_ms=0")
	ready := filepath.Join(t.TempDir(), "ready")
	t.Setenv("RCLONE_TEST_SSH_READY", ready)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	f := diagnosticExternalFs()
	client, err := f.newSSHClientExternal(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	done := make(chan error, 1)
	go func() { _, err := f.newSftpClient(client); done <- err }()
	deadline := time.Now().Add(2 * time.Second)
	for {
		if _, err := os.Stat(ready); err == nil {
			break
		}
		if time.Now().After(deadline) {
			cancel()
			t.Fatal("owned helper did not reach EOF barrier")
		}
		time.Sleep(time.Millisecond)
	}
	cancel()
	select {
	case err := <-done:
		if err == nil || errors.Is(err, ErrSSHHostKeyVerification) || errors.Is(err, ErrSSHPermissionDenied) {
			t.Fatalf("cancellation was misclassified: %v", err)
		}
		if !client.(*sshClientExternal).session.exited() {
			t.Fatal("cancellation returned before owned child was reaped")
		}
	case <-time.After(time.Second):
		t.Fatal("diagnostic wait delayed cancellation")
	}
}

func TestSSHExternalStderrBoundAndConcurrentAccess(t *testing.T) {
	var output sshStderrCapture
	var workers sync.WaitGroup
	for i := 0; i < 8; i++ {
		workers.Add(1)
		go func() {
			defer workers.Done()
			for j := 0; j < 64; j++ {
				data := bytes.Repeat([]byte("private-path-sentinel"), 2048)
				if n, err := output.Write(data); n != len(data) || err != nil {
					t.Errorf("capture blocked or truncated the caller's write: %d %v", n, err)
				}
				_ = output.classification()
			}
		}()
	}
	workers.Wait()
	_, _ = io.WriteString(&output, "\nHost key verification failed.\n")
	if output.classification() != ErrSSHHostKeyVerification {
		t.Fatal("tail classification was lost after stderr limit")
	}
	output.mu.Lock()
	defer output.mu.Unlock()
	if len(output.data) > sshStderrLimit || cap(output.data) > sshStderrLimit {
		t.Fatalf("stderr storage exceeded bound: len=%d cap=%d", len(output.data), cap(output.data))
	}
}
