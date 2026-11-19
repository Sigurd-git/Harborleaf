package remote

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/textproto"
	"os"
	"strings"
	"syscall"

	sftpprotocol "github.com/pkg/sftp"
	rclonesftp "github.com/rclone/rclone/backend/sftp"
	"github.com/rclone/rclone/fs"
	"golang.org/x/crypto/ssh/knownhosts"
)

var errAuthentication = errors.New("remote authentication failed")
var errPermission = errors.New("remote access denied")

// DiagnosticCode exposes only confirmed causes, never a server's free text.
func DiagnosticCode(err error) string {
	var hostKey *knownhosts.KeyError
	var ftp *textproto.Error
	var sftp *sftpprotocol.StatusError
	switch {
	case errors.Is(err, ErrIdentityChanged):
		return "identity_changed"
	case errors.Is(err, rclonesftp.ErrSSHHostKeyVerification), errors.As(err, &hostKey):
		return "host_trust"
	case errors.Is(err, errAuthentication), errors.Is(err, rclonesftp.ErrSSHPermissionDenied), errors.As(err, &ftp) && ftp.Code == 530:
		return "authentication"
	case errors.Is(err, errPermission), errors.Is(err, os.ErrPermission), errors.As(err, &sftp) && sftp.Code == 3:
		return "permission_denied"
	case errors.Is(err, ErrNotFound), errors.Is(err, fs.ErrorIsFile):
		return "directory"
	case errors.Is(err, ErrUnsupported):
		return "unsupported"
	case errors.Is(err, ErrOffline), errors.Is(err, context.DeadlineExceeded):
		return "network"
	}
	return ""
}

// New constructs an adapter without changing process environment or rclone's
// global configuration. Options are the lowercase, unprefixed Swift values.
// For WebDAV, allow_unconditional_writes=true permits ordinary mutations when
// read-only probes establish that the server ignores HTTP preconditions. It
// defaults to false and does not change Conditional(): the caller must preflight
// metadata/hash, accept the CAS window, and verify ambiguous mutation results.
func New(ctx context.Context, config Config) (Backend, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if config.Name == "" {
		return nil, errors.New("remote name is required")
	}
	options := make(map[string]string, len(config.Options))
	for key, value := range config.Options {
		key = strings.ToLower(key)
		if previous, exists := options[key]; exists && previous != value {
			return nil, errors.New("duplicate remote configuration key")
		}
		options[key] = value
	}
	config.Options = options
	if kind := options["type"]; kind != "" && kind != config.Kind {
		return nil, errors.New("remote type does not match kind")
	}
	switch config.Kind {
	case "webdav":
		return newWebDAV(config)
	case "ftp", "sftp":
		return newRclone(ctx, config)
	default:
		return nil, ErrUnsupported
	}
}

func relativePath(value string) (string, error) {
	value = strings.TrimSuffix(value, "/")
	if strings.HasPrefix(value, "/") || strings.ContainsAny(value, "\x00\r\n") {
		return "", errors.New("invalid remote relative path")
	}
	if value != "" {
		for _, segment := range strings.Split(value, "/") {
			if segment == "" || segment == "." || segment == ".." {
				return "", errors.New("invalid remote relative path")
			}
		}
	}
	return value, nil
}

// Preserve machine-readable causes without including server-supplied text,
// URL userinfo, configuration values or credentials in an error message.
type operationError struct {
	operation   string
	kind, cause error
}

func (e *operationError) Error() string {
	if e.kind != nil {
		return e.operation + ": " + e.kind.Error()
	}
	return e.operation + ": remote request failed"
}
func (e *operationError) Unwrap() []error {
	causes := []error{}
	if e.kind != nil {
		causes = append(causes, e.kind)
	}
	if e.cause != nil {
		causes = append(causes, e.cause)
	}
	return causes
}
func remoteError(operation string, err error) error {
	if err == nil {
		return nil
	}
	var kind error
	var network net.Error
	var sftpStatus *sftpprotocol.StatusError
	switch {
	case errors.Is(err, ErrIdentityChanged):
		kind = ErrIdentityChanged
	case errors.Is(err, rclonesftp.ErrSSHHostKeyVerification):
		kind = rclonesftp.ErrSSHHostKeyVerification
	case errors.Is(err, rclonesftp.ErrSSHPermissionDenied):
		kind = rclonesftp.ErrSSHPermissionDenied
	case errors.Is(err, context.Canceled):
		kind = context.Canceled
	case errors.Is(err, context.DeadlineExceeded):
		kind = ErrOffline
	case errors.Is(err, fs.ErrorObjectNotFound), errors.Is(err, fs.ErrorDirNotFound), errors.Is(err, os.ErrNotExist):
		kind = ErrNotFound
	case errors.Is(err, fs.ErrorDirectoryNotEmpty), errors.Is(err, fs.ErrorDirExists), errors.Is(err, syscall.ENOTEMPTY), errors.Is(err, os.ErrExist),
		errors.As(err, &sftpStatus) && sftpStatus.Code == 18: // SSH_FX_DIR_NOT_EMPTY (SFTP v6)
		kind = ErrConflict
	case errors.Is(err, fs.ErrorNotImplemented), errors.Is(err, fs.ErrorCantMove), errors.Is(err, fs.ErrorCantDirMove):
		kind = ErrUnsupported
	case errors.As(err, &network), errors.Is(err, io.EOF), errors.Is(err, io.ErrUnexpectedEOF):
		kind = ErrOffline
	case errors.As(err, &sftpStatus) && (sftpStatus.Code == 6 || sftpStatus.Code == 7): // SSH_FX_NO_CONNECTION / CONNECTION_LOST
		kind = ErrOffline
	}
	return &operationError{operation: operation, kind: kind, cause: err}
}
func statusError(operation string, status int) error {
	var kind error
	switch status {
	case 401:
		kind = errAuthentication
	case 403:
		kind = errPermission
	case 404, 410:
		kind = ErrNotFound
	case 409, 412:
		kind = ErrConflict
	case 408, 429, 500, 502, 503, 504:
		kind = ErrOffline
	case 405, 501:
		kind = ErrUnsupported
	}
	return &operationError{operation: fmt.Sprintf("%s (HTTP %d)", operation, status), kind: kind}
}

type remoteReader struct {
	io.Reader
	closer io.Closer
}

func (r *remoteReader) Read(p []byte) (int, error) {
	n, err := r.Reader.Read(p)
	if err != nil && err != io.EOF {
		err = remoteError("read", err)
	}
	return n, err
}
func (r *remoteReader) Close() error { return remoteError("close read", r.closer.Close()) }

// Open takes an offset and byte count; length < 0 reads to EOF.
func validRange(offset, length int64) error {
	if offset < 0 || (length > 0 && offset > int64(^uint64(0)>>1)-length) {
		return errors.New("invalid remote read range")
	}
	return nil
}
