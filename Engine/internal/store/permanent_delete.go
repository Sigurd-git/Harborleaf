package store

import (
	"context"
	"database/sql"
	"errors"
	"sort"
	"strings"
	"syscall"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

// DeleteReceipt acknowledges a durable local transaction, not remote completion.
// The receipt survives queue settlement and never authorizes a second deletion.
type DeleteReceipt struct {
	OperationID string `json:"operationID"`
	Path        string `json:"path"`
	IsDirectory bool   `json:"isDirectory"`
	AcceptedAt  string `json:"acceptedAt"`
}

func (s *Store) deleteReceiptLocked(id, p string) (DeleteReceipt, error) {
	var receipt DeleteReceipt
	err := s.db.QueryRow(`SELECT operation_id,path,is_directory,accepted_at FROM permanent_deletes WHERE operation_id=?`, id).Scan(&receipt.OperationID, &receipt.Path, &receipt.IsDirectory, &receipt.AcceptedAt)
	if err == nil && receipt.Path != p {
		return DeleteReceipt{}, syscall.EINVAL
	}
	return receipt, err
}

// DeleteWithID stages a subtree atomically. Online, capture a comparison
// hash for unopened small files without strong ETags. Offline, never invent
// a baseline at replay time.
func (s *Store) DeleteWithID(p, id string) (DeleteReceipt, error) {
	id = strings.ToLower(id)
	if !validTrashID(id) || strings.HasPrefix(p, "/") {
		return DeleteReceipt{}, syscall.EINVAL
	}
	var err error
	if p, err = clean(p); err != nil {
		return DeleteReceipt{}, err
	}
	if p == "" {
		return DeleteReceipt{}, syscall.EPERM
	}
	for _, part := range strings.Split(p, "/") {
		if part == trashDirectory || strings.HasPrefix(part, ".harborleaf-delete-") {
			return DeleteReceipt{}, syscall.EPERM
		}
	}
	if err = s.editable(); err != nil {
		return DeleteReceipt{}, err
	}
	s.mu.Lock()
	prior, err := s.deleteReceiptLocked(id, p)
	s.mu.Unlock()
	if !errors.Is(err, sql.ErrNoRows) {
		return prior, err
	}
	if err = s.ensurePath(p); err != nil {
		return DeleteReceipt{}, err
	}
	// Unknown directories may be enumerated online, but no namespace deletion
	// occurs until every directory is known and the same root identity remains.
	var rootID int64
	type identity struct {
		parent, generation int64
		name               string
		base               remote.Version
	}
	var before map[int64]identity
	var epoch uint64
	hashes := map[int64]string{}
	for {
		s.mu.Lock()
		prior, err = s.deleteReceiptLocked(id, p)
		if !errors.Is(err, sql.ErrNoRows) {
			s.mu.Unlock()
			return prior, err
		}
		root, lookupErr := s.lookup(p)
		if lookupErr != nil {
			s.mu.Unlock()
			return DeleteReceipt{}, lookupErr
		}
		if rootID != 0 && root.ID != rootID {
			s.mu.Unlock()
			return DeleteReceipt{}, syscall.EBUSY
		}
		rootID = root.ID
		members, memberErr := s.descendants(rootID)
		if memberErr != nil {
			s.mu.Unlock()
			return DeleteReceipt{}, memberErr
		}
		unknown := ""
		err = nil
		for _, member := range members {
			if member.Dir && !member.Enumerated {
				unknown, err = s.pathOf(member.ID)
				break
			}
		}
		if err != nil {
			s.mu.Unlock()
			return DeleteReceipt{}, err
		}
		if before != nil {
			if len(members) != len(before) || epoch != s.identityEpoch {
				s.mu.Unlock()
				return DeleteReceipt{}, syscall.EBUSY
			}
			for _, n := range members {
				old, ok := before[n.ID]
				if !ok || old != (identity{n.Parent, n.Generation, n.Name, n.Base}) {
					s.mu.Unlock()
					return DeleteReceipt{}, syscall.EBUSY
				}
				if hash := hashes[n.ID]; hash != "" {
					n.Base.Hash = hash
				}
			}
		} else if unknown == "" && s.online.Load() && s.backend != nil && !s.blocked.Load() {
			type candidate struct {
				id   int64
				path string
				base remote.Version
			}
			var candidates []candidate
			for _, n := range members {
				v := n.Base
				if !v.Exists || n.Dir || strong(v) || v.Hash != "" || v.Size < 0 || v.Size > 1<<20 {
					continue
				}
				path, err := s.pathOf(n.ID)
				if err != nil {
					s.mu.Unlock()
					return DeleteReceipt{}, err
				}
				candidates = append(candidates, candidate{n.ID, path, v})
			}
			if len(candidates) > 0 {
				before = make(map[int64]identity, len(members))
				for _, n := range members {
					before[n.ID] = identity{n.Parent, n.Generation, n.Name, n.Base}
				}
				b := s.backend
				epoch = s.identityEpoch
				s.mu.Unlock()
				ctx, cancel := context.WithTimeout(s.ctx, 25*time.Minute) // Allow the caller time to receive the durable receipt.
				defer cancel()
				for _, c := range candidates {
					v, err := observedVersion(ctx, b, c.path)
					if err == nil && sameVersion(c.base, v) {
						hashes[c.id] = v.Hash
						continue
					}
					if err != nil && !missingRemoteEntry(err) && !errors.Is(err, remote.ErrConflict) {
						return DeleteReceipt{}, err
					}
				}
				continue
			}
		}
		if unknown == "" {
			receipt, commitErr := s.deleteSubtreeLocked(p, id, root, members)
			s.mu.Unlock()
			return receipt, commitErr
		}
		s.mu.Unlock()
		if !s.online.Load() {
			return DeleteReceipt{}, ErrNeedsNetwork
		}
		if err = s.refreshDirectory(unknown); err != nil {
			return DeleteReceipt{}, err
		}
	}
}

func (s *Store) deleteSubtreeLocked(p, id string, root *Node, members []*Node) (DeleteReceipt, error) {
	if err := s.editable(); err != nil {
		return DeleteReceipt{}, err
	}
	paths := make(map[int64]string, len(members))
	for _, member := range members {
		if member.Name == trashDirectory || strings.HasPrefix(member.Name, ".harborleaf-delete-") {
			return DeleteReceipt{}, syscall.EPERM
		}
		if s.inuse[member.ID] > 0 || member.Conflict {
			return DeleteReceipt{}, syscall.EBUSY
		}
		memberPath, err := s.pathOf(member.ID)
		if err != nil {
			return DeleteReceipt{}, err
		}
		paths[member.ID] = memberPath
	}
	// An active ancestor move or uncertain mutation also owns this namespace.
	rows, err := s.db.Query(`SELECT id,path,dest,state,kind FROM ops WHERE state NOT IN ('done','cancelled','resolved')`)
	if err != nil {
		return DeleteReceipt{}, err
	}
	busy := false
	for rows.Next() {
		var operationID, source, dest, state, kind string
		if err = rows.Scan(&operationID, &source, &dest, &state, &kind); err != nil {
			break
		}
		if (s.active[operationID] || kind == "move" || state == "uploading" || state == "verify" || state == "conflict") && (overlappingPath(p, source) || overlappingPath(p, dest)) {
			busy = true
		}
	}
	if err == nil {
		err = rows.Err()
	}
	rows.Close()
	if err != nil {
		return DeleteReceipt{}, err
	}
	if busy {
		return DeleteReceipt{}, syscall.EBUSY
	}
	// Bottom-up enqueue makes each parent wait for all acknowledged children.
	sort.Slice(members, func(i, j int) bool {
		a, b := paths[members[i].ID], paths[members[j].ID]
		if da, db := strings.Count(a, "/"), strings.Count(b, "/"); da != db {
			return da > db
		}
		return a < b
	})
	receipt := DeleteReceipt{OperationID: id, Path: p, IsDirectory: root.Dir, AcceptedAt: time.Now().UTC().Format(time.RFC3339Nano)}
	tx, err := s.db.Begin()
	if err != nil {
		return DeleteReceipt{}, err
	}
	defer tx.Rollback()
	if _, err = tx.Exec(`INSERT INTO permanent_deletes(operation_id,path,node,is_directory,accepted_at) VALUES(?,?,?,?,?)`, id, p, root.ID, root.Dir, receipt.AcceptedAt); err != nil {
		return DeleteReceipt{}, err
	}
	for _, member := range members {
		if err = s.removeTx(tx, member, paths[member.ID]); err != nil {
			return DeleteReceipt{}, err
		}
		if _, err = tx.Exec(`INSERT INTO permanent_delete_ops(operation_id,sync_id) SELECT ?,id FROM ops WHERE node=? AND kind='delete' AND state='queued'`, id, member.ID); err != nil {
			return DeleteReceipt{}, err
		}
	}
	s.hit("before-permanent-delete-commit")
	if err = tx.Commit(); err != nil {
		return DeleteReceipt{}, err
	}
	s.noteForegroundCommit(time.Now())
	s.hit("after-permanent-delete-commit")
	s.signal()
	return receipt, nil
}

// removeTx is shared with ordinary NFS unlink/rmdir. The caller checks directory
// emptiness or stages every child in this same transaction before its parent.
func (s *Store) removeTx(tx *sql.Tx, n *Node, p string) error {
	var running int
	if err := tx.QueryRow(`SELECT count(*) FROM ops WHERE node=? AND state IN ('uploading','verify')`, n.ID).Scan(&running); err != nil {
		return err
	}
	if _, err := tx.Exec(`UPDATE ops SET state='cancelled' WHERE node=? AND kind IN ('upload','mkdir') AND state IN ('queued','retry')`, n.ID); err != nil {
		return err
	}
	if n.Base.Exists || running > 0 {
		if err := s.enqueue(tx, n, "delete", p, "", n.Base, 0); err != nil {
			return err
		}
	}
	if _, err := tx.Exec(`UPDATE nodes SET deleted=1 WHERE id=?`, n.ID); err != nil {
		return err
	}
	_, err := tx.Exec(`UPDATE nodes SET mtime=? WHERE id=?`, time.Now().UnixNano(), n.Parent)
	return err
}
