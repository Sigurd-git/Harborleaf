package remote

import (
	"context"
	"errors"
	"io"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/rclone/rclone/backend/ftp"
	"github.com/rclone/rclone/backend/sftp"
	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/config/configmap"
)

type rcloneBackend struct {
	filesystem  fs.Fs
	closeOnce   sync.Once
	closeErr    error
	uploadLocks sync.Map
	sftpCommit  func(context.Context, fs.Object, string, *Version) (fs.Object, error)
	sftpPool    *sftpCommitPool
	sshIdentity *sshIdentityGuard
}

func rcloneOptions(config Config) (configmap.Simple, error) {
	registration, err := fs.Find(config.Kind)
	if err != nil {
		return nil, ErrUnsupported
	}
	options := configmap.Simple{}
	// NewFs called directly needs the same defaults normally supplied by rclone's
	// registry mapper, notably encodings, FTP timeouts and SFTP packet sizes.
	for _, option := range registration.Options {
		option.Value = nil
		options[option.Name] = option.String()
	}
	for key, value := range config.Options {
		options[key] = value
	}
	if strings.EqualFold(options["no_check_certificate"], "true") {
		return nil, errors.New("TLS certificate validation is required")
	}
	options["no_check_certificate"] = "false"
	options["ask_password"] = "false"
	if config.Kind == "ftp" {
		return options, nil
	}
	options["disable_hashcheck"] = "true"
	options["shell_type"] = "none"
	options["concurrency"] = "64"
	options["chunk_size"] = "32Ki"
	options["connections"] = "0"
	if options["ssh"] != "" {
		command, err := secureSSH(options["ssh"])
		if err != nil {
			return nil, err
		}
		options["ssh"] = command
	} else {
		if strings.EqualFold(options["known_hosts_file"], "none") || strings.EqualFold(options["pin_host_key"], "true") {
			return nil, errors.New("SSH host key validation is required")
		}
		options["pin_host_key"] = "false"
		if options["known_hosts_file"] == "" && options["host_keys"] == "" {
			home, err := os.UserHomeDir()
			if err != nil {
				return nil, errors.New("SSH known hosts path is required")
			}
			options["known_hosts_file"] = filepath.Join(home, ".ssh", "known_hosts")
		}
	}
	return options, nil
}

// rclone SSH uses space-delimited CSV, not shell quoting. Limit external SSH
// to the application's subsystem command: no master control operations and no
// command-line host key bypass. OpenSSH still owns Host/Match/Include and masters.
func secureSSH(command string) (string, error) {
	var arguments fs.SpaceSepList
	if err := arguments.Set(command); err != nil || len(arguments) < 2 || arguments[0] != "/usr/bin/ssh" {
		return "", errors.New("invalid external SSH command")
	}
	required := []string{"BatchMode=yes", "StrictHostKeyChecking=yes", "UpdateHostKeys=no", "RemoteCommand=none", "ClearAllForwardings=yes", "ForkAfterAuthentication=no", "ConnectTimeout=10"}
	allowed := map[string]bool{}
	for _, option := range required {
		allowed[option] = true
	}
	var paths []string
	host := arguments[len(arguments)-1]
	if host == "" || strings.HasPrefix(host, "-") {
		return "", errors.New("invalid SSH host alias")
	}
	for _, r := range host {
		if !strings.ContainsRune("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-:[]", r) {
			return "", errors.New("invalid SSH host alias")
		}
	}
	for index := 1; index < len(arguments)-1; index++ {
		switch arguments[index] {
		case "-T":
		case "-o":
			index++
			if index >= len(arguments)-1 || !allowed[arguments[index]] {
				return "", errors.New("unsupported external SSH option")
			}
		case "-F", "-S":
			flag := arguments[index]
			index++
			if index >= len(arguments)-1 || arguments[index] == "" || strings.ContainsAny(arguments[index], "\x00\r\n") {
				return "", errors.New("invalid SSH configuration path")
			}
			paths = append(paths, flag, arguments[index])
		default:
			return "", errors.New("unsupported external SSH option")
		}
	}
	secured := fs.SpaceSepList{"/usr/bin/ssh", "-T"}
	for _, option := range required {
		secured = append(secured, "-o", option)
	}
	secured = append(secured, paths...)
	secured = append(secured, host)
	return secured.String(), nil
}

// OpenSSHCommand constructs the same guarded subsystem invocation as the macOS app.
func OpenSSHCommand(host, configPath string) (string, error) {
	arguments := fs.SpaceSepList{"/usr/bin/ssh"}
	if configPath != "" {
		if !filepath.IsAbs(configPath) {
			return "", errors.New("SSH config path must be absolute")
		}
		arguments = append(arguments, "-F", configPath)
	}
	return secureSSH(append(arguments, host).String())
}

func newRclone(ctx context.Context, config Config) (Backend, error) {
	options, err := rcloneOptions(config)
	if err != nil {
		return nil, err
	}
	var identity *sshIdentityGuard
	if config.Kind == "sftp" && options["ssh"] != "" {
		identity, options["ssh"], err = newSSHIdentityGuard(ctx, options["ssh"], config.SSHIdentity)
		if err != nil {
			return nil, err
		}
	}
	ctx, settings := fs.AddConfig(ctx)
	settings.ConnectTimeout = fs.Duration(10 * time.Second)
	settings.Timeout = fs.Duration(time.Minute)
	settings.InsecureSkipVerify = false
	// Do not inherit wire/auth dumps, which can log FTP USER/PASS exchanges.
	settings.Dump = 0
	var filesystem fs.Fs
	if config.Kind == "ftp" {
		filesystem, err = ftp.NewFs(ctx, config.Name, config.Root, options)
	} else {
		filesystem, err = sftp.NewFs(ctx, config.Name, config.Root, options)
	}
	if err != nil {
		if filesystem != nil && filesystem.Features().Shutdown != nil {
			_ = filesystem.Features().Shutdown(ctx)
		}
		return nil, remoteError("connect "+config.Kind, err)
	}
	b := &rcloneBackend{filesystem: filesystem, sshIdentity: identity}
	if config.Kind == "sftp" && (options["ssh"] == "" || (options["server_command"] == "" && options["set_env"] == "")) {
		b.sftpPool = newSFTPCommitPool(func(ctx context.Context) (*sftpCommitSession, error) {
			if options["ssh"] != "" {
				if err := b.checkSSHIdentity(ctx); err != nil {
					return nil, err
				}
				return openExternalSFTPCommitSession(ctx, options, filesystem.Root())
			}
			return openNativeSFTPCommitSession(ctx, options, filesystem.Root())
		})
		b.sftpCommit = func(ctx context.Context, source fs.Object, destination string, expected *Version) (fs.Object, error) {
			if err := b.checkSSHIdentity(ctx); err != nil {
				return nil, err
			}
			if err := b.sftpPool.run(ctx, func(ctx context.Context, session *sftpCommitSession) error {
				return sftpPosixMove(session.client, session.root, source.Remote(), destination, session.encoding, func() error {
					if err := ctx.Err(); err != nil {
						return remoteError("SFTP commit", err)
					}
					return session.checkExpected(destination, expected)
				})
			}); err != nil {
				return nil, err
			}
			return filesystem.NewObject(ctx, destination)
		}
	}
	return b, nil
}

func rcloneVersion(ctx context.Context, entry fs.DirEntry) Version {
	_, isDir := entry.(fs.Directory)
	version := Version{Exists: true, IsDir: isDir, Size: entry.Size()}
	if modTime := entry.ModTime(ctx); !modTime.IsZero() {
		version.ModTime = modTime.UnixNano()
	}
	return version
}

func (b *rcloneBackend) List(ctx context.Context, dir string) ([]Entry, error) {
	dir, err := relativePath(dir)
	if err != nil {
		return nil, err
	}
	entries, err := b.filesystem.List(ctx, dir)
	if err != nil {
		return nil, remoteError("list", err)
	}
	result := make([]Entry, 0, len(entries))
	parent := dir
	if parent == "" {
		parent = "."
	}
	for _, entry := range entries {
		name, err := relativePath(entry.Remote())
		if err != nil || path.Dir(name) != parent {
			return nil, errors.New("invalid remote directory entry")
		}
		if reservedUpload(name) {
			continue
		}
		result = append(result, Entry{Path: name, Version: rcloneVersion(ctx, entry)})
	}
	sort.Slice(result, func(i, j int) bool { return result[i].Path < result[j].Path })
	return result, nil
}

func (b *rcloneBackend) Stat(ctx context.Context, name string) (Version, error) {
	name, err := relativePath(name)
	if err != nil {
		return Version{}, err
	}
	if filesystem, ok := b.filesystem.(*sftp.Fs); ok {
		entry, err := filesystem.StatEntry(ctx, name)
		if err != nil {
			return Version{}, remoteError("stat", err)
		}
		return rcloneVersion(ctx, entry), nil
	}
	if name == "" {
		_, err := b.filesystem.List(ctx, "")
		if err != nil {
			return Version{}, remoteError("stat", err)
		}
		return Version{Exists: true, IsDir: true}, nil
	}
	entry, err := b.filesystem.NewObject(ctx, name)
	if err == nil {
		return rcloneVersion(ctx, entry), nil
	}
	if !errors.Is(err, fs.ErrorObjectNotFound) && !errors.Is(err, fs.ErrorIsDir) && !errors.Is(err, fs.ErrorNotAFile) {
		return Version{}, remoteError("stat", err)
	}
	parent := path.Dir(name)
	if parent == "." {
		parent = ""
	}
	entries, err := b.List(ctx, parent)
	if err != nil {
		return Version{}, err
	}
	for _, entry := range entries {
		if entry.Path == name {
			return entry.Version, nil
		}
	}
	return Version{}, ErrNotFound
}

func (b *rcloneBackend) Open(ctx context.Context, name string, offset, length int64) (io.ReadCloser, error) {
	name, err := relativePath(name)
	if err != nil {
		return nil, err
	}
	if err := validRange(offset, length); err != nil {
		return nil, err
	}
	entry, err := b.filesystem.NewObject(ctx, name)
	if err != nil {
		return nil, remoteError("open", err)
	}
	if length == 0 {
		return io.NopCloser(strings.NewReader("")), nil
	}
	end := int64(-1)
	if length > 0 {
		end = offset + length - 1
	}
	reader, err := entry.Open(ctx, &fs.RangeOption{Start: offset, End: end})
	if err != nil {
		return nil, remoteError("open", err)
	}
	var limited io.Reader = reader
	if length >= 0 {
		limited = io.LimitReader(reader, length)
	}
	stream := &remoteReader{Reader: limited, closer: reader}
	if verifier, ok := reader.(interface{ StatPath() (os.FileInfo, error) }); ok {
		return &verifiedRemoteReader{remoteReader: stream, stat: verifier.StatPath}, nil
	}
	return stream, nil
}

type verifiedRemoteReader struct {
	*remoteReader
	stat func() (os.FileInfo, error)
}

func (reader *verifiedRemoteReader) CurrentVersion() (Version, error) {
	info, err := reader.stat()
	if err != nil {
		return Version{}, remoteError("verify read", err)
	}
	return Version{Exists: true, IsDir: info.IsDir(), Size: info.Size(), ModTime: info.ModTime().UnixNano()}, nil
}

// These checks are advisory. FTP/SFTP cannot close the CAS window; the sync
// layer must perform its own metadata/hash verification and post-write audit.
func (b *rcloneBackend) checkExpected(ctx context.Context, name string, expected *Version) error {
	if expected == nil {
		return nil
	}
	actual, err := b.Stat(ctx, name)
	if errors.Is(err, ErrNotFound) {
		if !expected.Exists {
			return nil
		}
		return ErrConflict
	}
	if err != nil {
		return err
	}
	if !expected.Exists || expected.IsDir != actual.IsDir || expected.Size != actual.Size || (expected.ModTime != 0 && expected.ModTime != actual.ModTime) {
		return ErrConflict
	}
	return nil
}
func (b *rcloneBackend) Mkdir(ctx context.Context, name string) error {
	if err := b.checkSSHIdentity(ctx); err != nil {
		return err
	}
	name, err := relativePath(name)
	if err != nil {
		return err
	}
	return remoteError("mkdir", b.filesystem.Mkdir(ctx, name))
}
func (b *rcloneBackend) Move(ctx context.Context, source, destination string, expected *Version) error {
	if err := b.checkSSHIdentity(ctx); err != nil {
		return err
	}
	source, err := relativePath(source)
	if err != nil {
		return err
	}
	destination, err = relativePath(destination)
	if err != nil {
		return err
	}
	if source == "" || destination == "" {
		return ErrConflict
	}
	if err := b.checkExpected(ctx, source, expected); err != nil {
		return err
	}
	version, err := b.Stat(ctx, source)
	if err != nil {
		return err
	}
	features := b.filesystem.Features()
	if version.IsDir {
		if features.DirMove == nil {
			return ErrUnsupported
		}
		return remoteError("move directory", features.DirMove(ctx, b.filesystem, source, destination))
	}
	if _, isSFTP := b.filesystem.(*sftp.Fs); isSFTP {
		// A namespace rename must preserve an occupied destination. Rclone's
		// general Move deliberately overwrites it (and can Remove+Rename when
		// POSIX rename is absent), which is suitable for neither this operation
		// nor its conflict policy. Standard SFTP RENAME requires no replacement.
		if b.sftpPool == nil {
			return ErrUnsupported
		}
		return b.sftpPool.run(ctx, func(ctx context.Context, session *sftpCommitSession) error {
			if err := b.checkSSHIdentity(ctx); err != nil {
				return err
			}
			if err := session.checkExpected(source, expected); err != nil {
				return err
			}
			if err := session.checkExpected(destination, &Version{}); err != nil {
				return err
			}
			return remoteError("SFTP rename", session.client.Rename(
				session.encoding.FromStandardPath(path.Join(session.root, source)),
				session.encoding.FromStandardPath(path.Join(session.root, destination))))
		})
	}
	if features.Move == nil {
		return ErrUnsupported
	}
	entry, err := b.filesystem.NewObject(ctx, source)
	if err != nil {
		return remoteError("move", err)
	}
	_, err = features.Move(ctx, entry, destination)
	return remoteError("move", err)
}
func (b *rcloneBackend) Delete(ctx context.Context, name string, expected *Version) error {
	if err := b.checkSSHIdentity(ctx); err != nil {
		return err
	}
	name, err := relativePath(name)
	if err != nil {
		return err
	}
	if name == "" {
		return ErrConflict
	}
	if err := b.checkExpected(ctx, name, expected); err != nil {
		return err
	}
	version, err := b.Stat(ctx, name)
	if err != nil {
		return err
	}
	if version.IsDir {
		err := b.filesystem.Rmdir(ctx, name)
		if err == nil {
			return nil
		}
		mapped := remoteError("remove directory", err)
		if errors.Is(mapped, ErrConflict) {
			return mapped
		}
		// FTP translates a 550 RMD (including "not empty") into DirNotFound;
		// SFTP v3 may report only SSH_FX_FAILURE. Recheck before treating either
		// as absence or a retryable failure, without parsing/logging server text.
		entries, listErr := b.filesystem.List(ctx, name)
		if listErr == nil && (len(entries) > 0 || errors.Is(mapped, ErrNotFound)) {
			return ErrConflict
		}
		if errors.Is(mapped, ErrNotFound) && listErr != nil {
			return remoteError("verify directory removal", listErr)
		}
		return mapped
	}
	entry, err := b.filesystem.NewObject(ctx, name)
	if err != nil {
		return remoteError("delete", err)
	}
	return remoteError("delete", entry.Remove(ctx))
}
func (b *rcloneBackend) Conditional() bool { return false }
func (b *rcloneBackend) Close() error {
	b.closeOnce.Do(func() {
		if b.sftpPool != nil {
			b.sftpPool.close()
		}
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		if shutdown := b.filesystem.Features().Shutdown; shutdown != nil {
			b.closeErr = remoteError("close", shutdown(ctx))
		}
	})
	return b.closeErr
}
