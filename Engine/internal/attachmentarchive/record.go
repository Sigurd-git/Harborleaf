package attachmentarchive

import (
	"encoding/json"
	"math"
	"path"
	"reflect"
	"regexp"
	"slices"
	"strings"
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

type record struct {
	ID       string   `json:"id"`
	Source   string   `json:"source"`
	Paths    []string `json:"paths"`
	Bytes    int64    `json:"bytes"`
	SHA256   string   `json:"sha256"`
	Archived float64  `json:"archived"`
	Stamp    stamp    `json:"stamp"`
	Target   string   `json:"target"`
	Session  *session `json:"session,omitempty"`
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
	return row, nil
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
		if ext != ".jsonl" || (parts[0] == "sessions" && (len(parts) != 5 || !codexDates(parts[1:4]))) ||
			(parts[0] == "archived_sessions" && len(parts) != 2) {
			return entry, false
		}
		name := parts[len(parts)-1]
		match := rollout.FindStringSubmatch(name[:len(name)-len(ext)])
		if len(match) != 2 {
			return entry, false
		}
		id, extra, suffix := strings.Cut(match[1], "_")
		entry = sourceEntry{sessionID: sessionID(id), transcript: true}
		return entry, entry.sessionID != "" && (!suffix || sessionID(extra) != "")
	case "generated_images":
		if len(parts) == 3 && slices.Contains([]string{".png", ".jpg", ".jpeg", ".webp", ".gif"}, ext) {
			entry.sessionID = sessionID(parts[1])
		}
	}
	return entry, entry.sessionID != ""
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
