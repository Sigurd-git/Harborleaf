package store

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path"
	"sort"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

// A folder deletion never recurses on its own: the server may hold items this
// device has not seen. These errors route the user to an explicit review of
// that remainder instead of replaying the same refused deletion.
var (
	ErrFolderNotEmpty    = errors.New("服务器上的文件夹里还有内容，请先查看剩余内容再决定")
	ErrRemainderChanged  = errors.New("服务器上的内容在你查看之后发生了变化，请重新查看")
	ErrRemainderTooLarge = errors.New("剩余内容太多，无法一次确认；请先处理其中的子文件夹")
)

const (
	folderNotEmptyMessage     = "服务器上的文件夹还包含内容"
	deleteUnconfirmedMessage  = "无法确认先前的删除结果"
	missingBaselineMessage    = "缺少可靠基准哈希"
	remainderLimit            = 2000
	remainderListingTimeout   = 60 * time.Second
	emptySHA256               = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
	remainderBlockedByPending = "local_pending"
)

// conflictReasonCode is derived from the persisted cause so that conflicts
// recorded by earlier builds receive the same explanation after an update.
func conflictReasonCode(o *Operation) string {
	switch {
	case o.Kind == "delete" && strings.Contains(o.Error, folderNotEmptyMessage):
		return "folder_not_empty"
	case o.Kind == "delete" && strings.Contains(o.Error, deleteUnconfirmedMessage):
		return "delete_unconfirmed"
	case strings.Contains(o.Error, missingBaselineMessage):
		return "missing_baseline"
	case strings.Contains(o.Error, errIncompleteMoveConflict.Error()):
		return "incomplete_move"
	case o.Kind == "delete" && o.Base.IsDir:
		return "folder_changed"
	default:
		return "remote_changed"
	}
}

type RemainderEntry struct {
	Path        string `json:"path"`
	IsDirectory bool   `json:"isDirectory"`
	Size        int64  `json:"size"`
	ModifiedAt  int64  `json:"modifiedAt"`
	// Blocked names why this item cannot be part of the deletion.
	Blocked string `json:"blocked,omitempty"`
}

type DeleteRemainder struct {
	OperationID string           `json:"operationID"`
	Path        string           `json:"path"`
	Exists      bool             `json:"exists"`
	Entries     []RemainderEntry `json:"entries"`
	Truncated   bool             `json:"truncated"`
	// Token binds a confirmation to exactly this listing.
	Token string `json:"token"`
	// IsolatedPath is a WebDAV collection left by an interrupted deletion.
	IsolatedPath string `json:"isolatedPath,omitempty"`
}

type RemainderResult struct {
	Queued       int  `json:"queued"`
	Kept         int  `json:"kept"`
	FolderQueued bool `json:"folderQueued"`
}

func (s *Store) folderDeleteConflict(id string) (*Operation, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	o, e := scanOp(s.db.QueryRow(`SELECT `+opCols+` FROM ops WHERE id=? AND state='conflict'`, id))
	if errors.Is(e, sql.ErrNoRows) {
		return nil, os.ErrNotExist
	}
	if e != nil {
		return nil, e
	}
	if o.Kind != "delete" || !o.Base.IsDir {
		return nil, syscall.EINVAL
	}
	var trashReferences int
	if e = s.db.QueryRow(`SELECT count(*) FROM trash_members m JOIN trash t ON t.id=m.trash_id WHERE m.node=? AND t.state='trashed'`, o.Node).Scan(&trashReferences); e != nil {
		return nil, e
	}
	if trashReferences > 0 {
		return nil, errors.New("回收内容的同步冲突不能采用通用覆盖选项；请先恢复内容或排除远端占位")
	}
	return o, nil
}

// listRemainder walks the remote folder breadth first. It only reads.
func listRemainder(ctx context.Context, b remote.Backend, root string, limit int) (entries []remote.Entry, exists, truncated bool, e error) {
	v, e := b.Stat(ctx, root)
	if missingRemoteEntry(e) {
		return nil, false, false, nil
	}
	if e != nil {
		return nil, false, false, e
	}
	if !v.IsDir {
		return nil, false, false, fmt.Errorf("服务器上这个位置现在是一个文件: %w", ErrRemainderChanged)
	}
	queue := []string{root}
	for len(queue) > 0 {
		directory := queue[0]
		queue = queue[1:]
		listed, err := b.List(ctx, directory)
		if err != nil {
			if missingRemoteEntry(err) {
				if directory == root {
					return nil, false, false, nil
				}
				continue
			}
			return nil, false, false, err
		}
		sort.Slice(listed, func(i, j int) bool { return listed[i].Path < listed[j].Path })
		seen := map[string]bool{}
		for _, entry := range listed {
			cleaned, err := clean(entry.Path)
			parent := path.Dir(entry.Path)
			if parent == "." {
				parent = ""
			}
			if err != nil || cleaned != entry.Path || parent != directory || seen[entry.Path] || strings.ContainsAny(entry.Path, "\x00\r\n") {
				return nil, false, false, errors.New("invalid directory entry path")
			}
			seen[entry.Path] = true
			if len(entries) >= limit {
				return entries, true, true, nil
			}
			entry.Exists = true
			if !entry.IsDir && entry.Size == 0 {
				entry.Hash = emptySHA256
			}
			entries = append(entries, entry)
			if entry.IsDir {
				queue = append(queue, entry.Path)
			}
		}
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Path < entries[j].Path })
	return entries, true, false, nil
}

func remainderToken(id string, exists bool, entries []remote.Entry) string {
	h := sha256.New()
	fmt.Fprintf(h, "%s\x00%t\n", id, exists)
	for _, entry := range entries {
		if entry.IsDir {
			fmt.Fprintf(h, "%s\x00d\n", entry.Path)
		} else {
			fmt.Fprintf(h, "%s\x00%d\x00%d\x00%s\n", entry.Path, entry.Size, entry.ModTime, entry.ETag)
		}
	}
	return hex.EncodeToString(h.Sum(nil))
}

type rowQuerier interface {
	Query(string, ...any) (*sql.Rows, error)
}

// pendingUnder returns paths below root that carry unfinished local work.
// Caller holds s.mu.
func pendingUnder(q rowQuerier, root, except string) ([]string, error) {
	prefix := root + "/"
	length := utf8.RuneCountInString(prefix)
	rows, e := q.Query(`SELECT path,dest FROM ops WHERE state NOT IN ('done','cancelled','resolved') AND id<>? AND (substr(path,1,?)=? OR substr(dest,1,?)=?)`,
		except, length, prefix, length, prefix)
	if e != nil {
		return nil, e
	}
	defer rows.Close()
	var pending []string
	for rows.Next() {
		var p, dest string
		if e = rows.Scan(&p, &dest); e != nil {
			return nil, e
		}
		for _, candidate := range []string{p, dest} {
			if strings.HasPrefix(candidate, prefix) {
				pending = append(pending, candidate)
			}
		}
	}
	return pending, rows.Err()
}

func blockedByPending(entryPath string, pending []string) bool {
	for _, p := range pending {
		if p == entryPath || strings.HasPrefix(p, entryPath+"/") {
			return true
		}
	}
	return false
}

// ReviewDeleteRemainder lists what the server still holds inside a folder
// whose deletion was refused. Nothing is changed on either side.
func (s *Store) ReviewDeleteRemainder(ctx context.Context, id string) (DeleteRemainder, error) {
	o, e := s.folderDeleteConflict(id)
	if e != nil {
		return DeleteRemainder{}, e
	}
	b, e := s.remoteBackend()
	if e != nil {
		return DeleteRemainder{}, e
	}
	ctx, cancel := context.WithTimeout(ctx, remainderListingTimeout)
	defer cancel()
	entries, exists, truncated, e := listRemainder(ctx, b, o.Path, remainderLimit)
	if e != nil {
		if !errors.Is(e, ErrRemainderChanged) {
			s.remoteFailure(e)
		}
		return DeleteRemainder{}, e
	}
	result := DeleteRemainder{OperationID: o.ID, Path: o.Path, Exists: exists, Truncated: truncated, Entries: []RemainderEntry{}, Token: remainderToken(o.ID, exists, entries)}
	if _, ok := b.(remote.DirectoryDeleter); ok {
		isolated := path.Join(path.Dir(o.Path), ".harborleaf-delete-"+o.ID)
		if _, err := b.Stat(ctx, isolated); err == nil {
			result.IsolatedPath = isolated
		}
	}
	s.mu.Lock()
	pending, e := pendingUnder(s.db, o.Path, o.ID)
	s.mu.Unlock()
	if e != nil {
		return DeleteRemainder{}, e
	}
	for _, entry := range entries {
		item := RemainderEntry{Path: entry.Path, IsDirectory: entry.IsDir, Size: entry.Size, ModifiedAt: time.Unix(0, entry.ModTime).Unix()}
		if entry.IsDir {
			item.Size = 0
		}
		if blockedByPending(entry.Path, pending) {
			item.Blocked = remainderBlockedByPending
		}
		result.Entries = append(result.Entries, item)
	}
	return result, nil
}

// ConfirmDeleteRemainder deletes exactly the reviewed listing, minus the
// excluded paths. Every item is queued with the version the user saw, so an
// item which changes afterwards is preserved by its own baseline check, and a
// later addition keeps its folder. The folder itself is only removed when
// nothing in it was kept.
func (s *Store) ConfirmDeleteRemainder(ctx context.Context, id, token string, excluded []string) (RemainderResult, error) {
	if e := s.editable(); e != nil {
		return RemainderResult{}, e
	}
	o, e := s.folderDeleteConflict(id)
	if e != nil {
		return RemainderResult{}, e
	}
	b, e := s.remoteBackend()
	if e != nil {
		return RemainderResult{}, e
	}
	listingContext, cancel := context.WithTimeout(ctx, remainderListingTimeout)
	entries, exists, truncated, e := listRemainder(listingContext, b, o.Path, remainderLimit)
	cancel()
	if e != nil {
		if !errors.Is(e, ErrRemainderChanged) {
			s.remoteFailure(e)
		}
		return RemainderResult{}, e
	}
	if truncated {
		return RemainderResult{}, ErrRemainderTooLarge
	}
	if token == "" || token != remainderToken(o.ID, exists, entries) {
		return RemainderResult{}, ErrRemainderChanged
	}
	listed := make(map[string]bool, len(entries))
	for _, entry := range entries {
		listed[entry.Path] = true
	}
	kept := map[string]bool{}
	keep := func(p string) {
		// A kept item keeps every folder above it.
		for ; p != o.Path && p != "." && p != "" && !kept[p]; p = path.Dir(p) {
			kept[p] = true
		}
		kept[o.Path] = true
	}
	for _, p := range excluded {
		if !listed[p] {
			return RemainderResult{}, syscall.EINVAL
		}
		keep(p)
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	n, e := s.nodeByID(o.Node)
	if e != nil {
		return RemainderResult{}, e
	}
	live, e := s.lookup(o.Path)
	if e == nil && live.ID != n.ID {
		return RemainderResult{}, errors.New("原路径已有后续本地内容，请先处理该副本")
	}
	if e != nil && !errors.Is(e, os.ErrNotExist) {
		return RemainderResult{}, e
	}
	tx, e := s.db.Begin()
	if e != nil {
		return RemainderResult{}, e
	}
	defer tx.Rollback()
	updated, e := tx.Exec(`UPDATE ops SET state='resolved' WHERE id=? AND state='conflict'`, id)
	if e != nil {
		return RemainderResult{}, e
	}
	if count, err := updated.RowsAffected(); err != nil {
		return RemainderResult{}, err
	} else if count != 1 {
		return RemainderResult{}, os.ErrNotExist
	}
	pending, e := pendingUnder(tx, o.Path, o.ID)
	if e != nil {
		return RemainderResult{}, e
	}
	for _, entry := range entries {
		if blockedByPending(entry.Path, pending) {
			keep(entry.Path)
		}
	}
	var lastRow int64
	if e = tx.QueryRow(`SELECT COALESCE(MAX(rowid),0) FROM ops`).Scan(&lastRow); e != nil {
		return RemainderResult{}, e
	}

	// Parents sort before their children, so every item finds its parent node.
	type target struct {
		node *Node
		path string
		base remote.Version
	}
	ids := map[string]int64{o.Path: n.ID}
	hidden := map[int64]bool{n.ID: n.Deleted}
	var targets []target
	now := time.Now().UnixNano()
	for _, entry := range entries {
		parentID, ok := ids[path.Dir(entry.Path)]
		if !ok {
			return RemainderResult{}, ErrRemainderChanged
		}
		remove := !kept[entry.Path]
		if !remove && !entry.IsDir {
			continue
		}
		var nodeID int64
		err := tx.QueryRow(`SELECT id FROM nodes WHERE parent=? AND name=? AND deleted=0`, parentID, path.Base(entry.Path)).Scan(&nodeID)
		if errors.Is(err, sql.ErrNoRows) {
			// The server holds an item this device never listed. It only needs
			// an identity for its queued deletion; a kept folder stays visible.
			tombstone := remove || hidden[parentID]
			res, err := tx.Exec(`INSERT INTO nodes(parent,name,dir,size,mtime,complete,base,accessed,deleted) VALUES(?,?,?,?,?,?,?,?,?)`,
				parentID, path.Base(entry.Path), entry.IsDir, entry.Size, entry.ModTime, entry.IsDir || entry.Size == 0, encode(entry.Version), now, tombstone)
			if err != nil {
				return RemainderResult{}, err
			}
			if nodeID, err = res.LastInsertId(); err != nil {
				return RemainderResult{}, err
			}
			hidden[nodeID] = tombstone
		} else if err != nil {
			return RemainderResult{}, err
		}
		if entry.IsDir {
			ids[entry.Path] = nodeID
		}
		if remove {
			node, err := scanNode(tx.QueryRow(`SELECT `+nodeCols+` FROM nodes WHERE id=?`, nodeID))
			if err != nil {
				return RemainderResult{}, err
			}
			targets = append(targets, target{node: node, path: entry.Path, base: entry.Version})
		}
	}
	// Children are queued first: a folder's deletion then waits for them.
	sort.SliceStable(targets, func(i, j int) bool {
		return strings.Count(targets[i].path, "/") > strings.Count(targets[j].path, "/")
	})
	const tombstoneSubtree = `WITH RECURSIVE subtree(id) AS (SELECT ? UNION ALL SELECT n.id FROM nodes n JOIN subtree s ON n.parent=s.id) UPDATE nodes SET deleted=1 WHERE id IN subtree`
	for _, item := range targets {
		if e = s.enqueue(tx, item.node, "delete", item.path, "", item.base, 0); e != nil {
			return RemainderResult{}, e
		}
		if _, e = tx.Exec(tombstoneSubtree, item.node.ID); e != nil {
			return RemainderResult{}, e
		}
	}
	result := RemainderResult{Queued: len(targets), Kept: len(entries) - len(targets)}
	if !kept[o.Path] {
		if e = s.enqueue(tx, n, "delete", o.Path, "", n.Base, 0); e != nil {
			return RemainderResult{}, e
		}
		if _, e = tx.Exec(tombstoneSubtree, n.ID); e != nil {
			return RemainderResult{}, e
		}
		result.FolderQueued = true
	}
	rows, e := tx.Query(`SELECT id,path FROM ops WHERE rowid>? AND kind='delete' AND state='queued' ORDER BY rowid`, lastRow)
	if e != nil {
		return RemainderResult{}, e
	}
	var created []string
	successor := ""
	for rows.Next() {
		var opID, opPath string
		if e = rows.Scan(&opID, &opPath); e != nil {
			rows.Close()
			return RemainderResult{}, e
		}
		created = append(created, opID)
		if opPath == o.Path {
			successor = opID
		}
	}
	e = rows.Err()
	rows.Close()
	if e != nil {
		return RemainderResult{}, e
	}
	// The original subtree deletion still owns these replacements: a lost
	// response must not replay any of them on a recreated item.
	for _, opID := range created {
		if _, e = tx.Exec(`INSERT INTO permanent_delete_ops(operation_id,sync_id) SELECT operation_id,? FROM permanent_delete_ops WHERE sync_id=?`, opID, o.ID); e != nil {
			return RemainderResult{}, e
		}
	}
	// A parent deletion waited for this folder. It now waits for the folder's
	// replacement, or for the reviewed items when the folder itself is kept.
	replacements := created
	if successor != "" {
		replacements = []string{successor}
	}
	if e = replaceDependency(tx, o.ID, replacements); e != nil {
		return RemainderResult{}, e
	}
	if e = tx.Commit(); e != nil {
		return RemainderResult{}, e
	}
	s.signal()
	return result, nil
}

func replaceDependency(tx *sql.Tx, old string, replacements []string) error {
	rows, e := tx.Query(`SELECT id,depends FROM ops WHERE kind='delete' AND state IN ('queued','retry') AND instr(depends,?)>0`, old)
	if e != nil {
		return e
	}
	type update struct{ id, depends string }
	var updates []update
	skip := make(map[string]bool, len(replacements))
	for _, r := range replacements {
		skip[r] = true
	}
	for rows.Next() {
		var opID, raw string
		if e = rows.Scan(&opID, &raw); e != nil {
			rows.Close()
			return e
		}
		if skip[opID] {
			continue
		}
		var deps []string
		if json.Unmarshal([]byte(raw), &deps) != nil {
			continue
		}
		next := make([]string, 0, len(deps)+len(replacements))
		have := map[string]bool{}
		found := false
		for _, dep := range deps {
			if dep == old {
				found = true
				continue
			}
			have[dep] = true
			next = append(next, dep)
		}
		if !found {
			continue
		}
		for _, r := range replacements {
			if !have[r] {
				next = append(next, r)
			}
		}
		updates = append(updates, update{opID, encode(next)})
	}
	e = rows.Err()
	rows.Close()
	if e != nil {
		return e
	}
	for _, u := range updates {
		if _, e = tx.Exec(`UPDATE ops SET depends=? WHERE id=?`, u.depends, u.id); e != nil {
			return e
		}
	}
	return nil
}

// requireEmptyRemoteFolder guards the plain "delete anyway" decision. It only
// lets a folder deletion be queued again when that deletion can succeed.
func (s *Store) requireEmptyRemoteFolder(p string) error {
	b, e := s.remoteBackend()
	if e != nil {
		return e
	}
	ctx, cancel := context.WithTimeout(s.ctx, 15*time.Second)
	defer cancel()
	entries, e := b.List(ctx, p)
	if missingRemoteEntry(e) {
		return nil
	}
	if e != nil {
		s.remoteFailure(e)
		return e
	}
	if len(entries) > 0 {
		return ErrFolderNotEmpty
	}
	return nil
}
