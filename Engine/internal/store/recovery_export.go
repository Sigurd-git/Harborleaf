package store

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
)

type ExportResult struct {
	OK              bool   `json:"ok"`
	Directory       string `json:"directory"`
	CompleteFiles   int    `json:"completeFiles"`
	IncompleteFiles int    `json:"incompleteFiles"`
}

type recoveryOperation struct {
	ID    string `json:"id"`
	Kind  string `json:"kind"`
	Path  string `json:"path"`
	Dest  string `json:"dest,omitempty"`
	State string `json:"state"`
}

type byteInterval struct {
	Start int64 `json:"start"`
	End   int64 `json:"end"`
}

type recoveryPart struct {
	byteInterval
	Output string `json:"output"`
	SHA256 string `json:"sha256"`
}

type recoveryFile struct {
	Path     string         `json:"path"`
	Size     int64          `json:"size"`
	Complete bool           `json:"complete"`
	Unlinked bool           `json:"unlinked,omitempty"`
	Output   string         `json:"output,omitempty"`
	SHA256   string         `json:"sha256,omitempty"`
	Missing  []byteInterval `json:"missingRanges,omitempty"`
	Parts    []recoveryPart `json:"parts,omitempty"`
}

// ExportRecovery snapshots acknowledged local state. The export uses only
// local bytes, never a backend, and never writes the source database. Keeping
// mu for the snapshot prevents a rename/commit/eviction from mixing versions.
func (s *Store) ExportRecovery(ctx context.Context, destination string) (ExportResult, error) {
	var result ExportResult
	if !filepath.IsAbs(destination) {
		return result, syscall.EINVAL
	}
	parent, err := resolveLocalDestination(destination)
	if err != nil {
		return result, err
	}
	private, err := filepath.EvalSymlinks(s.opts.Path)
	if err != nil {
		return result, err
	}
	relative, relativeErr := filepath.Rel(private, parent)
	if relativeErr == nil && relative != ".." && !strings.HasPrefix(relative, ".."+string(os.PathSeparator)) {
		return result, syscall.EINVAL
	}
	root, err := os.OpenRoot(parent)
	if err != nil {
		return result, err
	}
	defer root.Close()
	parentFD, err := root.Open(".")
	if err != nil {
		return result, err
	}
	err = requireLocalDestination(parentFD)
	parentFD.Close()
	if err != nil {
		return result, err
	}
	name := "Harborleaf-Recovery-" + uuid()
	if err = root.Mkdir(name, 0700); err != nil {
		return result, err
	}
	defer func() {
		if !result.OK {
			_ = root.RemoveAll(name)
		}
	}()
	output, err := root.OpenRoot(name)
	if err != nil {
		return result, err
	}
	defer output.Close()

	s.mu.Lock()
	defer s.mu.Unlock()
	if err = ctx.Err(); err != nil {
		return result, err
	}
	manifest := struct {
		Version    int                 `json:"version"`
		Volume     string              `json:"volumeID"`
		Operations []recoveryOperation `json:"operations"`
		Files      []recoveryFile      `json:"files"`
	}{1, s.opts.Volume, []recoveryOperation{}, []recoveryFile{}}
	rows, err := s.db.QueryContext(ctx, `SELECT id,node,kind,path,dest,state FROM ops WHERE state NOT IN ('done','cancelled','resolved') ORDER BY rowid`)
	if err != nil {
		return result, err
	}
	lastPaths := map[int64]string{}
	for rows.Next() {
		var op recoveryOperation
		var node int64
		if err = rows.Scan(&op.ID, &node, &op.Kind, &op.Path, &op.Dest, &op.State); err != nil {
			break
		}
		lastPaths[node] = op.Path
		manifest.Operations = append(manifest.Operations, op)
	}
	err = errors.Join(err, rows.Err(), rows.Close())
	if err != nil {
		return result, err
	}
	var conflictCopies []int64
	for _, op := range manifest.Operations {
		if op.State != "conflict" || op.Kind == "delete" || len(op.ID) < 12 {
			continue
		}
		target := op.Path
		if op.Kind == "move" {
			target = op.Dest
		}
		if target == "" {
			continue
		}
		n, err := s.lookup(conflictName(target, op.ID))
		if err == nil && n.Conflict {
			conflictCopies = append(conflictCopies, n.ID)
		}
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			return result, err
		}
	}
	// A pending directory move can carry sparse descendants with no operation
	// of their own. Include those and all locally edited/unpublished conflict
	// files, including retained chunks on unlinked identities.
	rows, err = s.db.QueryContext(ctx, `WITH RECURSIVE selected(id) AS (
		SELECT node FROM ops WHERE kind IN ('upload','move') AND state NOT IN ('done','cancelled','resolved','conflict')
		UNION SELECT value FROM json_each(?) WHERE value IS NOT NULL
		UNION SELECT id FROM nodes WHERE conflict=1 AND deleted=0 AND json_extract(base,'$.exists') IS NOT 1
		UNION SELECT node FROM chunks
		UNION SELECT n.id FROM nodes n JOIN selected p ON n.parent=p.id WHERE n.deleted=0 AND n.id<>p.id)
		SELECT id FROM nodes WHERE id IN selected AND dir=0 ORDER BY id`, encode(conflictCopies))
	if err != nil {
		return result, err
	}
	var ids []int64
	for rows.Next() {
		var id int64
		if err = rows.Scan(&id); err != nil {
			break
		}
		ids = append(ids, id)
	}
	err = errors.Join(err, rows.Err(), rows.Close())
	if err != nil {
		return result, err
	}
	// A completed upload can rename its materialized base before committing
	// metadata under mu. Never wait on that inverse lock order. An in-flight
	// reader or writer can finish normally and the caller can retry the export.
	for _, id := range ids {
		guard := s.nodeLock(id)
		if !guard.TryLock() {
			return result, syscall.EBUSY
		}
		defer guard.Unlock()
	}
	buf := make([]byte, 256<<10)
	for _, id := range ids {
		if err = ctx.Err(); err != nil {
			return result, err
		}
		n, err := s.nodeByID(id)
		if err != nil {
			return result, err
		}
		p, err := s.pathOf(id)
		unlinked := errors.Is(err, os.ErrNotExist)
		if err != nil && !unlinked {
			return result, err
		}
		if unlinked {
			p = lastPaths[id]
		}
		safe := filepath.IsLocal(p) && filepath.Clean(p) == p && p != "."
		target := fmt.Sprintf("by-node/%d/content", id)
		if safe && !unlinked {
			target = filepath.Join("files", p)
		}
		entry := recoveryFile{Path: p, Size: n.Size, Unlinked: unlinked}
		spans, err := s.knownLocalRanges(n)
		if err != nil {
			return result, err
		}
		var end int64
		for _, span := range spans {
			if end < span.Start {
				entry.Missing = append(entry.Missing, byteInterval{end, span.Start})
			}
			end = span.End
		}
		if end < n.Size {
			entry.Missing = append(entry.Missing, byteInterval{end, n.Size})
		}
		entry.Complete = len(entry.Missing) == 0
		if entry.Complete {
			hash, err := s.exportInterval(ctx, output, target, n, byteInterval{0, n.Size}, buf)
			if errors.Is(err, os.ErrExist) || errors.Is(err, syscall.ENOTDIR) || errors.Is(err, syscall.ENAMETOOLONG) {
				target = fmt.Sprintf("by-node/%d/content", id)
				hash, err = s.exportInterval(ctx, output, target, n, byteInterval{0, n.Size}, buf)
			}
			if err != nil {
				return result, err
			}
			entry.Output, entry.SHA256 = target, hash
			result.CompleteFiles++
		} else {
			for _, span := range spans {
				piece := fmt.Sprintf("parts/%d/%d-%d.bin", id, span.Start, span.End)
				hash, err := s.exportInterval(ctx, output, piece, n, span, buf)
				if err != nil {
					return result, err
				}
				entry.Parts = append(entry.Parts, recoveryPart{span, piece, hash})
			}
			result.IncompleteFiles++
		}
		manifest.Files = append(manifest.Files, entry)
	}
	data, err := json.MarshalIndent(manifest, "", "  ")
	if err != nil {
		return result, err
	}
	if err = ctx.Err(); err != nil {
		return result, err
	}
	file, err := output.OpenFile("manifest.json", os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return result, err
	}
	_, err = file.Write(append(data, '\n'))
	err = errors.Join(err, file.Sync(), file.Close())
	if err != nil {
		return result, err
	}
	result.Directory = filepath.Join(parent, name)
	result.OK = true
	return result, nil
}

// Compute exact known intervals without filling an unverified hole. Truncation
// records establish zeros beyond their cutoff in subsequent extensions.
func (s *Store) knownLocalRanges(n *Node) ([]byteInterval, error) {
	if n.Size < 0 {
		return nil, syscall.EIO
	}
	var ranges []byteInterval
	add := func(lo, hi int64) {
		lo = max(0, lo)
		hi = min(n.Size, hi)
		if lo < hi {
			ranges = append(ranges, byteInterval{lo, hi})
		}
	}
	var baseSize int64
	info, err := os.Stat(s.content(n.ID))
	if err == nil {
		if !info.Mode().IsRegular() {
			return nil, syscall.EIO
		}
		baseSize = info.Size()
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	if n.Complete {
		add(0, baseSize)
		// Local creations and extensions have a defined zero-filled baseline.
		if n.Base.Exists {
			add(n.Base.Size, n.Size)
		} else {
			add(0, n.Size)
		}
	} else {
		rows, e := s.db.Query(`SELECT start,end FROM ranges WHERE node=?`, n.ID)
		if e != nil {
			return nil, e
		}
		for rows.Next() {
			var lo, hi int64
			if e = rows.Scan(&lo, &hi); e != nil {
				break
			}
			add(lo, min(hi, baseSize))
		}
		e = errors.Join(e, rows.Err(), rows.Close())
		if e != nil {
			return nil, e
		}
	}
	rows, err := s.db.Query(`SELECT offset,length,length(data) FROM chunks WHERE node=? AND generation<=?`, n.ID, n.Generation)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var off, length int64
		var actual *int64
		if err := rows.Scan(&off, &length, &actual); err != nil {
			return nil, err
		}
		if length < 0 || off < -1 {
			return nil, syscall.EIO
		}
		if off < 0 {
			add(length, n.Size)
		} else {
			if actual == nil || *actual != length || off > 1<<62 || length > 1<<62-off {
				return nil, syscall.EIO
			}
			add(off, off+length)
		}
	}
	if err = rows.Err(); err != nil {
		return nil, err
	}
	sort.Slice(ranges, func(i, j int) bool { return ranges[i].Start < ranges[j].Start })
	merged := ranges[:0]
	for _, span := range ranges {
		if len(merged) > 0 && span.Start <= merged[len(merged)-1].End {
			merged[len(merged)-1].End = max(merged[len(merged)-1].End, span.End)
		} else {
			merged = append(merged, span)
		}
	}
	return merged, nil
}

func (s *Store) exportInterval(ctx context.Context, root *os.Root, target string, n *Node, span byteInterval, buf []byte) (string, error) {
	if err := root.MkdirAll(filepath.Dir(target), 0700); err != nil {
		return "", err
	}
	f, err := root.OpenFile(target, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return "", err
	}
	hash := sha256.New()
	for pos := span.Start; pos < span.End; {
		if err = ctx.Err(); err != nil {
			break
		}
		block := buf[:min(int64(len(buf)), span.End-pos)]
		if err = s.readLocalLocked(n, block, pos); err != nil {
			break
		}
		if _, err = f.Write(block); err != nil {
			break
		}
		hash.Write(block)
		pos += int64(len(block))
	}
	if err == nil {
		err = f.Sync()
	}
	if err = errors.Join(err, f.Close()); err != nil {
		return "", err
	}
	return hex.EncodeToString(hash.Sum(nil)), nil
}
