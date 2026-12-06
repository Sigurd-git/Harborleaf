package store

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"strings"
	"syscall"
	"time"
	"unicode"
	"unicode/utf8"

	"golang.org/x/text/encoding"
	"golang.org/x/text/transform"
)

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
	if !utf8.ValidString(merge.Text) || strings.IndexByte(merge.Text, 0) >= 0 || strings.TrimSpace(merge.Text) == "" {
		return syscall.EINVAL
	}
	return s.applyTextMerge(s.ctx, operationID, merge.ServerSHA256, merge.LocalSHA256, strings.NewReader(merge.Text), int64(len(merge.Text)))
}

// ApplyTextMergeReader accepts a raw UTF-8 draft without retaining its entire body
// in memory. Receive and validate it before locking the journal for the commit.
func (s *Store) ApplyTextMergeReader(ctx context.Context, id, serverHash, localHash string, body io.Reader) error {
	if !validMergeID(id, serverHash, localHash) {
		return syscall.EINVAL
	}
	if err := s.editable(); err != nil {
		return err
	}
	f, err := s.newReviewSnapshot()
	if err != nil {
		return err
	}
	defer closeSnapshot(f)
	input := transform.NewReader(sharedContextReader{ctx, body}, encoding.UTF8Validator)
	buf := make([]byte, 256<<10)
	var size int64
	for {
		n, err := input.Read(buf)
		if bytes.IndexByte(buf[:n], 0) >= 0 || errors.Is(err, encoding.ErrInvalidUTF8) {
			return syscall.EINVAL
		}
		if n > 0 {
			if _, writeErr := f.Write(buf[:n]); writeErr != nil {
				return writeErr
			}
			size += int64(n)
		}
		if err == io.EOF {
			break
		}
		if err != nil {
			return err
		}
	}
	if _, err = f.Seek(0, io.SeekStart); err != nil {
		return err
	}
	// A whitespace codepoint may straddle network or disk chunk boundaries.
	runes := bufio.NewReader(sharedContextReader{ctx, f})
	for {
		r, _, err := runes.ReadRune()
		if err == io.EOF {
			return syscall.EINVAL
		}
		if err != nil {
			return err
		}
		if !unicode.IsSpace(r) {
			break
		}
	}
	if _, err = f.Seek(0, io.SeekStart); err != nil {
		return err
	}
	return s.applyTextMerge(ctx, id, serverHash, localHash, f, size)
}

func validMergeID(id, serverHash, localHash string) bool {
	if len(id) < 12 || len(serverHash) != 64 || len(localHash) != 64 {
		return false
	}
	_, serverErr := hex.DecodeString(serverHash)
	_, localErr := hex.DecodeString(localHash)
	return serverErr == nil && localErr == nil
}

func (s *Store) applyTextMerge(ctx context.Context, operationID, serverHash, localHash string, text io.Reader, size int64) error {
	if !validMergeID(operationID, serverHash, localHash) {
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
	if err := s.checkMergeText(ctx, original, serverHash); err != nil {
		return err
	}
	if err := s.checkMergeText(ctx, local, localHash); err != nil {
		return err
	}
	_, free, err := s.Usage()
	if err != nil {
		return err
	}
	if free < uint64(size)+(8<<20) {
		return syscall.ENOSPC
	}
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if original.Generation == 0 {
		original.Base.Hash = serverHash
	}
	original.Generation++
	original.Size = size
	original.Mtime = time.Now().UnixNano()
	if err = journalReader(tx, original.ID, original.Generation, sharedContextReader{ctx, text}, size); err != nil {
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

func (s *Store) checkMergeText(ctx context.Context, node *Node, expected string) error {
	if node.Dir || !node.Complete || node.Size < 0 {
		return ErrConflictChanged
	}
	h := sha256.New()
	buf := make([]byte, 256<<10)
	for off := int64(0); off < node.Size; {
		if err := ctx.Err(); err != nil {
			return err
		}
		part := buf[:min(int64(len(buf)), node.Size-off)]
		if err := s.readLocalLocked(node, part, off); err != nil {
			return err
		}
		h.Write(part)
		off += int64(len(part))
	}
	if hex.EncodeToString(h.Sum(nil)) != expected {
		return ErrConflictChanged
	}
	return nil
}
