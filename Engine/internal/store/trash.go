package store

import (
	"context"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"path"
	"strings"
	"syscall"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

const trashDirectory = ".harborleaf-trash"

// TrashItem is a durable receipt. ID is independent of the sync operation ID;
// retries with the same receipt ID never allocate a second namespace move.
type TrashItem struct {
	ID                 string `json:"id"`
	OriginalPath       string `json:"originalPath"`
	TrashedPath        string `json:"trashedPath"`
	DeletedAt          string `json:"deletedAt"`
	RestoredAt         string `json:"restoredAt,omitempty"`
	Size               int64  `json:"size"`
	IsDirectory        bool   `json:"isDirectory"`
	State              string `json:"state"`
	OperationID        string `json:"operationID"`
	RestoreOperationID string `json:"restoreOperationID,omitempty"`
}

const trashColumns = `id,original_path,trashed_path,deleted_at,restored_at,size,is_directory,state,operation_id,restore_operation_id`

func scanTrash(row interface{ Scan(...any) error }) (TrashItem, error) {
	var item TrashItem
	err := row.Scan(&item.ID, &item.OriginalPath, &item.TrashedPath, &item.DeletedAt, &item.RestoredAt,
		&item.Size, &item.IsDirectory, &item.State, &item.OperationID, &item.RestoreOperationID)
	return item, err
}

func validTrashID(id string) bool {
	if len(id) != 36 || id[8] != '-' || id[13] != '-' || id[18] != '-' || id[23] != '-' {
		return false
	}
	decoded, err := hex.DecodeString(strings.ReplaceAll(id, "-", ""))
	return err == nil && len(decoded) == 16
}

func (s *Store) ListTrash() ([]TrashItem, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	rows, err := s.db.Query(`SELECT ` + trashColumns + ` FROM trash WHERE state='trashed' ORDER BY deleted_at DESC,id`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	items := make([]TrashItem, 0)
	for rows.Next() {
		item, err := scanTrash(rows)
		if err != nil {
			return nil, err
		}
		items = append(items, item)
	}
	return items, rows.Err()
}

func (s *Store) Trash(p string) (TrashItem, error) { return s.TrashWithID(p, uuid()) }

// TrashWithID accepts an optional caller's stable request UUID. Every namespace
// change, receipt and reference is committed together under SQLite FULL.
func (s *Store) TrashWithID(p, id string) (TrashItem, error) {
	if id == "" {
		id = uuid()
	}
	id = strings.ToLower(id)
	if !validTrashID(id) {
		return TrashItem{}, syscall.EINVAL
	}
	if err := s.editable(); err != nil {
		return TrashItem{}, err
	}
	p, err := clean(p)
	if err != nil {
		return TrashItem{}, err
	}
	if p == "" || p == trashDirectory || strings.HasPrefix(p, trashDirectory+"/") {
		return TrashItem{}, syscall.EPERM
	}
	s.mu.Lock()
	prior, priorErr := scanTrash(s.db.QueryRow(`SELECT `+trashColumns+` FROM trash WHERE id=?`, id))
	s.mu.Unlock()
	if priorErr == nil {
		if prior.OriginalPath != p {
			return TrashItem{}, syscall.EINVAL
		}
		return prior, nil
	}
	if priorErr != sql.ErrNoRows {
		return TrashItem{}, priorErr
	}
	if err = s.ensurePath(p); err != nil {
		return TrashItem{}, err
	}
	// Refresh root before first ownership claim. Existing remote data is never
	// adopted, even if it happens to have the same internal directory name.
	s.mu.Lock()
	var owner int64
	ownerErr := s.db.QueryRow(`SELECT node FROM trash_root WHERE singleton=1`).Scan(&owner)
	s.mu.Unlock()
	if ownerErr != nil && ownerErr != sql.ErrNoRows {
		return TrashItem{}, ownerErr
	}
	if ownerErr == sql.ErrNoRows && s.online.Load() {
		if err = s.refreshDirectory(""); err != nil {
			return TrashItem{}, err
		}
	}
	if ownerErr == sql.ErrNoRows && !s.online.Load() {
		// Root must already be enumerated; absence is a known cached baseline.
		s.mu.Lock()
		root, rootErr := s.lookup("")
		s.mu.Unlock()
		if rootErr != nil {
			return TrashItem{}, rootErr
		}
		if !root.Enumerated {
			return TrashItem{}, ErrNeedsNetwork
		}
	}
	// Temporary references stop trimming during downloads. User pins are neither
	// inserted nor removed. Persistent references replace these at commit.
	held := map[int64]bool{}
	defer func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		for node := range held {
			s.releaseTrashReference(node)
		}
	}()
	node, err := s.prepareTrash(p, held)
	if err != nil {
		return TrashItem{}, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	prior, priorErr = scanTrash(s.db.QueryRow(`SELECT `+trashColumns+` FROM trash WHERE id=?`, id))
	if priorErr == nil {
		if prior.OriginalPath != p {
			return TrashItem{}, syscall.EINVAL
		}
		return prior, nil
	}
	if priorErr != sql.ErrNoRows {
		return TrashItem{}, priorErr
	}
	current, err := s.lookup(p)
	if err != nil {
		return TrashItem{}, err
	}
	if current.ID != node.ID {
		return TrashItem{}, syscall.EBUSY
	}
	members, err := s.descendants(node.ID)
	if err != nil {
		return TrashItem{}, err
	}
	var size int64
	for _, member := range members {
		if !held[member.ID] || member.Dir && !member.Enumerated || !member.Dir && !member.Complete {
			return TrashItem{}, ErrNeedsNetwork
		}
		if s.inuse[member.ID] > 1 {
			return TrashItem{}, syscall.EBUSY
		}
		if !member.Dir {
			size += member.Size
		}
	}
	item := TrashItem{ID: id, OriginalPath: p, TrashedPath: path.Join(trashDirectory, id, path.Base(p)),
		DeletedAt: time.Now().UTC().Format(time.RFC3339Nano), Size: size, IsDirectory: node.Dir, State: "trashed"}
	tx, err := s.db.Begin()
	if err != nil {
		return TrashItem{}, err
	}
	defer tx.Rollback()
	root, err := s.ownTrashRootTx(tx)
	if err != nil {
		return TrashItem{}, err
	}
	envelope, err := s.createTrashDirectoryTx(tx, root.ID, id, path.Join(trashDirectory, id))
	if err != nil {
		return TrashItem{}, err
	}
	if err = s.renameTx(tx, p, item.TrashedPath, true); err != nil {
		return TrashItem{}, err
	}
	if err = tx.QueryRow(`SELECT id FROM ops WHERE node=? AND state='queued' ORDER BY rowid DESC LIMIT 1`, node.ID).Scan(&item.OperationID); err != nil {
		return TrashItem{}, err
	}
	_, err = tx.Exec(`INSERT INTO trash(id,node,original_path,trashed_path,deleted_at,size,is_directory,state,operation_id) VALUES(?,?,?,?,?,?,?,'trashed',?)`,
		item.ID, node.ID, item.OriginalPath, item.TrashedPath, item.DeletedAt, item.Size, item.IsDirectory, item.OperationID)
	if err != nil {
		return TrashItem{}, err
	}
	protected := []int64{root.ID, envelope.ID}
	for _, member := range members {
		protected = append(protected, member.ID)
	}
	for _, nodeID := range protected {
		if _, err = tx.Exec(`INSERT INTO trash_members(trash_id,node) VALUES(?,?)`, item.ID, nodeID); err != nil {
			return TrashItem{}, err
		}
	}
	s.hit("before-trash-commit")
	if err = tx.Commit(); err != nil {
		return TrashItem{}, err
	}
	for _, nodeID := range protected {
		s.inuse[nodeID]++
	}
	s.noteForegroundCommit(time.Now())
	s.hit("after-trash-commit")
	s.signal()
	return item, nil
}

func (s *Store) prepareTrash(p string, held map[int64]bool) (*Node, error) {
	s.mu.Lock()
	node, err := s.lookup(p)
	if err == nil && !held[node.ID] {
		held[node.ID] = true
		s.inuse[node.ID]++
	}
	s.mu.Unlock()
	if err != nil {
		return nil, err
	}
	if node.Dir {
		// An enumerated directory can have remote additions since the last
		// refresh. Online preparation must fetch its current children before
		// acknowledging that the complete subtree is available offline.
		refresh := node.Base.Exists
		s.mu.Lock()
		for ancestor := p; refresh && ancestor != "." && ancestor != ""; ancestor = path.Dir(ancestor) {
			var count int
			err = s.db.QueryRow(`SELECT count(*) FROM ops WHERE kind='move' AND dest=? AND state NOT IN ('done','cancelled','resolved')`, ancestor).Scan(&count)
			if err != nil || count > 0 {
				refresh = false
			}
		}
		s.mu.Unlock()
		if err != nil {
			return nil, err
		}
		// A local mkdir or pending rename has no current remote path to list.
		// Its known children are still checked and downloaded below; unknown
		// content cannot be acknowledged until that rename has synchronized.
		if s.online.Load() && refresh {
			if err = s.refreshDirectory(p); err != nil {
				return nil, err
			}
		}
		entries, err := s.ReadDir(p)
		if err != nil {
			return nil, err
		}
		for _, entry := range entries {
			if _, err = s.prepareTrash(path.Join(p, entry.Name()), held); err != nil {
				return nil, err
			}
		}
	} else if err = s.ensureRange(node.ID, 0, node.Size); err != nil {
		return nil, err
	}
	return node, nil
}

func (s *Store) Restore(id string) (TrashItem, error) {
	if err := s.editable(); err != nil {
		return TrashItem{}, err
	}
	id = strings.ToLower(id)
	if !validTrashID(id) {
		return TrashItem{}, syscall.EINVAL
	}
	s.mu.Lock()
	item, err := scanTrash(s.db.QueryRow(`SELECT `+trashColumns+` FROM trash WHERE id=?`, id))
	s.mu.Unlock()
	if err == sql.ErrNoRows {
		return TrashItem{}, os.ErrNotExist
	}
	if err != nil || item.State == "restored" {
		return item, err
	}
	if err = s.ensurePath(item.OriginalPath); err != nil {
		return TrashItem{}, err
	}
	// Once the outbound move is settled, refresh the original parent online
	// so a newly created remote namesake is refused before acknowledging a
	// restore. A pending source move still legitimately occupies that remote
	// name; refreshing it here would recreate our own soon-to-be-moved object.
	if s.online.Load() {
		s.mu.Lock()
		var pending int
		err = s.db.QueryRow(`SELECT count(*) FROM ops WHERE id=? AND state NOT IN ('done','cancelled','resolved')`, item.OperationID).Scan(&pending)
		s.mu.Unlock()
		if err != nil {
			return TrashItem{}, err
		}
		if pending == 0 {
			parent := path.Dir(item.OriginalPath)
			if parent == "." {
				parent = ""
			}
			if err = s.refreshDirectory(parent); err != nil {
				return TrashItem{}, err
			}
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	item, err = scanTrash(s.db.QueryRow(`SELECT `+trashColumns+` FROM trash WHERE id=?`, id))
	if err != nil || item.State == "restored" {
		return item, err
	}
	node, err := s.lookup(item.TrashedPath)
	if err != nil {
		return TrashItem{}, err
	}
	var recordedNode int64
	if err = s.db.QueryRow(`SELECT node FROM trash WHERE id=?`, id).Scan(&recordedNode); err != nil {
		return TrashItem{}, err
	}
	if node.ID != recordedNode {
		return TrashItem{}, syscall.ESTALE
	}
	members, err := s.trashReferenceIDs(id)
	if err != nil {
		return TrashItem{}, err
	}
	tx, err := s.db.Begin()
	if err != nil {
		return TrashItem{}, err
	}
	defer tx.Rollback()
	if err = s.renameTx(tx, item.TrashedPath, item.OriginalPath, true); err != nil {
		return TrashItem{}, err
	}
	if err = tx.QueryRow(`SELECT id FROM ops WHERE node=? AND state='queued' ORDER BY rowid DESC LIMIT 1`, node.ID).Scan(&item.RestoreOperationID); err != nil {
		return TrashItem{}, err
	}
	item.State = "restored"
	item.RestoredAt = time.Now().UTC().Format(time.RFC3339Nano)
	if _, err = tx.Exec(`UPDATE trash SET state='restored',restored_at=?,restore_operation_id=? WHERE id=?`, item.RestoredAt, item.RestoreOperationID, id); err != nil {
		return TrashItem{}, err
	}
	s.hit("before-restore-commit")
	if err = tx.Commit(); err != nil {
		return TrashItem{}, err
	}
	for _, nodeID := range members {
		s.releaseTrashReference(nodeID)
	}
	s.noteForegroundCommit(time.Now())
	s.hit("after-restore-commit")
	s.signal()
	return item, nil
}

func (s *Store) lookupTx(tx *sql.Tx, p string) (*Node, error) {
	node, err := scanNode(tx.QueryRow(`SELECT ` + nodeCols + ` FROM nodes WHERE id=1 AND deleted=0`))
	if err != nil {
		return nil, err
	}
	for _, part := range strings.Split(p, "/") {
		if part == "" {
			continue
		}
		node, err = scanNode(tx.QueryRow(`SELECT `+nodeCols+` FROM nodes WHERE parent=? AND name=? AND deleted=0`, node.ID, part))
		if err == sql.ErrNoRows {
			return nil, os.ErrNotExist
		}
		if err != nil {
			return nil, err
		}
	}
	return node, nil
}

func (s *Store) createTrashDirectoryTx(tx *sql.Tx, parent int64, name, p string) (*Node, error) {
	node := &Node{Parent: parent, Name: name, Dir: true, Mtime: time.Now().UnixNano(), Complete: true, Enumerated: true}
	result, err := tx.Exec(`INSERT INTO nodes(parent,name,dir,mtime,complete,enumerated) VALUES(?,?,1,?,1,1)`, parent, name, node.Mtime)
	if err != nil {
		return nil, err
	}
	if node.ID, err = result.LastInsertId(); err != nil {
		return nil, err
	}
	if err = s.enqueue(tx, node, "mkdir", p, "", remote.Version{}, 0); err != nil {
		return nil, err
	}
	if _, err = tx.Exec(`UPDATE nodes SET mtime=? WHERE id=?`, node.Mtime, parent); err != nil {
		return nil, err
	}
	return node, nil
}

func (s *Store) ownTrashRootTx(tx *sql.Tx) (*Node, error) {
	var owner int64
	err := tx.QueryRow(`SELECT node FROM trash_root WHERE singleton=1`).Scan(&owner)
	if err != nil && err != sql.ErrNoRows {
		return nil, err
	}
	node, lookupErr := s.lookupTx(tx, trashDirectory)
	if err == nil {
		if lookupErr != nil || node.ID != owner || !node.Dir {
			return nil, syscall.ESTALE
		}
		return node, nil
	}
	if lookupErr == nil {
		return nil, syscall.EEXIST
	}
	if !errors.Is(lookupErr, os.ErrNotExist) {
		return nil, lookupErr
	}
	node, err = s.createTrashDirectoryTx(tx, 1, trashDirectory, trashDirectory)
	if err != nil {
		return nil, err
	}
	_, err = tx.Exec(`INSERT INTO trash_root(singleton,node) VALUES(1,?)`, node.ID)
	return node, err
}

// inuse is already checked by trim, explicit eviction and refresh. References
// here are independent of opened file counts and user pin membership.
func (s *Store) releaseTrashReference(id int64) {
	s.inuse[id]--
	if s.inuse[id] <= 0 {
		delete(s.inuse, id)
	}
}

func (s *Store) trashReferences(ctx context.Context) (map[int64]int, error) {
	rows, err := s.db.QueryContext(ctx, `SELECT m.node,count(*) FROM trash_members m JOIN trash t ON t.id=m.trash_id WHERE t.state='trashed' GROUP BY m.node`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	references := make(map[int64]int)
	for rows.Next() {
		var node int64
		var count int
		if err = rows.Scan(&node, &count); err != nil {
			return nil, err
		}
		references[node] = count
	}
	return references, rows.Err()
}

func (s *Store) trashReferenceIDs(id string) ([]int64, error) {
	rows, err := s.db.Query(`SELECT node FROM trash_members WHERE trash_id=?`, id)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var ids []int64
	for rows.Next() {
		var node int64
		if err = rows.Scan(&node); err != nil {
			return nil, err
		}
		ids = append(ids, node)
	}
	return ids, rows.Err()
}
func (s *Store) guardTrashMutationLocked(p string) error {
	if p != trashDirectory && !strings.HasPrefix(p, trashDirectory+"/") {
		return nil
	}
	var owner int64
	err := s.db.QueryRow(`SELECT node FROM trash_root WHERE singleton=1`).Scan(&owner)
	if err == sql.ErrNoRows {
		return nil
	}
	if err != nil {
		return err
	}
	return syscall.EPERM
}

// Ordinary Rename has source dependencies; a move into a newly created trash
// envelope must also wait for destination ancestors to exist remotely.
func (s *Store) addMoveDestinationDependencies(tx *sql.Tx, node int64, dest string) error {
	var id, encoded string
	err := tx.QueryRow(`SELECT id,depends FROM ops WHERE node=? AND state='queued' ORDER BY rowid DESC LIMIT 1`, node).Scan(&id, &encoded)
	if err != nil {
		return err
	}
	var deps []string
	if err = json.Unmarshal([]byte(encoded), &deps); err != nil {
		return err
	}
	seen := map[string]bool{}
	for _, dep := range deps {
		seen[dep] = true
	}
	for ancestor := path.Dir(dest); ancestor != "." && ancestor != "" && ancestor != "/"; ancestor = path.Dir(ancestor) {
		rows, err := tx.Query(`SELECT id FROM ops WHERE id<>? AND state NOT IN ('done','cancelled','resolved') AND ((kind='mkdir' AND path=?) OR (kind='move' AND dest=?))`, id, ancestor, ancestor)
		if err != nil {
			return err
		}
		for rows.Next() {
			var dep string
			if err = rows.Scan(&dep); err != nil {
				rows.Close()
				return err
			}
			if !seen[dep] {
				seen[dep] = true
				deps = append(deps, dep)
			}
		}
		err = rows.Err()
		rows.Close()
		if err != nil {
			return err
		}
	}
	_, err = tx.Exec(`UPDATE ops SET depends=? WHERE id=?`, encode(deps), id)
	return err
}
