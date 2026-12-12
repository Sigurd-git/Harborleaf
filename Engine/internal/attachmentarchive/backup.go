package attachmentarchive

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"math"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	"github.com/klauspost/compress/zstd"
)

type candidate struct {
	name string
	info fs.FileInfo
	kind sourceEntry
	chat *session
}

func scan(ctx context.Context, root *os.Root, source string) ([]candidate, int, error) {
	var files []candidate
	skipped := 0
	owners := make(map[string]map[string]candidate)
	err := fs.WalkDir(root.FS(), ".", func(name string, item fs.DirEntry, err error) error {
		if err := ctx.Err(); err != nil {
			return err
		}
		if name == "." {
			return err
		}
		if err != nil {
			skipped++
			return nil
		}
		if item.IsDir() {
			if !safeRelative(name) || !descend(source, strings.Split(name, "/")) {
				return fs.SkipDir
			}
			return nil
		}
		kind, ok := matchSource(source, name)
		if !ok || !safeRelative(name) || !item.Type().IsRegular() {
			return nil
		}
		info, err := item.Info()
		if err != nil {
			skipped++
			return nil
		}
		if info.Size() <= 0 || info.Size() == math.MaxInt64 {
			return nil
		}
		file := candidate{name: name, info: info, kind: kind}
		if kind.transcript {
			file.chat, err = readSession(ctx, root, source, file)
			if err != nil || file.chat == nil {
				skipped++
				return nil
			}
			projects := owners[kind.sessionID]
			if projects == nil {
				projects = make(map[string]candidate)
				owners[kind.sessionID] = projects
			}
			if old, exists := projects[kind.project]; !exists || info.ModTime().After(old.info.ModTime()) {
				projects[kind.project] = file
			}
		}
		files = append(files, file)
		return nil
	})
	if err != nil {
		return nil, skipped, err
	}
	files = slices.DeleteFunc(files, func(file candidate) bool {
		return file.kind.sessionID != "" && file.chat == nil && owner(owners[file.kind.sessionID], file.kind) == nil
	})
	for i := range files {
		if files[i].chat == nil && files[i].kind.sessionID != "" {
			files[i].chat = owner(owners[files[i].kind.sessionID], files[i].kind)
		}
	}
	return files, skipped, nil
}

func owner(projects map[string]candidate, kind sourceEntry) *session {
	if kind.project != "" {
		return projects[kind.project].chat
	}
	if len(projects) == 1 {
		for _, file := range projects {
			return file.chat
		}
	}
	return nil
}

func readSession(ctx context.Context, root *os.Root, source string, item candidate) (*session, error) {
	file, err := regularFile(root, item.name)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	var data []byte
	if item.kind.compressed {
		data, err = codexPrefix(ctx, file, 1<<20)
	} else {
		data, err = io.ReadAll(io.LimitReader(cancelReader{ctx, file}, 1<<20))
	}
	if err != nil {
		return nil, err
	}
	if source == "codex" {
		first, _, _ := bytes.Cut(data, []byte{'\n'})
		data = bytes.TrimPrefix(first, []byte{0xef, 0xbb, 0xbf})
	}
	for line := range bytes.SplitSeq(data, []byte{'\n'}) {
		var entry struct {
			Type      json.RawMessage `json:"type"`
			ID        string          `json:"id"`
			SessionID string          `json:"sessionId"`
			Project   string          `json:"cwd"`
			Title     string          `json:"customTitle"`
			Timestamp string          `json:"timestamp"`
			Payload   struct {
				ID        string `json:"id"`
				Project   string `json:"cwd"`
				Timestamp string `json:"timestamp"`
			} `json:"payload"`
		}
		if json.Unmarshal(line, &entry) != nil {
			continue
		}
		if source == "codex" {
			switch string(entry.Type) {
			case `"session_meta"`:
				entry.SessionID, entry.Project = entry.Payload.ID, entry.Payload.Project
				if entry.Payload.Timestamp != "" {
					entry.Timestamp = entry.Payload.Timestamp
				}
			case "":
				if _, err := time.Parse(time.RFC3339Nano, entry.Timestamp); err != nil {
					return nil, nil
				}
				entry.SessionID = entry.ID
			default:
				return nil, nil
			}
		}
		if sessionID(entry.SessionID) != item.kind.sessionID {
			continue
		}
		if err := checkSource(root, item); err != nil {
			return nil, err
		}
		result := &session{Title: item.kind.sessionID, SessionID: item.kind.sessionID, Project: clean(entry.Project, 1024)}
		if title := clean(entry.Title, 240); title != "" {
			result.Title = title
		}
		if started, err := time.Parse(time.RFC3339Nano, entry.Timestamp); err == nil {
			value := archivedTime(started)
			result.Started = &value
		}
		return result, nil
	}
	return nil, nil
}

func codexPrefix(ctx context.Context, file io.Reader, limit int64) ([]byte, error) {
	input := io.LimitReader(cancelReader{ctx, file}, 4<<20)
	decoder, err := zstd.NewReader(input, zstd.WithDecoderConcurrency(1), zstd.WithDecoderMaxWindow(64<<20), zstd.WithDecoderMaxMemory(64<<20))
	if err != nil {
		return nil, err
	}
	defer decoder.Close()
	return io.ReadAll(io.LimitReader(cancelReader{ctx, decoder}, limit))
}

func clean(value string, size int) string {
	if len(value) > size {
		value = value[:size]
		for !utf8.ValidString(value) {
			value = value[:len(value)-1]
		}
	}
	return strings.Join(strings.FieldsFunc(value, func(r rune) bool { return unicode.IsControl(r) || unicode.IsSpace(r) }), " ")
}

func checkSource(root *os.Root, item candidate) error {
	current, err := root.Lstat(item.name)
	if err != nil || !current.Mode().IsRegular() || !os.SameFile(item.info, current) ||
		item.info.Size() != current.Size() || !item.info.ModTime().Equal(current.ModTime()) {
		return errArchiveChecksum
	}
	return nil
}

func (l library) backup(ctx context.Context, request Request, result *Result) error {
	if !filepath.IsAbs(request.Folder) || !slices.Contains([]string{"wechat", "whatsapp", "codex", "claudeCode"}, request.Source) {
		return errArchiveRequest
	}
	source, err := os.OpenRoot(request.Folder)
	if err != nil {
		return err
	}
	defer source.Close()
	files, skipped, err := scan(ctx, source, request.Source)
	result.Skipped = skipped
	if err != nil {
		return err
	}
	if request.Action == "inspect" {
		result.Count = len(files)
		for _, file := range files {
			result.Bytes += min(file.info.Size(), math.MaxInt64-result.Bytes)
		}
		return nil
	}
	if len(files) == 0 {
		return nil
	}
	if request.Source == "wechat" {
		release, err := bindWeChatArchive(ctx, l.stateDir, l.dest.identity, false)
		if err != nil {
			return err
		}
		defer release()
	}
	rows, err := l.records(ctx)
	if err != nil {
		return err
	}
	state := backupState{
		known: make(map[archiveCopy]record), sessions: make(map[string]record), checked: make(map[string]bool),
	}
	for _, row := range rows {
		if row.Source != request.Source {
			continue
		}
		if row.Session != nil {
			state.sessions[row.ID] = row
			continue
		}
		key := row.copyKey()
		if previous, exists := state.known[key]; !exists || newestRecordFirst(row, previous) < 0 {
			state.known[key] = row
		}
	}
	backend, err := remote.New(ctx, l.dest.config)
	if err != nil {
		return err
	}
	defer backend.Close()
	state.backend = backend
	if l.dest.dav() && (len(state.known) > 0 || len(state.sessions) > 0) {
		state.inventory, err = l.dest.davInventory(ctx, backend)
		if err != nil {
			return err
		}
	}
	for _, item := range files {
		if err := ctx.Err(); err != nil {
			return err
		}
		if checkSource(source, item) != nil {
			result.Skipped++
			continue
		}
		added, err := l.backupFile(ctx, source, item, request.Source, &state)
		if errors.Is(err, errArchiveChecksum) {
			result.Skipped++
			continue
		}
		if err != nil {
			return err
		}
		if added {
			result.Added++
		} else {
			result.Unchanged++
		}
	}
	return nil
}

type backupState struct {
	backend   remote.Backend
	known     map[archiveCopy]record
	sessions  map[string]record
	checked   map[string]bool // true includes full object verification in this run
	inventory *davArchiveInventory
	prepared  bool
}

func (l library) backupFile(ctx context.Context, source *os.Root, item candidate, kind string, state *backupState) (bool, error) {
	input, err := regularFile(source, item.name)
	if err != nil {
		return false, err
	}
	defer input.Close()
	opened, err := input.Stat()
	if err != nil || !os.SameFile(opened, item.info) {
		return false, errArchiveChecksum
	}
	file, temporary, err := stagingFile(l.root, l.dir("staging"))
	if err != nil {
		return false, err
	}
	defer l.root.Remove(temporary)
	hash := sha256.New()
	size, errCopy := io.Copy(io.MultiWriter(hash, file), io.LimitReader(cancelReader{ctx, input}, item.info.Size()+1))
	if err := errors.Join(errCopy, file.Close()); err != nil {
		return false, err
	}
	if size != item.info.Size() || checkSource(source, item) != nil {
		return false, errArchiveChecksum
	}
	digest := hex.EncodeToString(hash.Sum(nil))
	modified := item.info.ModTime()
	metadata, err := json.Marshal(item.chat)
	if err != nil {
		return false, err
	}
	seed := archiveKey(l.dest.identity, kind, item.name, digest, modified.UTC().Format(time.RFC3339Nano), sum(metadata))
	id := strings.ToUpper(seed[:8] + "-" + seed[8:12] + "-" + seed[12:16] + "-" + seed[16:20] + "-" + seed[20:32])
	inode, _ := strconv.ParseUint(seed[32:48], 16, 64)
	row := record{ID: id, Source: kind, Paths: []string{item.name}, Bytes: size, SHA256: digest, Archived: archivedTime(time.Now()),
		Target: l.dest.identity, Session: item.chat,
		Stamp: stamp{Device: -1, Inode: inode, Size: size, Links: 1, Mtime: modified.Unix(), Mnanos: modified.Nanosecond(),
			Ctime: modified.Unix(), Cnanos: modified.Nanosecond()}}
	existing, known := state.sessions[row.ID]
	if row.Session == nil {
		existing, known = state.known[row.copyKey()]
	}
	if known {
		row = existing
		if err := l.dest.checkManifest(ctx, state.backend, row, state.inventory); err == nil {
			return false, l.backupObject(ctx, state, row, temporary, false)
		} else if !errors.Is(err, remote.ErrNotFound) {
			return false, err
		}
	}
	if err := l.backupObject(ctx, state, row, temporary, true); err != nil {
		return false, err
	}
	if err := checkSource(source, item); err != nil {
		return false, err
	}
	return l.publish(ctx, state.backend, row)
}

func (l library) backupObject(ctx context.Context, state *backupState, row record, temporary string, verify bool) error {
	full, checked := state.checked[row.SHA256]
	if full || (checked && !verify) {
		return nil
	}
	if !verify {
		if err := l.dest.checkObject(ctx, state.backend, row, state.inventory); err == nil {
			state.checked[row.SHA256] = false
			return nil
		} else if !errors.Is(err, remote.ErrNotFound) {
			return err
		}
	}
	if !state.prepared {
		if err := l.dest.prepare(ctx, state.backend); err != nil {
			return err
		}
		state.prepared = true
	}
	if err := l.dest.put(ctx, state.backend, "objects/"+row.SHA256+".bin",
		filepath.Join(l.root.Name(), filepath.FromSlash(temporary)), row.SHA256, row.Bytes); err != nil {
		return err
	}
	state.checked[row.SHA256] = true
	return nil
}

func (l library) publish(ctx context.Context, backend remote.Backend, row record) (bool, error) {
	data, err := json.Marshal(row)
	if err != nil {
		return false, err
	}
	if _, err := parseRecord(data, l.dest.identity, row.ID); err != nil {
		return false, err
	}
	file, temporary, err := stagingFile(l.root, l.dir("staging"))
	if err != nil {
		return false, err
	}
	defer l.root.Remove(temporary)
	_, writeErr := file.Write(data)
	if err := errors.Join(writeErr, file.Close()); err != nil {
		return false, err
	}
	name := "records/" + row.manifest().filename()
	if err := l.dest.put(ctx, backend, name, filepath.Join(l.root.Name(), filepath.FromSlash(temporary)), sum(data), int64(len(data))); err != nil {
		if !errors.Is(err, errArchiveChecksum) {
			return false, err
		}
		previous, fetchErr := l.dest.readManifest(ctx, backend, row.manifest())
		if fetchErr != nil {
			return false, fetchErr
		}
		if !sameVersion(row, previous) {
			return false, err
		}
		row = previous
	}
	return l.insert(row)
}
