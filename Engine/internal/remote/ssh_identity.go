package remote

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os/exec"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"github.com/rclone/rclone/fs"
	"golang.org/x/sync/singleflight"
)

var sshIdentityKeys = []string{"hostname", "user", "port", "identityfile", "proxyjump", "controlpath", "proxycommand", "identityagent", "certificatefile"}

// The probe retains the unpinned command. Connections use a separate pinned
// command, so a config edit between check and spawn cannot redirect the target.
type sshIdentityGuard struct {
	command  fs.SpaceSepList
	expected map[string]string
	changed  atomic.Bool
	probes   singleflight.Group
}

func canonicalSSHIdentity(values map[string]string) (map[string]string, error) {
	result := make(map[string]string, len(sshIdentityKeys))
	for key, value := range values {
		key = strings.ToLower(key)
		known := false
		for _, allowed := range sshIdentityKeys {
			if key == allowed {
				known = true
				break
			}
		}
		if !known || strings.ContainsAny(value, "\x00\r") {
			return nil, ErrIdentityChanged
		}
		if old, exists := result[key]; exists && old != value {
			return nil, ErrIdentityChanged
		}
		result[key] = value
	}
	for _, key := range []string{"hostname", "user", "port"} {
		if result[key] == "" || strings.ContainsAny(result[key], "\n\t ") {
			return nil, ErrIdentityChanged
		}
	}
	port, err := strconv.Atoi(result["port"])
	if err != nil || port < 1 || port > 65535 {
		return nil, ErrIdentityChanged
	}
	for _, key := range []string{"controlpath", "proxyjump", "proxycommand"} {
		if result[key] == "" {
			result[key] = "none"
		}
		if strings.Contains(result[key], "\n") {
			return nil, ErrIdentityChanged
		}
	}
	if strings.Contains(result["identityagent"], "\n") {
		return nil, ErrIdentityChanged
	}
	return result, nil
}

type sshConfigOutput struct{ bytes.Buffer }

func (b *sshConfigOutput) Write(data []byte) (int, error) {
	if b.Len()+len(data) > 1<<20 {
		return 0, errors.New("SSH configuration output exceeds limit")
	}
	return b.Buffer.Write(data)
}

func resolveSSHIdentity(ctx context.Context, command fs.SpaceSepList) (map[string]string, error) {
	values, err := readSSHIdentity(ctx, command)
	if err != nil {
		return nil, err
	}
	return canonicalSSHIdentity(values)
}

// ArchiveSSHIdentity returns the unpadded ssh -G fields used by existing
// attachment archives. The returned map can also pin subsequent connections.
func ArchiveSSHIdentity(ctx context.Context, command string) (map[string]string, error) {
	var arguments fs.SpaceSepList
	if err := arguments.Set(command); err != nil || len(arguments) < 2 {
		return nil, ErrIdentityChanged
	}
	values, err := readSSHIdentity(ctx, arguments)
	if err != nil {
		return nil, err
	}
	if _, err := canonicalSSHIdentity(values); err != nil {
		return nil, err
	}
	return values, nil
}

func readSSHIdentity(ctx context.Context, command fs.SpaceSepList) (map[string]string, error) {
	ctx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	arguments := append([]string{"-G"}, command[1:]...)
	process := exec.CommandContext(ctx, command[0], arguments...)
	var output sshConfigOutput
	process.Stdout = &output
	process.Stderr = io.Discard
	process.WaitDelay = time.Second
	if err := process.Run(); err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, ErrIdentityChanged // Never expose config output or stderr.
	}
	values := map[string]string{}
	scanner := bufio.NewScanner(bytes.NewReader(output.Bytes()))
	scanner.Buffer(make([]byte, 4096), 1<<20)
	for scanner.Scan() {
		line := scanner.Text()
		index := strings.IndexAny(line, " \t")
		if index < 0 {
			continue
		}
		key, value := strings.ToLower(line[:index]), strings.TrimLeft(line[index:], " \t")
		for _, allowed := range sshIdentityKeys {
			if key == allowed {
				if old, exists := values[key]; exists {
					values[key] = old + "\n" + value
				} else {
					values[key] = value
				}
				break
			}
		}
	}
	if scanner.Err() != nil {
		return nil, ErrIdentityChanged
	}
	return values, nil
}

func newSSHIdentityGuard(ctx context.Context, command string, supplied map[string]string) (*sshIdentityGuard, string, error) {
	var arguments fs.SpaceSepList
	if err := arguments.Set(command); err != nil || len(arguments) < 2 {
		return nil, "", ErrIdentityChanged
	}
	current, err := resolveSSHIdentity(ctx, arguments)
	if err != nil {
		return nil, "", err
	}
	expected := current
	if supplied != nil {
		expected, err = canonicalSSHIdentity(supplied)
		if err != nil {
			return nil, "", err
		}
	}
	guard := &sshIdentityGuard{command: append(fs.SpaceSepList(nil), arguments...), expected: expected}
	if err := guard.compare(current); err != nil {
		return nil, "", err
	}
	// -S is removed before appending the original effective ControlPath. Unlike
	// -o first-value rules, repeated -S uses its last command-line value.
	pinned := fs.SpaceSepList{arguments[0]}
	for index := 1; index < len(arguments)-1; index++ {
		if arguments[index] == "-S" {
			index++
			continue
		}
		pinned = append(pinned, arguments[index])
	}
	for _, key := range []string{"hostname", "user", "port"} {
		pinned = append(pinned, "-o", key+"="+expected[key])
	}
	// ssh -G has already expanded tokens. Protect literal '%' from a second
	// expansion when OpenSSH parses the fixed -S path at connection startup.
	controlPath := strings.ReplaceAll(expected["controlpath"], "%", "%%")
	pinned = append(pinned, "-S", controlPath, arguments[len(arguments)-1])
	return guard, pinned.String(), nil
}

func (g *sshIdentityGuard) compare(current map[string]string) error {
	for _, key := range sshIdentityKeys {
		if current[key] != g.expected[key] {
			g.changed.Store(true)
			return ErrIdentityChanged
		}
	}
	return nil
}

func (g *sshIdentityGuard) check(ctx context.Context) error {
	return g.checkWithResolver(ctx, resolveSSHIdentity)
}

func (g *sshIdentityGuard) checkWithResolver(ctx context.Context, resolve func(context.Context, fs.SpaceSepList) (map[string]string, error)) error {
	if g == nil {
		return nil
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	if g.changed.Load() {
		return ErrIdentityChanged
	}
	// Concurrent mutations can share one in-flight configuration observation.
	// Nothing is cached after completion: the next check starts a fresh ssh -G,
	// including before final commit. Pinned connection arguments still protect
	// the target if configuration changes between observation and spawning.
	result := g.probes.DoChan("configuration", func() (any, error) {
		if g.changed.Load() {
			return nil, ErrIdentityChanged
		}
		current, err := resolve(ctx, g.command)
		if err != nil {
			if errors.Is(err, ErrIdentityChanged) {
				g.changed.Store(true)
			}
			return nil, err
		}
		return nil, g.compare(current)
	})
	select {
	case <-ctx.Done():
		return ctx.Err()
	case observed := <-result:
		return observed.Err
	}
}

func (b *rcloneBackend) checkSSHIdentity(ctx context.Context) error { return b.sshIdentity.check(ctx) }

// IdentityFingerprint lets a journal retain the construction baseline even for
// legacy callers without SSHIdentity. It contains no raw configuration values.
func (b *rcloneBackend) IdentityFingerprint() string {
	if b.sshIdentity == nil {
		return ""
	}
	encoded, _ := json.Marshal(b.sshIdentity.expected)
	digest := sha256.Sum256(encoded)
	return hex.EncodeToString(digest[:])
}
