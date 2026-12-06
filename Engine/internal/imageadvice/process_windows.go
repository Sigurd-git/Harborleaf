package imageadvice

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// WindowsCLIEntry returns the absolute provider entry used for model discovery
// and conflict review, including the installed package behind an npm shim.
func WindowsCLIEntry(provider string) (string, error) {
	if provider != "claude" && provider != "codex" {
		return "", errInvalid
	}
	path, err := exec.LookPath(provider)
	if err != nil || !filepath.IsAbs(path) {
		return "", errReply
	}
	return windowsEntry(path)
}

func windowsEntry(tool string) (string, error) {
	if !strings.EqualFold(filepath.Ext(tool), ".cmd") {
		return tool, nil
	}
	name := strings.ToLower(strings.TrimSuffix(filepath.Base(tool), filepath.Ext(tool)))
	var pkg string
	switch name {
	case "codex":
		pkg = filepath.Join("@openai", "codex")
	case "claude":
		pkg = filepath.Join("@anthropic-ai", "claude-code")
	default:
		return "", errReply
	}
	root := filepath.Join(filepath.Dir(tool), "node_modules", pkg)
	data, err := os.ReadFile(filepath.Join(root, "package.json"))
	var manifest struct {
		Bin map[string]string `json:"bin"`
	}
	if err != nil || json.Unmarshal(data, &manifest) != nil {
		return "", errReply
	}
	// Modern Claude packages point at bin/claude.exe; older ones point at
	// cli.js. The installed manifest also identifies Codex's JS launcher.
	entry := filepath.FromSlash(manifest.Bin[name])
	if !filepath.IsLocal(entry) {
		return "", errReply
	}
	path := filepath.Join(root, entry)
	switch strings.ToLower(filepath.Ext(path)) {
	case ".exe", ".js", ".mjs", ".cjs":
	default:
		return "", errReply
	}
	if info, err := os.Stat(path); err != nil || !info.Mode().IsRegular() {
		return "", errReply
	}
	return path, nil
}

// npm shims try the node.exe next to the shim before using PATH.
func windowsNodeFor(entry string) (string, error) {
	for dir := filepath.Dir(entry); dir != filepath.Dir(dir); dir = filepath.Dir(dir) {
		if strings.EqualFold(filepath.Base(dir), "node_modules") {
			node := filepath.Join(filepath.Dir(dir), "node.exe")
			if info, err := os.Stat(node); err == nil && info.Mode().IsRegular() {
				return node, nil
			}
			break
		}
	}
	return exec.LookPath("node.exe")
}

func providerCommand(ctx context.Context, tool string, args []string) (*exec.Cmd, error) {
	tool, err := windowsEntry(tool)
	if err != nil {
		return nil, err
	}
	switch strings.ToLower(filepath.Ext(tool)) {
	case ".js", ".mjs", ".cjs":
		args = append([]string{tool}, args...)
		tool, err = windowsNodeFor(tool)
		if err != nil {
			return nil, errReply
		}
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
