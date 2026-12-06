//go:build !windows

package imageadvice

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"syscall"
)

// npm installations may launch the native tool as a child. Stop the whole
// request on timeout, including that child.
func providerCommand(ctx context.Context, tool string, args []string) (*exec.Cmd, error) {
	cmd := exec.CommandContext(ctx, tool, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error {
		err := syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
		if errors.Is(err, syscall.ESRCH) {
			return os.ErrProcessDone
		}
		return err
	}
	return cmd, nil
}
