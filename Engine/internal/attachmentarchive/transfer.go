package attachmentarchive

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net/textproto"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	"github.com/rclone/rclone/fs/config/obscure"
)

var errArchiveChecksum = errors.New("archive checksum mismatch")
var errArchiveRequest = errors.New("invalid archive request")
var archiveUUID = regexp.MustCompile(`^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$`)

const archiveManifestLimit = 1 << 20

type archiveProgressKey struct{}
type archivePhaseKey struct{}

// A bounded-rate, numeric-only stream for the native UI. No paths or command output.
type archiveBytes struct {
	phase        string
	out          io.Writer
	count, total int64
	last         time.Time
}

func (p *archiveBytes) Write(b []byte) (int, error) {
	p.count += int64(len(b))
	if time.Since(p.last) >= 250*time.Millisecond || p.count == p.total {
		fmt.Fprintf(p.out, "HLBYTES %s %d\n", p.phase, p.count)
		p.last = time.Now()
	}
	return len(b), nil
}
func archiveReader(ctx context.Context, r io.Reader, phase string, size int64) io.Reader {
	w, ok := ctx.Value(archiveProgressKey{}).(io.Writer)
	if !ok {
		return r
	}
	fmt.Fprintf(w, "HLBYTES %s 0\n", phase)
	return io.TeeReader(r, &archiveBytes{phase: phase, out: w, total: size})
}

type archiveTransferRequest struct {
	Progress   bool          `json:"progress,omitempty"`
	Operation  string        `json:"operation"`
	Remote     remote.Config `json:"remote"`
	Directory  string        `json:"directory"`
	Path       string        `json:"path,omitempty"`
	LocalPath  string        `json:"localPath,omitempty"`
	SHA256     string        `json:"sha256,omitempty"`
	Size       int64         `json:"size,omitempty"`
	Password   string        `json:"password,omitempty"`
	Passphrase string        `json:"passphrase,omitempty"`
}

type archiveTransferReply struct {
	Code string   `json:"code"`
	IDs  []string `json:"ids,omitempty"`
}

func TransferCommand(ctx context.Context, input io.Reader, output io.Writer) error {
	var request archiveTransferRequest
	decoder := json.NewDecoder(io.LimitReader(input, 1<<20))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&request); err != nil {
		return json.NewEncoder(output).Encode(archiveTransferReply{Code: "invalid"})
	}
	if request.Progress {
		ctx = context.WithValue(ctx, archiveProgressKey{}, io.Writer(os.Stderr))
	}
	ids, err := runArchiveTransfer(ctx, request)
	reply := archiveTransferReply{Code: "ok", IDs: ids}
	switch {
	case err == nil:
	case errors.Is(err, errArchiveRequest):
		reply.Code = "invalid"
	case errors.Is(err, errArchiveChecksum), errors.Is(err, remote.ErrArchiveUploadSize):
		reply.Code = "checksum"
	case errors.Is(err, remote.ErrNotFound):
		reply.Code = "missing"
	case errors.Is(err, remote.ErrConflict):
		reply.Code = "conflict"
	case ftpReplyCode(err) == 426:
		reply.Code = "network"
	default:
		reply.Code = remote.DiagnosticCode(err)
		if reply.Code == "" {
			reply.Code = "transfer"
		}
	}
	// Only fixed diagnostic codes leave the process. Server text may contain credentials.
	return json.NewEncoder(output).Encode(reply)
}

func runArchiveTransfer(ctx context.Context, request archiveTransferRequest) ([]string, error) {
	if !safeArchiveFolder(request.Directory) || (request.Remote.Kind != "ftp" && request.Remote.Kind != "sftp") {
		return nil, errArchiveRequest
	}
	request.Remote.Options = cloneArchiveOptions(request.Remote.Options)
	if request.Remote.Kind == "ftp" {
		request.Remote.Options["archive_tls_upload_close"] = "true"
	}
	for key, secret := range map[string]string{"pass": request.Password, "key_file_pass": request.Passphrase} {
		if secret != "" {
			value, err := obscure.Obscure(secret)
			if err != nil {
				return nil, err
			}
			request.Remote.Options[key] = value
		}
	}
	backend, err := remote.New(ctx, request.Remote)
	if err != nil {
		return nil, err
	}
	defer backend.Close()
	base := request.Directory
	switch request.Operation {
	case "prepare":
		root, err := backend.Stat(ctx, "")
		if err != nil {
			return nil, err
		}
		if !root.Exists {
			return nil, remote.ErrNotFound
		}
		if !root.IsDir {
			return nil, remote.ErrConflict
		}
		for _, folder := range []string{path.Join(base, "objects"), path.Join(base, "records")} {
			if err := archiveFolder(ctx, backend, folder, true); err != nil {
				return nil, err
			}
		}
		return nil, nil
	case "list", "list-records":
		includeCompressed := request.Operation == "list-records"
		manifests, damaged, err := listArchiveManifests(ctx, backend, base, includeCompressed)
		if err != nil {
			return nil, err
		}
		if includeCompressed {
			manifests = append(manifests, damaged...)
		}
		var names []string
		for _, manifest := range manifests {
			if includeCompressed {
				names = append(names, manifest.filename())
			} else {
				names = append(names, manifest.id)
			}
		}
		slices.Sort(names)
		return names, nil
	case "inventory":
		return archiveInventory(ctx, backend, base)
	case "put", "fetch":
		slot, objectHash, err := archiveSlot(base, request.Path)
		if err != nil || !filepath.IsAbs(request.LocalPath) || strings.ContainsRune(request.LocalPath, 0) {
			return nil, errArchiveRequest
		}
		if request.Operation == "put" {
			return nil, putArchiveFile(ctx, backend, slot, objectHash, request)
		}
		return nil, fetchArchiveFile(ctx, backend, slot, objectHash, request.LocalPath)
	default:
		return nil, errArchiveRequest
	}
}

func cloneArchiveOptions(options map[string]string) map[string]string {
	result := make(map[string]string, len(options)+2)
	for key, value := range options {
		result[key] = value
	}
	return result
}

func safeArchiveFolder(name string) bool {
	for _, component := range strings.Split(name, "/") {
		if component == "" || strings.HasPrefix(component, ".") || strings.ContainsAny(component, "\\\x00\r\n") {
			return false
		}
	}
	return path.Base(path.Dir(name)) == "harborleaf-transfer-v1" && validArchiveHex(path.Base(name), 64)
}

func validArchiveHex(value string, width int) bool {
	if len(value) != width {
		return false
	}
	for _, char := range value {
		if (char < '0' || char > '9') && (char < 'a' || char > 'f') {
			return false
		}
	}
	return true
}

func archiveSlot(base, name string) (string, string, error) {
	group, leaf, _ := strings.Cut(name, "/")
	switch group {
	case "objects":
		hash, ok := strings.CutSuffix(leaf, ".bin")
		if ok && validArchiveHex(hash, 64) {
			return path.Join(base, group, hash[:2], hash), hash, nil
		}
	case "records":
		if manifest, ok := parseManifestFile(leaf); ok {
			return path.Join(base, group, manifest.slot()), "", nil
		}
	}
	return "", "", errArchiveRequest
}

func ftpReplyCode(err error) int {
	var status *textproto.Error
	if errors.As(err, &status) {
		return status.Code
	}
	return 0
}

func archiveFolder(ctx context.Context, backend remote.Backend, dir string, create bool) error {
	// FTP may report an unrelated status when the parent of the requested
	// path is missing. Walk from known parents before creating deeper paths.
	if parent := path.Dir(dir); parent != "." {
		if err := archiveFolder(ctx, backend, parent, create); err != nil {
			return err
		}
	}
	value, err := backend.Stat(ctx, dir)
	if err == nil {
		if !value.IsDir {
			return remote.ErrConflict
		}
		return nil
	}
	if !create || !errors.Is(err, remote.ErrNotFound) {
		return err
	}
	// Both configured transfer backends create missing parent directories.
	if err := backend.Mkdir(ctx, dir); err != nil {
		if version, check := backend.Stat(ctx, dir); check == nil && version.IsDir {
			return nil // A concurrent backup created this folder.
		}
		return err
	}
	return nil
}

func listArchiveFolder(ctx context.Context, backend remote.Backend, name string) ([]remote.Entry, error) {
	entries, err := backend.List(ctx, name)
	if status := ftpReplyCode(err); status == 501 || status == 426 {
		if state := archiveFolder(ctx, backend, name, false); state != nil {
			return nil, state
		}
	}
	return entries, err
}

type archiveCommit struct {
	entry remote.Entry
	sha   string
}

// A slot is append-only. FTP does not promise rename-if-absent. Commit to a
// fresh random name, and reject slots containing incompatible publications.
// A failed upload can leave a pending file, which is never an archive entry.
func readArchiveSlot(ctx context.Context, backend remote.Backend, slot, objectHash string) (*archiveCommit, error) {
	entries, err := listArchiveFolder(ctx, backend, slot)
	if err != nil {
		return nil, err
	}
	var result *archiveCommit
	var manifestVersion []byte
	for _, entry := range entries {
		hash, nonce, _ := strings.Cut(path.Base(entry.Path), "-")
		if !validArchiveHex(hash, 64) || !validArchiveHex(nonce, 32) {
			continue
		}
		if !validArchiveCommit(entry, hash, objectHash) {
			return nil, errArchiveChecksum
		}
		if result == nil {
			result = &archiveCommit{entry: entry, sha: hash}
		} else if result.sha == hash {
			if result.entry.Size != entry.Size {
				return nil, errArchiveChecksum
			}
		} else {
			// Two devices can publish the same version with different backup
			// times. Only accept that race after checking both complete files.
			if manifestVersion == nil {
				manifestVersion, err = archiveManifestVersion(ctx, backend, *result)
				if err != nil {
					return nil, err
				}
			}
			version, err := archiveManifestVersion(ctx, backend, archiveCommit{entry: entry, sha: hash})
			if err != nil {
				return nil, err
			}
			if !bytes.Equal(manifestVersion, version) {
				return nil, errArchiveChecksum
			}
		}
	}
	if result == nil {
		return nil, remote.ErrNotFound
	}
	return result, nil
}

func validArchiveCommit(entry remote.Entry, hash, objectHash string) bool {
	return !entry.IsDir && entry.Size > 0 && entry.Size < math.MaxInt64 &&
		(objectHash == "" && entry.Size < archiveManifestLimit || objectHash != "" && hash == objectHash)
}

func archiveManifestVersion(ctx context.Context, backend remote.Backend, commit archiveCommit) ([]byte, error) {
	var body bytes.Buffer
	if err := readArchiveFile(ctx, backend, commit.entry.Path, commit.sha, commit.entry.Size, &body); err != nil {
		return nil, err
	}
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(body.Bytes(), &fields); err != nil {
		return nil, errArchiveChecksum
	}
	var archived *float64
	if err := json.Unmarshal(fields["archived"], &archived); err != nil || archived == nil {
		return nil, errArchiveChecksum
	}
	delete(fields, "archived")
	return json.Marshal(fields)
}

func transferManifest(name string, includeCompressed bool) (manifestFile, bool) {
	if archiveUUID.MatchString(name) {
		return manifestFile{id: name}, true
	}
	manifest, ok := parseManifestFile(name)
	return manifest, ok && includeCompressed && manifest.compressedCodex
}

func listArchiveManifests(ctx context.Context, backend remote.Backend, base string, includeCompressed bool) ([]manifestFile, []manifestFile, error) {
	entries, err := listArchiveFolder(ctx, backend, path.Join(base, "records"))
	if err != nil {
		return nil, nil, err
	}
	var result, damaged []manifestFile
	for _, entry := range entries {
		manifest, ok := transferManifest(path.Base(entry.Path), includeCompressed)
		if !ok {
			continue
		}
		if !entry.IsDir {
			damaged = append(damaged, manifest)
			continue
		}
		if _, err := readArchiveSlot(ctx, backend, entry.Path, ""); errors.Is(err, remote.ErrNotFound) {
			continue
		} else if errors.Is(err, errArchiveChecksum) || errors.Is(err, remote.ErrConflict) {
			damaged = append(damaged, manifest)
			continue
		} else if err != nil {
			return nil, damaged, err
		}
		result = append(result, manifest)
	}
	return result, damaged, nil
}

type inventorySlot struct {
	path, name, objectHash string
}

func archiveInventory(ctx context.Context, backend remote.Backend, base string) ([]string, error) {
	records, err := listArchiveFolder(ctx, backend, path.Join(base, "records"))
	if err != nil && !errors.Is(err, remote.ErrNotFound) {
		return nil, err
	}
	slots := make([]inventorySlot, 0, len(records))
	for _, entry := range records {
		if manifest, ok := transferManifest(path.Base(entry.Path), true); ok && entry.IsDir {
			slots = append(slots, inventorySlot{path: entry.Path, name: manifest.filename()})
		}
	}
	shards, err := listArchiveFolder(ctx, backend, path.Join(base, "objects"))
	if err != nil && !errors.Is(err, remote.ErrNotFound) {
		return nil, err
	}
	for _, shard := range shards {
		prefix := path.Base(shard.Path)
		if !shard.IsDir || !validArchiveHex(prefix, 2) {
			continue
		}
		entries, err := listArchiveFolder(ctx, backend, shard.Path)
		if errors.Is(err, remote.ErrNotFound) || errors.Is(err, remote.ErrConflict) {
			continue
		}
		if err != nil {
			return nil, err
		}
		for _, entry := range entries {
			hash := path.Base(entry.Path)
			if entry.IsDir && validArchiveHex(hash, 64) && strings.HasPrefix(hash, prefix) {
				slots = append(slots, inventorySlot{path: entry.Path, name: hash + ".bin", objectHash: hash})
			}
		}
	}
	// A shard's listing only proves that a slot directory exists. The
	// committed file can disappear while the directory and pending files remain.
	// Bound concurrent metadata requests and never fetch object or manifest bodies.
	workers := min(len(slots), 8)
	var scans sync.WaitGroup
	present := make([]bool, len(slots))
	failures := make([]error, workers)
	for worker := range workers {
		scans.Go(func() {
			for index := worker; index < len(slots); index += workers {
				slot := slots[index]
				found, err := inventoryHasCommit(ctx, backend, slot)
				if err != nil {
					failures[worker] = err
					return
				}
				present[index] = found
			}
		})
	}
	scans.Wait()
	for _, err := range failures {
		if err != nil {
			return nil, err
		}
	}
	var names []string
	for index, slot := range slots {
		if present[index] {
			names = append(names, slot.name)
		}
	}
	slices.Sort(names)
	return names, nil
}

func inventoryHasCommit(ctx context.Context, backend remote.Backend, slot inventorySlot) (bool, error) {
	entries, err := listArchiveFolder(ctx, backend, slot.path)
	if errors.Is(err, remote.ErrNotFound) || errors.Is(err, remote.ErrConflict) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	var priorHash string
	var priorSize int64
	for _, entry := range entries {
		hash, nonce, _ := strings.Cut(path.Base(entry.Path), "-")
		if !validArchiveHex(hash, 64) || !validArchiveHex(nonce, 32) {
			continue
		}
		if !validArchiveCommit(entry, hash, slot.objectHash) || priorHash != "" && (priorHash != hash || priorSize != entry.Size) {
			// Resolving different manifest versions requires reading their
			// bodies. Leave them out of this presence-only inventory.
			return false, nil
		}
		priorHash, priorSize = hash, entry.Size
	}
	return priorHash != "", nil
}

func putArchiveFile(ctx context.Context, backend remote.Backend, slot, objectHash string, request archiveTransferRequest) error {
	if !validArchiveHex(request.SHA256, 64) || request.Size <= 0 || request.Size == math.MaxInt64 ||
		(objectHash != "" && objectHash != request.SHA256) || (objectHash == "" && request.Size >= archiveManifestLimit) {
		return errArchiveRequest
	}
	verifyPrior := func(existing *archiveCommit) error {
		if existing.sha != request.SHA256 || existing.entry.Size != request.Size {
			return errArchiveChecksum
		}
		return readArchiveFile(ctx, backend, existing.entry.Path, existing.sha, existing.entry.Size, io.Discard)
	}
	if existing, err := readArchiveSlot(ctx, backend, slot, objectHash); err == nil {
		return verifyPrior(existing)
	} else if !errors.Is(err, remote.ErrNotFound) {
		return err
	}
	if err := archiveFolder(ctx, backend, slot, true); err != nil {
		return err
	}
	file, err := os.Open(request.LocalPath)
	if err != nil {
		return err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() != request.Size {
		return errArchiveRequest
	}
	var random [16]byte
	if _, err := rand.Read(random[:]); err != nil {
		return err
	}
	nonce := hex.EncodeToString(random[:])
	staging := path.Join(slot, "pending-"+nonce)
	version, err := remote.StageArchiveUpload(ctx, backend, staging, archiveReader(ctx, file, "upload", request.Size), request.Size)
	if err != nil {
		return err
	}
	pending := true
	defer func() {
		if pending && ctx.Err() == nil {
			cleanup, cancel := context.WithTimeout(ctx, 5*time.Second)
			defer cancel()
			_ = backend.Delete(cleanup, staging, &version)
		}
	}()
	if err := readArchiveFile(context.WithValue(ctx, archivePhaseKey{}, "verifyStaged"), backend, staging, request.SHA256, request.Size, io.Discard); err != nil {
		return err
	}
	if existing, err := readArchiveSlot(ctx, backend, slot, objectHash); err == nil {
		return verifyPrior(existing)
	} else if !errors.Is(err, remote.ErrNotFound) {
		return err
	}
	committed := path.Join(slot, request.SHA256+"-"+nonce)
	if err := backend.Move(ctx, staging, committed, &version); err != nil {
		return err
	}
	pending = false
	selected, err := readArchiveSlot(ctx, backend, slot, objectHash)
	if err != nil {
		return err
	}
	if selected.sha != request.SHA256 {
		// Swift reconciles a matching logical version with the returned manifest.
		return errArchiveChecksum
	}
	return readArchiveFile(context.WithValue(ctx, archivePhaseKey{}, "verifyFinal"), backend, committed, request.SHA256, request.Size, io.Discard)
}

func fetchArchiveFile(ctx context.Context, backend remote.Backend, slot, objectHash, destination string) error {
	commit, err := readArchiveSlot(ctx, backend, slot, objectHash)
	if err != nil {
		if errors.Is(err, remote.ErrConflict) {
			return errArchiveChecksum
		}
		return err
	}
	output, err := os.OpenFile(destination, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	readErr := readArchiveFile(ctx, backend, commit.entry.Path, commit.sha, commit.entry.Size, output)
	closeErr := output.Close()
	if err := errors.Join(readErr, closeErr); err != nil {
		_ = os.Remove(destination)
		return err
	}
	return nil
}

func readArchiveFile(ctx context.Context, backend remote.Backend, name, expectedHash string, size int64, output io.Writer) error {
	input, err := backend.Open(ctx, name, 0, -1)
	if err != nil {
		return err
	}
	hash := sha256.New()
	phase, _ := ctx.Value(archivePhaseKey{}).(string)
	if phase == "" {
		phase = "verify"
	}
	n, readErr := io.Copy(io.MultiWriter(output, hash), archiveReader(ctx, io.LimitReader(input, size+1), phase, size))
	if err := errors.Join(readErr, input.Close()); err != nil {
		return err
	}
	if n != size || hex.EncodeToString(hash.Sum(nil)) != expectedHash {
		return errArchiveChecksum
	}
	return nil
}
