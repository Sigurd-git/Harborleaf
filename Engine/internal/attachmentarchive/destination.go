package attachmentarchive

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/netip"
	"net/url"
	"os"
	"path"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

type destination struct {
	config   remote.Config
	base     string
	identity string
}

func sum(data []byte) string {
	digest := sha256.Sum256(data)
	return hex.EncodeToString(digest[:])
}

func archiveKey(parts ...string) string { return sum([]byte(strings.Join(parts, "\x00"))) }

func safeRelative(name string) bool {
	if !utf8.ValidString(name) || strings.ContainsRune(name, '\\') || strings.ContainsFunc(name, unicode.IsControl) {
		return false
	}
	for part := range strings.SplitSeq(name, "/") {
		if part == "" || strings.HasPrefix(part, ".") {
			return false
		}
	}
	return true
}

func privateHost(host string) bool {
	if strings.EqualFold(host, "localhost") {
		return true
	}
	addr, err := netip.ParseAddr(host)
	return err == nil && (addr.IsLoopback() || (addr.Is4() && (addr.IsPrivate() || netip.MustParsePrefix("100.64.0.0/10").Contains(addr))))
}

func locate(ctx context.Context, config remote.Config, folder string) (destination, error) {
	if !safeRelative(folder) || len(folder) > 1024 || strings.Count(folder, "/") > 30 {
		return destination{}, errArchiveRequest
	}
	options := cloneArchiveOptions(config.Options)
	config.Options = options
	var identity, base string
	switch config.Kind {
	case "webdav":
		address, err := url.Parse(options["url"])
		if err != nil || address.Hostname() == "" || address.User != nil || address.ForceQuery || address.RawQuery != "" || address.Fragment != "" ||
			(address.Scheme != "https" && !(address.Scheme == "http" && privateHost(address.Hostname()))) {
			return destination{}, errArchiveRequest
		}
		root := strings.Trim(config.Root, "/")
		if root != "" && !safeRelative(root) {
			return destination{}, errArchiveRequest
		}
		base = path.Join(folder, "harborleaf-v1")
		// Match the URL and account used by the Mac v1 catalog. The transport
		// applies the profile root separately before any archive-relative paths.
		rawBase := strings.TrimSuffix(address.EscapedPath(), "/")
		if rawBase != "" && !safeRelative(strings.TrimPrefix(strings.Trim(address.Path, "/"), "/")) {
			return destination{}, errArchiveRequest
		}
		tail := (&url.URL{Path: "/" + path.Join(root, base) + "/"}).EscapedPath()
		address.RawPath = rawBase + tail
		address.Path, _ = url.PathUnescape(address.RawPath)
		identity = archiveKey(address.String(), options["user"])
		// Only random staging files use PUT. A collision probe must pass before
		// publishing to a final name with Overwrite: F.
		options["allow_unconditional_writes"] = "true"
	case "ftp", "sftp":
		tls := config.Kind == "ftp" && (options["explicit_tls"] == "true" || options["tls"] == "true")
		host := strings.Trim(options["host"], "[]")
		if config.Kind == "ftp" && !tls && !privateHost(host) {
			return destination{}, errArchiveRequest
		}
		if host == "" || strings.ContainsAny(host, "/@?#\x00\r\n") {
			return destination{}, errArchiveRequest
		}
		if options["port"] != "" {
			host = net.JoinHostPort(host, options["port"])
		} else if strings.ContainsRune(host, ':') {
			host = "[" + host + "]"
		}
		endpoint := config.Kind + "://" + host
		identity = archiveKey(config.Kind, endpoint, options["user"], config.Root, boolString(tls), folder)
		if config.Kind == "ftp" {
			options["archive_tls_upload_close"] = "true"
		} else if command := options["ssh"]; command != "" {
			inputs, err := remote.ArchiveSSHIdentity(ctx, command)
			if err != nil {
				return destination{}, err
			}
			config.SSHIdentity = inputs
			target := cloneArchiveOptions(inputs)
			target["kind"], target["root"], target["readOnly"] = "sftp", config.Root, "false"
			var encoded bytes.Buffer
			encoder := json.NewEncoder(&encoded)
			encoder.SetEscapeHTML(false)
			if err := encoder.Encode(target); err != nil {
				return destination{}, err
			}
			// Foundation escapes solidus and sorts dictionary keys for the fingerprint.
			fingerprint := sum(bytes.ReplaceAll(bytes.TrimSuffix(encoded.Bytes(), []byte("\n")), []byte("/"), []byte(`\/`)))
			identity = archiveKey(fingerprint, folder)
		}
		base = path.Join(folder, "harborleaf-transfer-v1", identity)
	default:
		return destination{}, errArchiveRequest
	}
	return destination{config: config, base: base, identity: identity}, nil
}

func boolString(v bool) string {
	if v {
		return "true"
	}
	return "false"
}

func (d destination) dav() bool { return d.config.Kind == "webdav" }

func (d destination) prepare(ctx context.Context, backend remote.Backend) error {
	for _, folder := range []string{"objects", "records"} {
		if err := archiveFolder(ctx, backend, path.Join(d.base, folder), true); err != nil {
			return err
		}
	}
	if d.dav() {
		return d.checkDAVMove(ctx, backend)
	}
	return nil
}

func (d destination) manifests(ctx context.Context, backend remote.Backend) ([]manifestFile, int, error) {
	if !d.dav() {
		manifests, damaged, err := listArchiveManifests(ctx, backend, d.base, true)
		return manifests, len(damaged), err
	}
	entries, err := backend.List(ctx, path.Join(d.base, "records"))
	if err != nil {
		return nil, 0, err
	}
	var manifests []manifestFile
	for _, entry := range entries {
		if manifest, ok := parseManifestFile(path.Base(entry.Path)); ok && !entry.IsDir {
			manifests = append(manifests, manifest)
		}
	}
	return manifests, 0, nil
}

func (d destination) readManifest(ctx context.Context, backend remote.Backend, manifest manifestFile) (record, error) {
	var data []byte
	if d.dav() {
		input, err := backend.Open(ctx, path.Join(d.base, "records", manifest.filename()), 0, -1)
		if err != nil {
			return record{}, err
		}
		var errRead error
		data, errRead = io.ReadAll(io.LimitReader(input, archiveManifestLimit))
		if err := errors.Join(errRead, input.Close()); err != nil {
			return record{}, err
		}
	} else {
		entry, err := readArchiveSlot(ctx, backend, path.Join(d.base, "records", manifest.slot()), "")
		if err != nil {
			return record{}, err
		}
		var content bytes.Buffer
		if err := readArchiveFile(ctx, backend, entry.entry.Path, entry.sha, entry.entry.Size, &content); err != nil {
			return record{}, err
		}
		data = content.Bytes()
	}
	return readManifestRecord(data, d.identity, manifest)
}

type davArchiveInventory struct {
	records map[string]remote.Version
	objects map[string]remote.Version
}

func (d destination) davInventory(ctx context.Context, backend remote.Backend) (*davArchiveInventory, error) {
	records, err := d.inventoryDirectory(ctx, backend, "records")
	if err != nil {
		return nil, err
	}
	objects, err := d.inventoryDirectory(ctx, backend, "objects")
	if err != nil {
		return nil, err
	}
	return &davArchiveInventory{records: records, objects: objects}, nil
}

func (d destination) inventoryDirectory(ctx context.Context, backend remote.Backend, directory string) (map[string]remote.Version, error) {
	entries, err := backend.List(ctx, path.Join(d.base, directory))
	if errors.Is(err, remote.ErrNotFound) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	result := make(map[string]remote.Version, len(entries))
	for _, entry := range entries {
		result[path.Base(entry.Path)] = entry.Version
	}
	return result, nil
}

func (d destination) checkManifest(ctx context.Context, backend remote.Backend, row record, inventory *davArchiveInventory) error {
	if inventory != nil {
		info, exists := inventory.records[row.manifest().filename()]
		if !exists {
			return remote.ErrNotFound
		}
		// Each valid manifest already has 164 bytes across its ID, target and SHA fields.
		if info.IsDir || info.Size >= archiveManifestLimit || info.Size > 0 && info.Size < 36+64+64 {
			return errArchiveChecksum
		}
		if info.Size > 0 {
			if row.Stamp.Device != -1 {
				// Mac versions can encode the same fields with different escaping.
				return nil
			}
			data, err := json.Marshal(row)
			if err != nil {
				return err
			}
			if int64(len(data)) == info.Size {
				return nil
			}
		}
	}
	previous, err := d.readManifest(ctx, backend, row.manifest())
	if err != nil {
		return err
	}
	if !sameVersion(row, previous) {
		return errArchiveChecksum
	}
	return nil
}

func (d destination) readObject(ctx context.Context, backend remote.Backend, row record, output io.Writer) error {
	if d.dav() {
		return readArchiveFile(ctx, backend, path.Join(d.base, "objects", row.SHA256+".bin"), row.SHA256, row.Bytes, output)
	}
	entry, err := readArchiveSlot(ctx, backend, path.Join(d.base, "objects", row.SHA256[:2], row.SHA256), row.SHA256)
	if err != nil {
		return err
	}
	if entry.entry.Size != row.Bytes {
		return errArchiveChecksum
	}
	return readArchiveFile(ctx, backend, entry.entry.Path, row.SHA256, row.Bytes, output)
}

// A repeated backup can confirm an existing object's presence without
// downloading its full contents again. New writes and previews verify SHA-256.
func (d destination) checkObject(ctx context.Context, backend remote.Backend, row record, inventory *davArchiveInventory) error {
	if inventory != nil {
		info, exists := inventory.objects[row.SHA256+".bin"]
		if !exists {
			return remote.ErrNotFound
		}
		if info.IsDir {
			return errArchiveChecksum
		}
		if info.Size == 0 {
			// Some WebDAV servers omit getcontentlength from PROPFIND.
			return d.readObject(ctx, backend, row, io.Discard)
		}
		if info.Size != row.Bytes {
			return errArchiveChecksum
		}
		return nil
	}
	entry, err := readArchiveSlot(ctx, backend, path.Join(d.base, "objects", row.SHA256[:2], row.SHA256), row.SHA256)
	if err != nil {
		return err
	}
	if entry.entry.Size != row.Bytes {
		return errArchiveChecksum
	}
	return nil
}

func (d destination) put(ctx context.Context, backend remote.Backend, name, local, hash string, size int64) error {
	if !d.dav() {
		slot, objectHash, err := archiveSlot(d.base, name)
		if err != nil {
			return err
		}
		return putArchiveFile(ctx, backend, slot, objectHash, archiveTransferRequest{LocalPath: local, SHA256: hash, Size: size})
	}
	file, err := os.Open(local)
	if err != nil {
		return err
	}
	defer file.Close()
	return putDAV(ctx, backend, path.Join(d.base, name), file, hash, size)
}

func retireStage(ctx context.Context, backend remote.Backend, name string, version remote.Version) {
	cleanup, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	_ = backend.Delete(cleanup, name, &version)
}

func (d destination) checkDAVMove(ctx context.Context, backend remote.Backend) error {
	from := path.Join(d.base, "objects", "pending-"+newNonce())
	to := path.Join(d.base, "objects", "pending-"+newNonce())
	source, err := remote.StageArchiveUpload(ctx, backend, from, bytes.NewReader([]byte{0}), 1)
	if err != nil {
		return err
	}
	defer retireStage(ctx, backend, from, source)
	target, err := remote.StageArchiveUpload(ctx, backend, to, bytes.NewReader([]byte{1}), 1)
	if err != nil {
		return err
	}
	defer retireStage(ctx, backend, to, target)
	if err := backend.Move(ctx, from, to, &source); !errors.Is(err, remote.ErrConflict) && !errors.Is(err, remote.ErrUnsupported) {
		if err != nil {
			return err
		}
		return remote.ErrUnsupported
	}
	if err := readArchiveFile(ctx, backend, to, sum([]byte{1}), 1, io.Discard); err != nil {
		return err
	}
	return readArchiveFile(ctx, backend, from, sum([]byte{0}), 1, io.Discard)
}

func putDAV(ctx context.Context, backend remote.Backend, name string, data io.Reader, hash string, size int64) error {
	if err := readArchiveFile(ctx, backend, name, hash, size, io.Discard); !errors.Is(err, remote.ErrNotFound) {
		return err
	}
	stage := path.Join(path.Dir(name), "pending-"+newNonce())
	version, err := remote.StageArchiveUpload(ctx, backend, stage, data, size)
	if err != nil {
		return err
	}
	defer retireStage(ctx, backend, stage, version)
	if err := readArchiveFile(ctx, backend, stage, hash, size, io.Discard); err != nil {
		return err
	}
	moved := backend.Move(ctx, stage, name, &version)
	if err := readArchiveFile(ctx, backend, name, hash, size, io.Discard); err != nil {
		if errors.Is(err, remote.ErrNotFound) && moved != nil {
			return moved
		}
		return err
	}
	return nil
}
