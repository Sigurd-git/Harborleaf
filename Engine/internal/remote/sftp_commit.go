package remote

import (
	"context"
	"io"
	"os/exec"
	"path"
	"time"

	sftpprotocol "github.com/pkg/sftp"
	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/config/configmap"
	"github.com/rclone/rclone/lib/encoder"
)

type posixRenameClient interface {
	HasExtension(string) (string, bool)
	Getwd() (string, error)
	PosixRename(string, string) error
}

func sftpPosixMove(client posixRenameClient, root, source, destination string, encoding encoder.MultiEncoder, preflight func() error) error {
	if _, supported := client.HasExtension("posix-rename@openssh.com"); !supported {
		return ErrUnsupported // Never call Remove+Rename as a fallback.
	}
	if !path.IsAbs(root) {
		working, err := client.Getwd()
		if err != nil {
			return remoteError("resolve SFTP root", err)
		}
		// Getwd is already a native server path; decode before combining with the
		// configured root and operation paths, which use rclone's standard names.
		root = path.Join(encoding.ToStandardPath(working), root)
	}
	if preflight != nil {
		if err := preflight(); err != nil {
			return err
		}
	}
	return remoteError("POSIX upload rename", client.PosixRename(
		encoding.FromStandardPath(path.Join(root, source)),
		encoding.FromStandardPath(path.Join(root, destination))))
}

// One-shot helper for protocol tests. Backend commits use the persistent pool.
func externalSFTPPosixMove(ctx context.Context, options configmap.Simple, root, source, destination string, preflight func(context.Context) error) error {
	session, err := openExternalSFTPCommitSession(ctx, options, root)
	if err != nil {
		return err
	}
	defer session.close()
	stop := context.AfterFunc(ctx, session.close)
	defer stop()
	return sftpPosixMove(session.client, session.root, source, destination, session.encoding, func() error {
		if preflight == nil {
			return nil
		}
		return preflight(ctx)
	})
}

// Only the configured, validated SSH command is used. One subsystem process
// lives for each pooled client. Agent/PATH/-F/-S/alias are inherited; closing it
// never sends master-control commands or changes ControlMaster configuration.
func openExternalSFTPCommitSession(ctx context.Context, options configmap.Simple, root string) (*sftpCommitSession, error) {
	if options["server_command"] != "" || options["set_env"] != "" {
		return nil, ErrUnsupported // Do not silently commit through a different session.
	}
	var command fs.SpaceSepList
	if err := command.Set(options["ssh"]); err != nil || len(command) < 2 {
		return nil, ErrUnsupported
	}
	var encoding encoder.MultiEncoder
	if err := encoding.Set(options["encoding"]); err != nil {
		return nil, ErrUnsupported
	}
	ctx, cancel := context.WithTimeout(ctx, time.Minute)
	defer cancel()
	arguments := append([]string(nil), command[1:]...)
	arguments = append(arguments, "-s", options["subsystem"])
	process := exec.Command(command[0], arguments...)
	process.Stderr = io.Discard
	process.WaitDelay = time.Second
	input, err := process.StdinPipe()
	if err != nil {
		return nil, remoteError("open SFTP commit", err)
	}
	output, err := process.StdoutPipe()
	if err != nil {
		_ = input.Close()
		return nil, remoteError("open SFTP commit", err)
	}
	if err := process.Start(); err != nil {
		_ = input.Close()
		_ = output.Close()
		return nil, remoteError("start SFTP commit", err)
	}
	owned := &sftpCommitSession{closeResources: func() {
		_ = process.Process.Kill() // This multiplex client is owned; the master is not.
		_ = input.Close()
		_ = output.Close()
		_ = process.Wait()
	}}
	ready := false
	defer func() {
		if !ready {
			owned.close()
		}
	}()
	stop := context.AfterFunc(ctx, owned.close)
	defer stop()
	client, err := sftpprotocol.NewClientPipe(output, input)
	if err != nil {
		return nil, remoteError("connect SFTP commit", err)
	}
	owned.client = client
	if err := owned.initialize(root, encoding); err != nil {
		return nil, err
	}
	stop()
	if err := ctx.Err(); err != nil {
		return nil, remoteError("initialize SFTP commit", err)
	}
	ready = true
	return owned, nil
}
