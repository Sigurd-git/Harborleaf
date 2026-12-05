//go:build !plan9

package sftp

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os/exec"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/rclone/rclone/fs"
)

// ErrSSHHostKeyVerification reports an observed external SSH host-key rejection.
var ErrSSHHostKeyVerification = errors.New("Host key verification failed")

// ErrSSHPermissionDenied reports an observed external SSH authentication rejection.
var ErrSSHPermissionDenied = errors.New("Permission denied")

const sshStderrLimit = 16 * 1024

// Retain only a bounded tail; callers never receive the raw diagnostic bytes.
type sshStderrCapture struct {
	mu   sync.Mutex
	data []byte
}

func (b *sshStderrCapture) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.data == nil {
		b.data = make([]byte, 0, sshStderrLimit)
	}
	if len(p) >= sshStderrLimit {
		b.data = append(b.data[:0], p[len(p)-sshStderrLimit:]...)
	} else {
		if excess := len(b.data) + len(p) - sshStderrLimit; excess > 0 {
			copy(b.data, b.data[excess:])
			b.data = b.data[:len(b.data)-excess]
		}
		b.data = append(b.data, p...)
	}
	return len(p), nil
}

func (b *sshStderrCapture) classification() error {
	b.mu.Lock()
	defer b.mu.Unlock()
	var permission bool
	for line := range strings.SplitSeq(string(b.data), "\n") {
		line = strings.TrimSpace(line)
		if line == "Host key verification failed." || line == "Host key verification failed" {
			return ErrSSHHostKeyVerification
		}
		if strings.Contains(line, ": Permission denied (") && (strings.HasSuffix(line, ").") || strings.HasSuffix(line, ")")) {
			permission = true
		}
	}
	if permission {
		return ErrSSHPermissionDenied
	}
	return nil
}

type sshDiagnosticError struct{ kind, cause error }

func (e *sshDiagnosticError) Error() string   { return e.kind.Error() }
func (e *sshDiagnosticError) Unwrap() []error { return []error{e.kind, e.cause} }

// Implement the sshClient interface for external ssh programs
type sshClientExternal struct {
	f                  *Fs
	session            *sshSessionExternal
	ctx                context.Context
	cancel             context.CancelFunc
	stopInitialization func()
}

func (f *Fs) newSSHClientExternal(ctx context.Context) (sshClient, error) {
	// The process lifetime must outlive a successful caller's initialization ctx.
	processCtx, cancel := context.WithCancel(context.Background())
	return &sshClientExternal{f: f, ctx: processCtx, cancel: cancel,
		stopInitialization: watchInitialization(ctx, cancel)}, nil
}

// Wait for connection to close
func (s *sshClientExternal) Wait() error {
	if s.session == nil {
		return nil
	}
	return s.session.Wait()
}

// Send a keepalive over the ssh connection
func (s *sshClientExternal) SendKeepAlive() {
	// Up to the user to configure -o ServerAliveInterval=20 on their ssh connections
}

// Close the connection
func (s *sshClientExternal) Close() error {
	s.cancel()
	s.stopInitialization()
	if s.session == nil {
		return nil
	}
	return s.session.Close()
}

// NewSession makes a new external SSH connection
func (s *sshClientExternal) NewSession() (sshSession, error) {
	session := s.f.newSSHSessionExternalContext(s.ctx)
	if s.session == nil {
		// Store the first session so Wait() and Close() can use it
		s.session = session
	} else {
		fs.Debugf(s.f, "ssh external: creating additional session")
	}
	return session, nil
}

// CanReuse indicates if this client can be reused
func (s *sshClientExternal) CanReuse() bool {
	if s.session == nil {
		return true
	}
	exited := s.session.exited()
	canReuse := !exited && s.session.runningSFTP
	// fs.Debugf(s.f, "ssh external: CanReuse %v, exited=%v runningSFTP=%v", canReuse, exited, s.session.runningSFTP)
	return canReuse
}

// Check interfaces
var _ sshClient = &sshClientExternal{}

// implement the sshSession interface for external ssh binary
type sshSessionExternal struct {
	f           *Fs
	cmd         *exec.Cmd
	stdin       io.WriteCloser
	cancel      func()
	startCalled bool
	runningSFTP bool
	waitOnce    sync.Once   // ensure Wait() is only called once
	waitErr     error       // result of the Wait() call
	waitDone    atomic.Bool // published only after Cmd.Wait completes
	stderr      sshStderrCapture
}

func (f *Fs) newSSHSessionExternal() *sshSessionExternal {
	return f.newSSHSessionExternalContext(context.Background())
}

func (f *Fs) newSSHSessionExternalContext(parent context.Context) *sshSessionExternal {
	s := &sshSessionExternal{
		f: f,
	}

	// Make a cancellation function for this to call in Close()
	ctx, cancel := context.WithCancel(parent)
	s.cancel = cancel

	// Connect to a remote host and request the sftp subsystem via
	// the 'ssh' command. This assumes that passwordless login is
	// correctly configured.
	ssh := slices.Clone(s.f.opt.SSH)
	s.cmd = exec.CommandContext(ctx, ssh[0], ssh[1:]...)
	s.cmd.Stderr = &s.stderr
	// Close our input before killing a multiplex client, so its master can send
	// EOF to this subsystem even when the server is not producing any output.
	// CommandContext invokes Cancel only after Start, when StdinPipe is fixed.
	s.cmd.Cancel = func() error {
		if s.stdin != nil {
			_ = s.stdin.Close()
		}
		return s.cmd.Process.Kill()
	}

	// Allow the command a short time only to shut down
	s.cmd.WaitDelay = time.Second

	return s
}

// Setenv sets an environment variable that will be applied to any
// command executed by Shell or Run.
func (s *sshSessionExternal) Setenv(name, value string) error {
	return errors.New("ssh external: can't set environment variables")
}

const requestSubsystem = "***Subsystem***:"

// Start runs cmd on the remote host. Typically, the remote
// server passes cmd to the shell for interpretation.
// A Session only accepts one call to Run, Start or Shell.
func (s *sshSessionExternal) Start(cmd string) error {
	if s.startCalled {
		return errors.New("internal error: ssh external: command already running")
	}
	s.startCalled = true

	// Adjust the args
	if strings.HasPrefix(cmd, requestSubsystem) {
		s.cmd.Args = append(s.cmd.Args, "-s", cmd[len(requestSubsystem):])
		s.runningSFTP = true
	} else {
		s.cmd.Args = append(s.cmd.Args, cmd)
		s.runningSFTP = false
	}

	fs.Debugf(s.f, "ssh external: running: %v", fs.SpaceSepList(s.cmd.Args))

	// start the process
	err := s.cmd.Start()
	if err != nil {
		return fmt.Errorf("ssh external: start process: %w", err)
	}

	return nil
}

// RequestSubsystem requests the association of a subsystem
// with the session on the remote host. A subsystem is a
// predefined command that runs in the background when the ssh
// session is initiated
func (s *sshSessionExternal) RequestSubsystem(subsystem string) error {
	return s.Start(requestSubsystem + subsystem)
}

// StdinPipe returns a pipe that will be connected to the
// remote command's standard input when the command starts.
func (s *sshSessionExternal) StdinPipe() (io.WriteCloser, error) {
	rd, err := s.cmd.StdinPipe()
	if err != nil {
		return nil, fmt.Errorf("ssh external: stdin pipe: %w", err)
	}
	s.stdin = rd
	return rd, nil
}

// StdoutPipe returns a pipe that will be connected to the
// remote command's standard output when the command starts.
// There is a fixed amount of buffering that is shared between
// stdout and stderr streams. If the StdoutPipe reader is
// not serviced fast enough it may eventually cause the
// remote command to block.
func (s *sshSessionExternal) StdoutPipe() (io.Reader, error) {
	wr, err := s.cmd.StdoutPipe()
	if err != nil {
		return nil, fmt.Errorf("ssh external: stdout pipe: %w", err)
	}
	return wr, nil
}

// Return whether the command has finished or not
func (s *sshSessionExternal) exited() bool {
	return s.waitDone.Load()
}

// Wait for the command to exit
func (s *sshSessionExternal) Wait() error {
	// Use sync.Once to ensure we only wait for the process once.
	// This is safe even if Wait() is called from multiple goroutines.
	s.waitOnce.Do(func() {
		s.waitErr = s.cmd.Wait()
		// Cmd.Wait joins its stderr copier before classification. Neither EOF nor
		// a canceled/killed process is evidence of an authentication rejection.
		var exit *exec.ExitError
		if errors.As(s.waitErr, &exit) && exit.ExitCode() == 255 {
			if kind := s.stderr.classification(); kind != nil {
				s.waitErr = &sshDiagnosticError{kind: kind, cause: s.waitErr}
			}
		}
		s.waitDone.Store(true)
		if s.waitErr == nil {
			fs.Debugf(s.f, "ssh external: command exited OK")
		} else {
			fs.Debugf(s.f, "ssh external: command exited with error: %v", s.waitErr)
		}
	})
	return s.waitErr
}

// Wait for late stderr after a failed SFTP handshake, then reap this owned
// client even if it closes stdout without exiting. Parent cancellation remains
// active throughout this wait and never targets an existing SSH master.
func (s *sshSessionExternal) initializationFailure(cause error) error {
	done := make(chan error, 1)
	go func() { done <- s.Wait() }()
	timer := time.NewTimer(time.Second)
	defer timer.Stop()
	var err error
	select {
	case err = <-done:
	case <-timer.C:
		s.cancel()
		err = <-done
	}
	if errors.Is(err, ErrSSHHostKeyVerification) || errors.Is(err, ErrSSHPermissionDenied) {
		return err
	}
	return cause
}

// Run runs cmd on the remote host. Typically, the remote
// server passes cmd to the shell for interpretation.
// A Session only accepts one call to Run, Start, Shell, Output,
// or CombinedOutput.
func (s *sshSessionExternal) Run(cmd string) error {
	err := s.Start(cmd)
	if err != nil {
		return err
	}
	return s.Wait()
}

// Close the external ssh
func (s *sshSessionExternal) Close() error {
	fs.Debugf(s.f, "ssh external: close")
	// Cancel the context which kills the process
	s.cancel()
	// Wait for it to finish
	_ = s.Wait()
	return nil
}

// Set the stdout
func (s *sshSessionExternal) SetStdout(wr io.Writer) {
	s.cmd.Stdout = wr
}

// Set the stderr
func (s *sshSessionExternal) SetStderr(wr io.Writer) {
	if wr == nil {
		s.cmd.Stderr = &s.stderr
	} else {
		s.cmd.Stderr = io.MultiWriter(&s.stderr, wr)
	}
}

// Check interfaces
var _ sshSession = &sshSessionExternal{}
