package store

import (
	"database/sql"
	"errors"
	"os"
)

type evictionBlock string

func (reason evictionBlock) Error() string { return string(reason) }

const (
	ErrEvictPinned         evictionBlock = "evict_pinned"
	ErrEvictPinnedChildren evictionBlock = "evict_pinned_children"
	ErrEvictPending        evictionBlock = "evict_pending"
	ErrEvictConflict       evictionBlock = "evict_conflict"
	ErrEvictInUse          evictionBlock = "evict_in_use"
	ErrEvictMixed          evictionBlock = "evict_protected"
)

type EvictionResult struct {
	Released      int   `json:"released"`
	ReleasedBytes int64 `json:"releasedBytes"`
	Pinned        int   `json:"pinned"`
	Pending       int   `json:"pending"`
	Conflicts     int   `json:"conflicts"`
	InUse         int   `json:"inUse"`
}

// Caller holds mu through the eligibility check and any subsequent eviction.
func (s *Store) checkEvictable(n *Node) error {
	if n.Conflict {
		return ErrEvictConflict
	}
	if _, downloading := s.downloads.Load(n.ID); s.inuse[n.ID] > 0 || downloading {
		return ErrEvictInUse
	}
	var state string
	err := s.db.QueryRow(`SELECT state FROM ops WHERE node=? AND state NOT IN ('done','cancelled','resolved') ORDER BY (state='conflict') DESC LIMIT 1`, n.ID).Scan(&state)
	switch {
	case err == nil && state == "conflict":
		return ErrEvictConflict
	case err == nil:
		return ErrEvictPending
	case !errors.Is(err, sql.ErrNoRows):
		return err
	}
	// A cancelled upload can still have journaled edits and depend on its
	// local base. Apply the same protection to LRU and path-based eviction.
	var journal bool
	if err := s.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM chunks WHERE node=?)`, n.ID).Scan(&journal); err != nil {
		return err
	}
	if journal || !n.Base.Exists {
		return ErrEvictPending
	}
	pinned, err := s.pinned(n.ID)
	if err == nil && pinned {
		return ErrEvictPinned
	}
	return err
}

func (s *Store) Evict(p string) error {
	_, err := s.EvictWithResult(p)
	return err
}

// A directory may contain both recoverable cached bytes and protected files.
// Every skipped file keeps its cache and offline rule. Retrying is idempotent.
func (s *Store) EvictWithResult(p string) (result EvictionResult, err error) {
	p, err = clean(p)
	if err != nil {
		return result, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	root, err := s.lookup(p)
	if err != nil {
		return result, err
	}
	if root.Dir {
		pinned, err := s.pinned(root.ID)
		if err != nil {
			return result, err
		}
		if pinned {
			return result, ErrEvictPinned
		}
	}
	nodes, err := s.descendants(root.ID)
	if err != nil {
		return result, err
	}
	for _, n := range nodes {
		if n.Dir {
			continue
		}
		switch err := s.checkEvictable(n); err {
		case ErrEvictPinned:
			result.Pinned++
			continue
		case ErrEvictPending:
			result.Pending++
			continue
		case ErrEvictConflict:
			result.Conflicts++
			continue
		case ErrEvictInUse:
			result.InUse++
			continue
		case nil:
		default:
			return result, err
		}
		info, err := os.Stat(s.content(n.ID))
		if errors.Is(err, os.ErrNotExist) && (!n.Complete || n.Size == 0) {
			continue
		}
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			return result, err
		}
		if err := s.evictNode(n); err != nil {
			return result, err
		}
		if info != nil {
			result.Released++
			result.ReleasedBytes += allocatedBytes(info, 0)
		}
	}
	if result.Released > 0 {
		return result, nil
	}
	skipped := result.Pinned + result.Pending + result.Conflicts + result.InUse
	switch {
	case skipped == 0:
		return result, nil
	case skipped == result.Pinned:
		if !root.Dir {
			return result, ErrEvictPinned
		}
		return result, ErrEvictPinnedChildren
	case skipped == result.Pending:
		return result, ErrEvictPending
	case skipped == result.Conflicts:
		return result, ErrEvictConflict
	case skipped == result.InUse:
		return result, ErrEvictInUse
	default:
		return result, ErrEvictMixed
	}
}
