package store

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"
)

const mergeInputLimit = 48 << 10

var ErrConflictChanged = errors.New("conflict versions changed")

type TextMerge struct {
	ServerSHA256 string `json:"serverSHA256"`
	LocalSHA256  string `json:"localSHA256"`
	Text         string `json:"text"`
}

// ApplyTextMerge verifies the two reviewed versions and journals the edit and
// resolution in one transaction. The upload retains the original remote
// baseline, so subsequent changes on the server still produce a conflict.
func (s *Store) ApplyTextMerge(operationID string, merge TextMerge) error {
	if len(operationID) < 12 || len(merge.ServerSHA256) != 64 || len(merge.LocalSHA256) != 64 ||
		len(merge.Text) > 2*mergeInputLimit+4096 || !utf8.ValidString(merge.Text) ||
		strings.ContainsRune(merge.Text, 0) || strings.TrimSpace(merge.Text) == "" {
		return syscall.EINVAL
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.editable(); err != nil {
		return err
	}
	o, err := scanOp(s.db.QueryRow(`SELECT `+opCols+` FROM ops WHERE id=? AND state='conflict'`, operationID))
	if err != nil {
		return err
	}
	target := o.Path
	switch o.Kind {
	case "upload":
	case "move":
		target = o.Dest
	default:
		return syscall.EINVAL
	}
	original, err := s.lookup(target)
	if err != nil {
		return err
	}
	local, err := s.lookup(conflictName(target, operationID))
	if err != nil {
		return err
	}
	if original.ID != o.Node || !original.Base.Exists || !local.Conflict {
		return ErrConflictChanged
	}
	if err := s.checkMergeText(original, merge.ServerSHA256); err != nil {
		return err
	}
	if err := s.checkMergeText(local, merge.LocalSHA256); err != nil {
		return err
	}
	_, free, err := s.Usage()
	if err != nil {
		return err
	}
	if free < uint64(len(merge.Text))+(8<<20) {
		return syscall.ENOSPC
	}
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	original.Generation++
	original.Size = int64(len(merge.Text))
	original.Mtime = time.Now().UnixNano()
	if _, err = tx.Exec(`INSERT INTO chunks(node,generation,offset,length) VALUES(?,?,-1,0)`, original.ID, original.Generation); err != nil {
		return err
	}
	if _, err = tx.Exec(`INSERT INTO chunks(node,generation,offset,length,data) VALUES(?,?,0,?,?)`, original.ID, original.Generation, original.Size, []byte(merge.Text)); err != nil {
		return err
	}
	if _, err = tx.Exec(`UPDATE nodes SET generation=?,size=?,mtime=?,complete=1 WHERE id=?`, original.Generation, original.Size, original.Mtime, original.ID); err != nil {
		return err
	}
	if _, err = tx.Exec(`UPDATE ops SET state='resolved' WHERE id=?`, operationID); err != nil {
		return err
	}
	if err = s.enqueue(tx, original, "upload", target, "", original.Base, 0); err != nil {
		return err
	}
	if err = tx.Commit(); err != nil {
		return err
	}
	s.signal()
	return nil
}

func (s *Store) checkMergeText(node *Node, expected string) error {
	if node.Dir || !node.Complete || node.Size < 0 || node.Size > mergeInputLimit {
		return ErrConflictChanged
	}
	text := make([]byte, node.Size)
	if err := s.readLocalLocked(node, text, 0); err != nil {
		return err
	}
	hash := sha256.Sum256(text)
	if hex.EncodeToString(hash[:]) != expected {
		return ErrConflictChanged
	}
	return nil
}
