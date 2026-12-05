package remote

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"fmt"
	"path"
	"strings"
)

type operationIDKey struct{}

// WithOperationID gives a mutation its persisted, globally unique journal ID.
// Use the same ID and immutable upload content on retries and after restart.
// IDs are 1..128 ASCII letters, digits, '-' or '_'. Put validates the value.
// WebDAV uses staged PUT+MOVE when this ID is present; FTP/SFTP always stage,
// using a random ID for legacy callers without one. Pending/conflicting upload
// siblings are hidden from List but prevent removal of their parent directory.
func WithOperationID(ctx context.Context, id string) context.Context {
	return context.WithValue(ctx, operationIDKey{}, id)
}

const uploadTemporaryPrefix = ".harborleaf-upload-"

func reservedUpload(name string) bool {
	return strings.HasPrefix(path.Base(name), uploadTemporaryPrefix)
}

func uploadTemporaryPath(ctx context.Context, name string) (string, error) {
	id, supplied := ctx.Value(operationIDKey{}).(string)
	if !supplied {
		var random [16]byte
		if _, err := rand.Read(random[:]); err != nil {
			return "", remoteError("create upload ID", err)
		}
		random[6], random[8] = random[6]&0x0f|0x40, random[8]&0x3f|0x80
		id = fmt.Sprintf("%x-%x-%x-%x-%x", random[:4], random[4:6], random[6:8], random[8:10], random[10:])
	}
	if len(id) == 0 || len(id) > 128 {
		return "", ErrConflict
	}
	for _, character := range id {
		if !strings.ContainsRune("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-", character) {
			return "", ErrConflict
		}
	}
	digest := sha256.Sum256([]byte(name))
	return path.Join(path.Dir(name), fmt.Sprintf("%s%s-%x.tmp", uploadTemporaryPrefix, id, digest[:8])), nil
}
