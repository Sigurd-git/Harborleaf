package store

import (
	"database/sql"
	"errors"
	"os"
	"strings"
	"sync"
)

// A broadcast generation lets every local subscriber observe a change. It is
// advisory: consumers read committed state under Store.mu after waking.
type statusNotifier struct {
	mu      sync.Mutex
	changed chan struct{}
}

func newStatusNotifier() *statusNotifier { return &statusNotifier{} }
func (n *statusNotifier) publish() {
	n.mu.Lock()
	if n.changed != nil {
		close(n.changed)
		n.changed = nil
	}
	n.mu.Unlock()
}
func (s *Store) StatusEvents() <-chan struct{} {
	s.statusEvents.mu.Lock()
	defer s.statusEvents.mu.Unlock()
	if s.statusEvents.changed == nil {
		s.statusEvents.changed = make(chan struct{})
	}
	return s.statusEvents.changed
}

// WatchedStatus only inspects selected nodes and their availability dependencies.
// It avoids decoding all transfers, enumerating the namespace or statting the
// disk cache for each file-manager watcher. It never contacts the remote.
func (s *Store) WatchedStatus(paths []string) (Status, error) {
	if len(paths) > 256 {
		return Status{}, errors.New("too many watched paths")
	}
	for _, p := range paths {
		if value, err := clean(p); err != nil || p != value || strings.ContainsAny(p, "\x00\r\n") {
			return Status{}, errors.New("invalid watched path")
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	status := Status{Version: 2, PID: os.Getpid(), VolumeID: s.opts.Volume,
		Online: s.online.Load(), Paused: s.paused.Load(), Initialized: s.initialized.Load(),
		IdentityBlocked: s.blocked.Load(), OutOfSpace: s.space.Load(), Badges: map[string]string{}}
	if status.IdentityBlocked {
		status.Online = false
	}
	rows, err := s.db.Query(`SELECT state,error<>'',count(*) FROM ops WHERE state NOT IN ('done','cancelled','resolved') GROUP BY state,error<>''`)
	if err != nil {
		return status, err
	}
	for rows.Next() {
		var state string
		var failed bool
		var count int
		if err = rows.Scan(&state, &failed, &count); err != nil {
			break
		}
		switch state {
		case "conflict":
			status.Conflicts += count
		case "uploading":
			status.Uploading += count
		default:
			status.Queued += count
			if failed {
				status.Errors += count
			}
		}
	}
	if err == nil {
		err = rows.Err()
	}
	rows.Close()
	if err != nil {
		return status, err
	}
	pins := map[int64]bool{}
	ready := map[int64]bool{}
	var pinned func(*Node) (bool, error)
	pinned = func(n *Node) (bool, error) {
		if n == nil || n.ID == 0 {
			return false, nil
		}
		if value, ok := pins[n.ID]; ok {
			return value, nil
		}
		var rule pinRule
		if err := s.db.QueryRow(nodePinRuleSQL, n.ID, n.ID).Scan(&rule); err != nil {
			return false, err
		}
		own := rule == keepPin
		if rule == inheritPin && n.Parent != 0 {
			parent, err := s.nodeByID(n.Parent)
			if err != nil {
				return false, err
			}
			own, err = pinned(parent)
			if err != nil {
				return false, err
			}
		}
		pins[n.ID] = own
		return own, nil
	}
	for _, p := range paths {
		n, err := s.lookup(p)
		if errors.Is(err, os.ErrNotExist) || errors.Is(err, sql.ErrNoRows) {
			continue
		}
		if err != nil {
			return status, err
		}
		pin, err := pinned(n)
		if err != nil {
			return status, err
		}
		badge := "online"
		if pin && !s.ignoreFinderFile(n.Name, n.Dir) {
			available, ok := ready[n.ID]
			if !ok {
				available = n.Complete
				if n.Dir {
					var missing bool
					err = s.db.QueryRow(`WITH RECURSIVE tree(id,dir,complete,enumerated) AS (
						SELECT id,dir,complete,enumerated FROM nodes WHERE id=? AND deleted=0
						UNION ALL
						SELECT n.id,n.dir,n.complete,n.enumerated FROM nodes n JOIN tree t ON n.parent=t.id
						WHERE n.deleted=0 AND (?=0 OR n.dir=1 OR n.name<>'.DS_Store') AND NOT EXISTS(SELECT 1 FROM pin_exclusions WHERE node=n.id)
					) SELECT EXISTS(SELECT 1 FROM tree WHERE (dir=1 AND enumerated=0) OR (dir=0 AND complete=0))`, n.ID, s.opts.IgnoreFinderMetadata).Scan(&missing)
					if err != nil {
						return status, err
					}
					available = !missing
				}
				ready[n.ID] = available
			}
			badge = "downloading"
			if available {
				badge = "ready"
			}
		}
		var pending, conflicted, failed bool
		if err = s.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM ops WHERE node=? AND state NOT IN ('done','cancelled','resolved')),EXISTS(SELECT 1 FROM ops WHERE node=? AND state='conflict'),EXISTS(SELECT 1 FROM ops WHERE node=? AND `+needsAttentionSQL+`)`, n.ID, n.ID, n.ID).Scan(&pending, &conflicted, &failed); err != nil {
			return status, err
		}
		if pending {
			badge = "pending"
		}
		if failed {
			badge = "error"
		}
		if n.Conflict || conflicted {
			badge = "conflict"
		}
		if !strings.ContainsAny(p, "\x00\r\n") {
			status.Badges[p] = badge
		}
	}
	return status, nil
}
