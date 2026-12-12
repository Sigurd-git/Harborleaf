package attachmentarchive

import (
	"encoding/json"
	"math"
	"path"
	"reflect"
	"regexp"
	"slices"
	"strings"
	"time"
)

// The server format predates the portable gallery. Foundation encodes archived
// and started as seconds since 2001, while stamp.mtime is in Unix seconds.
const foundationEpoch = 978307200

type stamp struct {
	Device int32  `json:"device"`
	Inode  uint64 `json:"inode"`
	Size   int64  `json:"size"`
	Blocks int64  `json:"blocks"`
	Links  int    `json:"links"`
	Mtime  int64  `json:"mtime"`
	Mnanos int    `json:"mnanos"`
	Ctime  int64  `json:"ctime"`
	Cnanos int    `json:"cnanos"`
}

type session struct {
	Title     string   `json:"title"`
	Project   string   `json:"project,omitempty"`
	SessionID string   `json:"sessionID"`
	Started   *float64 `json:"started,omitempty"`
}

type wechatMigration struct {
	OriginalID string   `json:"originalID"`
	Paths      []string `json:"paths"`
}

type record struct {
	ID              string           `json:"id"`
	Source          string           `json:"source"`
	Paths           []string         `json:"paths"`
	Bytes           int64            `json:"bytes"`
	SHA256          string           `json:"sha256"`
	Archived        float64          `json:"archived"`
	Stamp           stamp            `json:"stamp"`
	Target          string           `json:"target"`
	Session         *session         `json:"session,omitempty"`
	WeChatMigration *wechatMigration `json:"wechatMigration,omitempty"`
}

type manifestFile struct {
	id              string
	compressedCodex bool
}

func parseManifestFile(filename string) (manifestFile, bool) {
	id, extension, _ := strings.Cut(filename, ".")
	return manifestFile{id, extension == "codex-zstd"}, archiveUUID.MatchString(id) && (extension == "json" || extension == "codex-zstd")
}

func (m manifestFile) filename() string {
	if m.compressedCodex {
		return m.id + ".codex-zstd"
	}
	return m.id + ".json"
}

func (m manifestFile) slot() string {
	if m.compressedCodex {
		return m.filename()
	}
	return m.id
}

func (r record) manifest() manifestFile {
	return manifestFile{r.ID, r.Source == "codex" && compressedCodex(r.filename())}
}

func readManifestRecord(data []byte, target string, manifest manifestFile) (record, error) {
	row, err := parseRecord(data, target, manifest.id)
	if err != nil {
		return record{}, err
	}
	if row.manifest() != manifest {
		return record{}, errArchiveChecksum
	}
	return row, nil
}

func parseRecord(data []byte, target, id string) (record, error) {
	var row record
	if len(data) >= archiveManifestLimit || json.Unmarshal(data, &row) != nil ||
		row.ID != id || !archiveUUID.MatchString(id) || row.Target != target || row.Bytes <= 0 || row.Bytes == math.MaxInt64 ||
		row.Bytes != row.Stamp.Size || !validArchiveHex(row.SHA256, 64) || len(row.Paths) == 0 || len(row.Paths) > row.Stamp.Links {
		return record{}, errArchiveChecksum
	}
	seen := make(map[string]bool, len(row.Paths))
	var first sourceEntry
	for i, file := range row.Paths {
		if seen[file] || !safeRelative(file) {
			return record{}, errArchiveChecksum
		}
		seen[file] = true
		kind, ok := matchSource(row.Source, file)
		if i == 0 {
			first = kind
		}
		if !ok || (kind.sessionID == "") != (row.Session == nil) ||
			(row.Session != nil && (first != kind || row.Session.SessionID != kind.sessionID || row.Session.Title == "" ||
				len(row.Session.Title) > 240 || len(row.Session.Project) > 1024)) {
			return record{}, errArchiveChecksum
		}
	}
	if migration := row.WeChatMigration; migration != nil {
		if row.Source != "wechat" || migration.OriginalID == row.ID || !archiveUUID.MatchString(migration.OriginalID) || len(migration.Paths) == 0 {
			return record{}, errArchiveChecksum
		}
		legacy := make(map[string]bool, len(migration.Paths))
		for _, name := range migration.Paths {
			parts := strings.Split(name, "/")
			if !safeRelative(name) || len(parts) < 6 || parts[1] != "Message" || parts[2] != "MessageTemp" || legacy[name] {
				return record{}, errArchiveChecksum
			}
			switch parts[4] {
			case "Image", "File", "OpenData", "Video":
			default:
				return record{}, errArchiveChecksum
			}
			legacy[name] = true
		}
	}
	return row, nil
}

func galleryRecords(rows []record) []record {
	hidden := supersededWeChatRecords(rows)
	slices.SortFunc(rows, newestRecordFirst)
	copies := make(map[archiveCopy]bool)
	return slices.DeleteFunc(rows, func(row record) bool {
		if hidden[row.ID] {
			return true
		}
		if row.Session != nil {
			return false
		}
		key := row.copyKey()
		if copies[key] {
			return true
		}
		copies[key] = true
		return false
	})
}

func supersededWeChatRecords(rows []record) map[string]bool {
	if !slices.ContainsFunc(rows, func(row record) bool { return row.WeChatMigration != nil }) {
		return nil
	}
	originals := make(map[string]record, len(rows))
	for _, row := range rows {
		if row.WeChatMigration == nil {
			originals[row.ID] = row
		}
	}
	hidden := make(map[string]bool)
	for _, row := range rows {
		if row.WeChatMigration == nil {
			continue
		}
		original, ok := originals[row.WeChatMigration.OriginalID]
		if ok && original.Source == row.Source && original.Target == row.Target && slices.Equal(original.Paths, row.Paths) &&
			original.Stamp == row.Stamp && original.Bytes == row.Bytes && original.SHA256 == row.SHA256 {
			hidden[original.ID] = true
		}
	}
	return hidden
}

type archiveCopy struct {
	target, source, paths, sha256, legacyPaths string
	size                                       int64
}

func pathGroupKey(paths []string) string {
	if len(paths) <= 1 {
		return strings.Join(paths, "\x00")
	}
	sorted := slices.Clone(paths)
	slices.Sort(sorted)
	return strings.Join(sorted, "\x00")
}

func (r record) copyKey() archiveCopy {
	key := archiveCopy{target: r.Target, source: r.Source, paths: pathGroupKey(r.Paths), sha256: r.SHA256, size: r.Bytes}
	if r.WeChatMigration != nil {
		key.legacyPaths = pathGroupKey(r.WeChatMigration.Paths)
	}
	return key
}

func newestRecordFirst(a, b record) int {
	if a.Archived > b.Archived {
		return -1
	}
	if a.Archived < b.Archived {
		return 1
	}
	return strings.Compare(b.ID, a.ID)
}

func (r record) searchText() string {
	modified := time.Unix(r.Stamp.Mtime, int64(r.Stamp.Mnanos)).In(time.Local)
	fields := []string{r.Source, r.ID, r.SHA256, "sha256", modified.Format("2006-01-02 2006/01/02 2006年1月2日")}
	fields = append(fields, r.Paths...)
	if r.Session != nil {
		fields = append(fields, r.Session.Title, r.Session.SessionID, r.Session.Project)
	}
	switch r.Source {
	case "claudeCode":
		fields = append(fields, "Claude Code")
	case "whatsapp":
		fields = append(fields, "WhatsApp")
	case "wechat":
		fields = append(fields, "微信 WeChat")
		if r.WeChatMigration != nil {
			fields = append(fields, r.WeChatMigration.Paths...)
		}
		for _, name := range r.Paths {
			parts := strings.Split(name, "/")
			switch parts[2] {
			case "file":
				fields = append(fields, "文件 文档 附件 file document attachment")
			case "video":
				fields = append(fields, "视频 附件 video attachment")
			case "attach":
				fields = append(fields, "图片 照片 图像 附件 image photo attachment")
			}
		}
	}
	return searchText(strings.Join(fields, " "))
}

func searchText(value string) string {
	return strings.ToLower(strings.ReplaceAll(value, "\\", "/"))
}

func sameVersion(a, b record) bool {
	a.Archived = b.Archived
	return reflect.DeepEqual(a, b)
}

func (r record) filename() string {
	for _, name := range r.Paths {
		if !strings.HasSuffix(name, "_h.dat") {
			return path.Base(name)
		}
	}
	return path.Base(r.Paths[0])
}

func (r record) previewName() string {
	ext := strings.ToLower(path.Ext(r.filename()))
	switch ext {
	case ".jsonl", ".json":
		ext = ".txt"
	case ".zst":
		if !r.manifest().compressedCodex {
			return ""
		}
	case ".txt", ".pdf", ".csv", ".epub", ".doc", ".docx", ".xls", ".xlsx", ".ppt", ".pptx",
		".jpeg", ".jpg", ".png", ".heic", ".gif", ".webp", ".mp4", ".mov", ".m4v", ".3gp",
		".opus", ".m4a", ".aac", ".mp3", ".zip", ".rar", ".7z", ".gz":
	default:
		return ""
	}
	// Use a controlled name so a manifest cannot supply a device name,
	// executable extension, alternate data stream or local path.
	return "preview" + ext
}

var documents = []string{".pdf", ".doc", ".docx", ".xls", ".xlsx", ".ppt", ".pptx", ".zip", ".rar", ".7z", ".txt", ".csv", ".epub", ".dmg", ".pages", ".numbers", ".key", ".gz"}
var media = []string{".jpg", ".jpeg", ".png", ".heic", ".gif", ".webp", ".mp4", ".mov", ".m4v", ".3gp", ".opus", ".m4a", ".aac", ".mp3"}
var rollout = regexp.MustCompile(`^rollout-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}-(.+)$`)
var historyName = regexp.MustCompile(`^[0-9a-fA-F]+@v[0-9]+$`)

type sourceEntry struct {
	sessionID  string
	project    string
	transcript bool
	compressed bool
}

func matchSource(source, filename string) (sourceEntry, bool) {
	parts := strings.Split(filename, "/")
	name := strings.ToLower(parts[len(parts)-1])
	ext := path.Ext(name)
	var entry sourceEntry
	switch source {
	case "wechat":
		if len(parts) < 5 || parts[1] != "msg" {
			return entry, false
		}
		switch parts[2] {
		case "file":
			return entry, len(parts) == 5 && slices.Contains(documents, ext)
		case "video":
			return entry, len(parts) == 5 && strings.HasSuffix(name, "_raw.mp4")
		case "attach":
			return entry, len(parts) == 7 && parts[5] == "Img" && ext == ".dat" && !strings.HasSuffix(name, "_t.dat")
		}
	case "whatsapp":
		return entry, len(parts) >= 4 && (slices.Contains(documents, ext) || slices.Contains(media, ext))
	case "codex":
		return codexEntry(parts, ext)
	case "claudeCode":
		return claudeEntry(parts, ext)
	}
	return entry, false
}

func sessionID(name string) string {
	id := strings.ToUpper(name)
	if archiveUUID.MatchString(id) {
		return strings.ToLower(id)
	}
	return ""
}

func codexDates(parts []string) bool {
	for index, value := range parts {
		if len(value) != [3]int{4, 2, 2}[index] || strings.Trim(value, "0123456789") != "" {
			return false
		}
	}
	return true
}

func codexEntry(parts []string, ext string) (sourceEntry, bool) {
	var entry sourceEntry
	switch parts[0] {
	case "sessions", "archived_sessions":
		name := parts[len(parts)-1]
		compressed := compressedCodex(name)
		if compressed {
			ext = ".jsonl.zst"
		}
		if (ext != ".jsonl" && !compressed) || (parts[0] == "sessions" && (len(parts) != 5 || !codexDates(parts[1:4]))) ||
			(parts[0] == "archived_sessions" && len(parts) != 2) {
			return entry, false
		}
		match := rollout.FindStringSubmatch(name[:len(name)-len(ext)])
		if len(match) != 2 {
			return entry, false
		}
		id, extra, suffix := strings.Cut(match[1], "_")
		entry = sourceEntry{sessionID: sessionID(id), transcript: true, compressed: compressed}
		return entry, entry.sessionID != "" && (!suffix || sessionID(extra) != "")
	case "generated_images":
		if len(parts) == 3 && slices.Contains([]string{".png", ".jpg", ".jpeg", ".webp", ".gif"}, ext) {
			entry.sessionID = sessionID(parts[1])
		}
	}
	return entry, entry.sessionID != ""
}

func compressedCodex(name string) bool {
	return strings.HasSuffix(strings.ToLower(name), ".jsonl.zst")
}

func claudeEntry(parts []string, ext string) (sourceEntry, bool) {
	var entry sourceEntry
	name := parts[len(parts)-1]
	switch {
	case parts[0] == "projects" && len(parts) == 3 && ext == ".jsonl":
		entry = sourceEntry{sessionID: sessionID(name[:len(name)-len(ext)]), project: parts[1], transcript: true}
	case parts[0] == "projects" && len(parts) == 5:
		if parts[3] == "subagents" && strings.HasPrefix(name, "agent-") && (ext == ".json" || ext == ".jsonl") ||
			parts[3] == "tool-results" && (ext == ".json" || ext == ".txt") {
			entry = sourceEntry{sessionID: sessionID(parts[2]), project: parts[1]}
		}
	case parts[0] == "file-history" && len(parts) == 3 && historyName.MatchString(name):
		entry.sessionID = sessionID(parts[1])
	}
	return entry, entry.sessionID != ""
}

func descend(source string, parts []string) bool {
	switch source {
	case "wechat":
		if len(parts) == 2 {
			return parts[1] == "msg"
		}
		if len(parts) == 3 {
			return slices.Contains([]string{"file", "video", "attach"}, parts[2])
		}
		return len(parts) < 6 || (len(parts) == 6 && parts[2] == "attach" && parts[5] == "Img")
	case "whatsapp":
		return true
	}
	switch parts[0] {
	case "sessions":
		return source == "codex" && len(parts) <= 4 && codexDates(parts[1:])
	case "archived_sessions":
		return source == "codex" && len(parts) == 1
	case "generated_images", "file-history":
		return (source == "codex") == (parts[0] == "generated_images") &&
			(len(parts) == 1 || len(parts) == 2 && sessionID(parts[1]) != "")
	case "projects":
		return source == "claudeCode" && (len(parts) <= 2 || len(parts) <= 4 && sessionID(parts[2]) != "" &&
			(len(parts) == 3 || slices.Contains([]string{"subagents", "tool-results"}, parts[3])))
	}
	return false
}
