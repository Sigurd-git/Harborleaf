package imageadvice

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func providerCommand(ctx context.Context, tool string, args []string) (*exec.Cmd, error) {
	// npm's .cmd wrappers require cmd.exe and a second layer of argument
	// parsing. Launch their actual node entry points directly instead.
	if strings.EqualFold(filepath.Ext(tool), ".cmd") {
		var entry string
		switch strings.ToLower(filepath.Base(tool)) {
		case "codex.cmd":
			entry = filepath.Join(filepath.Dir(tool), "node_modules", "@openai", "codex", "bin", "codex.js")
		case "claude.cmd":
			entry = filepath.Join(filepath.Dir(tool), "node_modules", "@anthropic-ai", "claude-code", "cli.js")
		default:
			return nil, errReply
		}
		if info, err := os.Stat(entry); err != nil || !info.Mode().IsRegular() {
			return nil, errReply
		}
		var err error
		tool, err = exec.LookPath("node.exe")
		if err != nil {
			return nil, errReply
		}
		args = append([]string{entry}, args...)
	}
	cmd := exec.CommandContext(ctx, tool, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	cmd.Cancel = func() error {
		// A node launcher may have a native child performing the request.
		cancelCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		kill := exec.CommandContext(cancelCtx, filepath.Join(os.Getenv("SystemRoot"), "System32", "taskkill.exe"), "/PID", strconv.Itoa(cmd.Process.Pid), "/T", "/F")
		kill.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
		if kill.Run() == nil {
			return nil
		}
		return cmd.Process.Kill()
	}
	return cmd, nil
}
