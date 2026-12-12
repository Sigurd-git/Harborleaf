// Package attachmentarchive reads and writes the archive gallery shared by the
// desktop clients. Only verified objects with a committed manifest enter it.
package attachmentarchive

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"math"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

const defaultFolder = "Harborleaf-Archive"
const pageSize = 200

var errPreviewType = errors.New("archive preview format is unsupported")
var errPreviewChanged = errors.New("archive preview has been edited")

type Request struct {
	Action    string `json:"action"`
	Directory string `json:"directory,omitempty"`
	Source    string `json:"source,omitempty"`
	Folder    string `json:"folder,omitempty"`
	ID        string `json:"id,omitempty"`
	Query     string `json:"query,omitempty"`
	Offset    int    `json:"offset,omitempty"`
	Revision  string `json:"revision,omitempty"`
}

type Entry struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	Source      string `json:"source"`
	Path        string `json:"path"`
	Bytes       int64  `json:"bytes"`
	Previewable bool   `json:"previewable"`
}

type Result struct {
	Directory   string  `json:"directory,omitempty"`
	Entries     []Entry `json:"entries,omitempty"`
	Count       int     `json:"count"`
	Bytes       int64   `json:"bytes"`
	Matching    int     `json:"matching"`
	Offset      int     `json:"offset"`
	Added       int     `json:"added"`
	Unchanged   int     `json:"unchanged"`
	Skipped     int     `json:"skipped"`
	Preview     string  `json:"preview,omitempty"`
	Revision    string  `json:"revision,omitempty"`
	NotModified bool    `json:"notModified,omitempty"`
}

func ErrorCode(err error) string {
	switch {
	case err == nil:
		return "ok"
	case errors.Is(err, errWeChatBinding):
		return "archive_wechat_binding"
	case errors.Is(err, errArchiveRequest):
		return "archive_invalid"
	case errors.Is(err, errArchiveChecksum), errors.Is(err, remote.ErrArchiveUploadSize):
		return "archive_checksum"
	case errors.Is(err, remote.ErrNotFound), errors.Is(err, fs.ErrNotExist):
		return "archive_missing"
	case errors.Is(err, errPreviewType):
		return "archive_preview_type"
	case errors.Is(err, errPreviewChanged):
		return "archive_preview_changed"
	case errors.Is(err, errWeChatBound):
		return "archive_wechat_bound"
	case errors.Is(err, errWeChatBusy):
		return "archive_wechat_busy"
	case errors.Is(err, remote.ErrConflict):
		return "archive_conflict"
	case errors.Is(err, context.Canceled):
		return "archive_cancelled"
	}
	if code := remote.DiagnosticCode(err); code != "" {
		return code
	}
	return "archive_failed"
}

type library struct {
	root     *os.Root
	dest     destination
	stateDir string
}

func Run(ctx context.Context, config remote.Config, stateDir string, request Request) (Result, error) {
	if !filepath.IsAbs(stateDir) {
		return Result{}, errArchiveRequest
	}
	if err := os.MkdirAll(stateDir, 0700); err != nil {
		return Result{}, err
	}
	root, err := os.OpenRoot(stateDir)
	if err != nil {
		return Result{}, err
	}
	defer root.Close()
	folder := defaultFolder
	if request.Action == "configure" {
		folder = strings.TrimSpace(request.Directory)
	} else if data, err := readLocal(root, "directory", 1025); err == nil {
		folder = string(data)
	} else if !errors.Is(err, fs.ErrNotExist) {
		return Result{}, err
	}
	dest, err := locate(ctx, config, folder)
	if err != nil {
		return Result{}, err
	}
	lib := library{root: root, dest: dest, stateDir: stateDir}
	if request.Action == "configure" {
		if err := saveLocal(root, "directory", []byte(folder), true); err != nil {
			return Result{}, err
		}
	}
	result := Result{Directory: folder}
	switch request.Action {
	case "configure", "gallery":
		err = lib.gallery(ctx, request, &result)
	case "preview":
		result.Preview, err = lib.preview(ctx, request.ID)
	case "rebuild":
		err = lib.rebuild(ctx, &result)
	case "backup", "inspect":
		err = lib.backup(ctx, request, &result)
	case "wechatSwitch":
		if request.Directory != folder {
			return result, errArchiveRequest
		}
		var release func()
		release, err = bindWeChatArchive(ctx, stateDir, dest.identity, true)
		if err == nil {
			release()
		}
	default:
		err = errArchiveRequest
	}
	return result, err
}

func (l library) dir(name string) string { return path.Join(l.dest.identity, name) }

func (l library) load(id string) (record, error) {
	if !archiveUUID.MatchString(id) {
		return record{}, errArchiveRequest
	}
	row, err := l.loadManifest(manifestFile{id: id})
	if badLocalManifest(err) {
		alternate, alternateErr := l.loadManifest(manifestFile{id: id, compressedCodex: true})
		if !errors.Is(alternateErr, fs.ErrNotExist) {
			return alternate, alternateErr
		}
	}
	return row, err
}

func (l library) loadManifest(manifest manifestFile) (record, error) {
	data, err := readLocal(l.root, l.dir("records/"+manifest.filename()), archiveManifestLimit)
	if err != nil {
		return record{}, err
	}
	return readManifestRecord(data, l.dest.identity, manifest)
}

func badLocalManifest(err error) bool {
	return errors.Is(err, errArchiveChecksum) || errors.Is(err, fs.ErrNotExist) || errors.Is(err, errArchiveRequest)
}

func (l library) recordIDs(ctx context.Context, digest io.Writer) ([]string, error) {
	directory := l.dir("records")
	if digest != nil {
		info, err := l.root.Stat(directory)
		if errors.Is(err, fs.ErrNotExist) {
			return nil, nil
		}
		if err != nil {
			return nil, err
		}
		// Catalog writes add or atomically replace directory entries. A
		// single directory stamp invalidates repairs without statting each file.
		io.WriteString(digest, info.ModTime().UTC().Format(time.RFC3339Nano)+"\x00")
	}
	entries, err := fs.ReadDir(l.root.FS(), directory)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	ids := make([]string, 0, len(entries))
	for _, item := range entries {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		if manifest, ok := parseManifestFile(item.Name()); ok {
			if digest != nil {
				io.WriteString(digest, item.Name()+"\x00"+item.Type().String()+"\x00")
			}
			if len(ids) == 0 || ids[len(ids)-1] != manifest.id {
				ids = append(ids, manifest.id)
			}
		}
	}
	return ids, nil
}

func (l library) loadRecords(ctx context.Context, ids []string) ([]record, error) {
	rows := make([]record, 0, len(ids))
	for _, id := range ids {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		row, err := l.load(id)
		if badLocalManifest(err) {
			continue
		}
		if err != nil {
			return nil, err
		}
		rows = append(rows, row)
	}
	return rows, nil
}

func (l library) records(ctx context.Context) ([]record, error) {
	ids, err := l.recordIDs(ctx, nil)
	if err != nil {
		return nil, err
	}
	return l.loadRecords(ctx, ids)
}

func (l library) gallery(ctx context.Context, request Request, result *Result) error {
	digest := sha256.New()
	io.WriteString(digest, l.dest.identity)
	ids, err := l.recordIDs(ctx, digest)
	if err != nil {
		return err
	}
	io.WriteString(digest, "\x00"+strconv.Itoa(request.Offset)+"\x00"+request.Query)
	result.Revision = hex.EncodeToString(digest.Sum(nil))
	if request.Action == "gallery" && request.Revision == result.Revision {
		result.NotModified = true
		return nil
	}
	rows, err := l.loadRecords(ctx, ids)
	if err != nil {
		return err
	}
	var matchIDs map[string]bool
	var matchCopies map[archiveCopy]bool
	if terms := strings.Fields(searchText(request.Query)); len(terms) > 0 {
		matchIDs = make(map[string]bool)
		matchCopies = make(map[archiveCopy]bool)
		for _, row := range rows {
			text := row.searchText()
			if slices.ContainsFunc(terms, func(term string) bool { return !strings.Contains(text, term) }) {
				continue
			}
			if row.Session != nil {
				matchIDs[row.ID] = true
			} else {
				matchCopies[row.copyKey()] = true
			}
		}
	}
	rows = galleryRecords(rows)
	result.Count = len(rows)
	for _, row := range rows {
		result.Bytes += min(row.Bytes, math.MaxInt64-result.Bytes)
	}
	if matchIDs != nil {
		rows = slices.DeleteFunc(rows, func(row record) bool {
			if row.Session != nil {
				return !matchIDs[row.ID]
			}
			return !matchCopies[row.copyKey()]
		})
	}
	result.Matching = len(rows)
	result.Offset = min(max(0, request.Offset)/pageSize*pageSize, max(0, len(rows)-1)/pageSize*pageSize)
	for _, row := range rows[result.Offset:min(result.Offset+pageSize, len(rows))] {
		name := row.filename()
		if row.Session != nil && row.Session.Title != row.Session.SessionID {
			name = row.Session.Title
		}
		result.Entries = append(result.Entries, Entry{ID: row.ID, Name: name, Source: row.Source,
			Path: row.Paths[0], Bytes: row.Bytes, Previewable: row.previewName() != ""})
	}
	return nil
}

func (l library) insert(row record) (bool, error) {
	data, err := json.Marshal(row)
	if err != nil {
		return false, err
	}
	name := l.dir("records/" + row.manifest().filename())
	err = saveLocal(l.root, name, data, false)
	if errors.Is(err, fs.ErrExist) {
		current, err := l.loadManifest(row.manifest())
		if errors.Is(err, errArchiveChecksum) {
			// The caller verified the published manifest and can restore an
			// invalid local copy with a single replacement.
			err := saveLocal(l.root, name, data, true)
			return err == nil, err
		}
		if err != nil {
			return false, err
		}
		if !sameVersion(row, current) {
			return false, errArchiveChecksum
		}
		return false, nil
	}
	return err == nil, err
}

func (l library) rebuild(ctx context.Context, result *Result) error {
	backend, err := remote.New(ctx, l.dest.config)
	if err != nil {
		return err
	}
	defer backend.Close()
	manifests, skipped, err := l.dest.manifests(ctx, backend)
	result.Skipped = skipped
	if errors.Is(err, remote.ErrNotFound) {
		return nil
	}
	if err != nil {
		return err
	}
	var previous, rows []record
	for _, manifest := range manifests {
		if row, err := l.loadManifest(manifest); err == nil {
			previous = append(previous, row)
			rows = append(rows, row)
			continue
		} else if errors.Is(err, errArchiveRequest) {
			result.Skipped++
			continue
		} else if !badLocalManifest(err) {
			return err
		}
		row, err := l.dest.readManifest(ctx, backend, manifest)
		if errors.Is(err, errArchiveChecksum) || errors.Is(err, remote.ErrNotFound) || errors.Is(err, remote.ErrConflict) {
			result.Skipped++
			continue
		}
		if err != nil {
			return err
		}
		added, err := l.insert(row)
		if errors.Is(err, errArchiveRequest) || errors.Is(err, errArchiveChecksum) {
			result.Skipped++
			continue
		}
		if err != nil {
			return err
		}
		if added {
			rows = append(rows, row)
		}
	}
	result.Added = max(0, len(galleryRecords(rows))-len(galleryRecords(previous)))
	return nil
}

func (l library) preview(ctx context.Context, id string) (string, error) {
	row, err := l.load(id)
	if err != nil {
		return "", err
	}
	name := row.previewName()
	if name == "" {
		return "", errPreviewType
	}
	target := l.dir(path.Join("previews", id, name))
	if err := l.cachePreview(ctx, target, row); err != nil {
		return "", err
	}
	if row.manifest().compressedCodex {
		file, err := regularFile(l.root, target)
		if err != nil {
			return "", err
		}
		defer file.Close()
		const maximum = 2 << 20
		text, err := codexPrefix(ctx, file, maximum+1)
		if err != nil {
			return "", errArchiveChecksum
		}
		if len(text) > maximum {
			length := bytes.LastIndexByte(text[:maximum], '\n') + 1
			text = append(text[:length], "\n[Excerpt from the beginning of the archived session]\n"...)
		}
		target = path.Join(path.Dir(target), "preview.txt")
		if err := saveLocal(l.root, target, text, false); errors.Is(err, fs.ErrExist) {
			previous, err := readLocal(l.root, target, int64(len(text))+1)
			if err != nil || !bytes.Equal(previous, text) {
				return "", errArchiveChecksum
			}
		} else if err != nil {
			return "", err
		}
	}
	return filepath.Join(l.root.Name(), filepath.FromSlash(target)), nil
}

func (l library) cachePreview(ctx context.Context, target string, row record) error {
	if err := verifyLocal(ctx, l.root, target, row); !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	backend, err := remote.New(ctx, l.dest.config)
	if err != nil {
		return err
	}
	defer backend.Close()
	file, temporary, err := stagingFile(l.root, path.Dir(target))
	if err != nil {
		return err
	}
	defer l.root.Remove(temporary)
	readErr := l.dest.readObject(ctx, backend, row, file)
	if err := errors.Join(readErr, file.Close()); err != nil {
		return err
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := l.root.Link(temporary, target); err != nil && !errors.Is(err, fs.ErrExist) {
		return err
	}
	return verifyLocal(ctx, l.root, target, row)
}

func verifyLocal(ctx context.Context, root *os.Root, name string, row record) error {
	file, err := regularFile(root, name)
	if err != nil {
		return err
	}
	defer file.Close()
	hash := sha256.New()
	n, err := io.Copy(hash, io.LimitReader(cancelReader{ctx, file}, row.Bytes+1))
	if err != nil {
		return err
	}
	if n != row.Bytes || hex.EncodeToString(hash.Sum(nil)) != row.SHA256 {
		return errPreviewChanged
	}
	return nil
}

func regularFile(root *os.Root, name string) (*os.File, error) {
	info, err := root.Lstat(name)
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, errArchiveRequest
	}
	file, err := root.Open(name)
	if err != nil {
		return nil, err
	}
	opened, err := file.Stat()
	if err != nil || !os.SameFile(info, opened) || !opened.Mode().IsRegular() {
		file.Close()
		return nil, errArchiveRequest
	}
	return file, nil
}

func readLocal(root *os.Root, name string, limit int64) ([]byte, error) {
	file, err := regularFile(root, name)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	return io.ReadAll(io.LimitReader(file, limit))
}

func newNonce() string { return rand.Text() }

func stagingFile(root *os.Root, directory string) (*os.File, string, error) {
	if err := root.MkdirAll(directory, 0700); err != nil {
		return nil, "", err
	}
	name := path.Join(directory, ".pending-"+newNonce())
	file, err := root.OpenFile(name, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	return file, name, err
}

func saveLocal(root *os.Root, name string, data []byte, replace bool) error {
	file, temporary, err := stagingFile(root, path.Dir(name))
	if err != nil {
		return err
	}
	defer root.Remove(temporary)
	_, err = file.Write(data)
	if err == nil {
		err = file.Sync()
	}
	if err := errors.Join(err, file.Close()); err != nil {
		return err
	}
	if replace {
		return root.Rename(temporary, name)
	}
	return root.Link(temporary, name)
}

type cancelReader struct {
	ctx context.Context
	in  io.Reader
}

func (r cancelReader) Read(data []byte) (int, error) {
	if err := r.ctx.Err(); err != nil {
		return 0, err
	}
	return r.in.Read(data)
}

func archivedTime(now time.Time) float64 {
	return float64(now.Unix()-foundationEpoch) + float64(now.Nanosecond())/1e9
}
