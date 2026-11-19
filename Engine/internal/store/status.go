package store

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync/atomic"
	"syscall"
	"time"

	sqlite3 "github.com/mattn/go-sqlite3"
)

type saveFailure struct {
	at         int64
	code, path string
}

func (s *Store) recordSaveFailure(id int64, err error) {
	if err == nil {
		return
	}
	var sqliteErr sqlite3.Error
	errors.As(err, &sqliteErr)
	code := ""
	switch {
	case errors.Is(err, syscall.ENOSPC), errors.Is(err, syscall.EDQUOT), sqliteErr.Code == sqlite3.ErrFull:
		code = "local_space"
	case errors.Is(err, syscall.EIO), sqliteErr.Code == sqlite3.ErrIoErr, sqliteErr.Code == sqlite3.ErrCorrupt, sqliteErr.Code == sqlite3.ErrReadonly:
		code = "local_io"
	default:
		return
	}
	s.mu.Lock()
	p, _ := s.pathOf(id)
	s.mu.Unlock()
	s.lastSaveFailure.Store(&saveFailure{time.Now().Unix(), code, p})
}

// Ordinary backoff and receipt verification are automatic. Repeated confirmed
// policy failures need intervention even though the scheduler still retries.
const needsAttentionSQL = `(state NOT IN ('queued','retry','verify','uploading','conflict','done','cancelled','resolved') OR
	(state IN ('retry','verify') AND tries>=2 AND reason_code IN ('authentication','permission_denied','host_trust','unsupported')))`

func (s *Store) Status() (Status, error) {
	s.mu.Lock()
	locked := true
	defer func() {
		if locked {
			s.mu.Unlock()
		}
	}()
	status := Status{Version: 2, PID: os.Getpid(), VolumeID: s.opts.Volume, Online: s.online.Load(), Paused: s.paused.Load(), Initialized: s.initialized.Load(), IdentityBlocked: s.blocked.Load(), OutOfSpace: s.space.Load(), LastError: s.lastError, Badges: map[string]string{}, Cached: map[string]bool{}, Transfers: []Operation{}, BytesTransferred: s.transferred.Load()}
	if status.IdentityBlocked {
		status.Online = false
		if !strings.HasPrefix(status.LastError, ErrIdentity.Error()) {
			status.LastError = ErrIdentity.Error()
		}
	}
	if s.backend != nil {
		status.ConditionalWrites = s.backend.Conditional()
	}
	status.SyncConcurrency = s.syncLimit(time.Now())
	status.SyncStages = s.syncMetricsLocked()
	now := time.Now()
	if !s.lastSample.IsZero() {
		status.Speed = float64(status.BytesTransferred-s.lastSampleBytes) / now.Sub(s.lastSample).Seconds()
	}
	s.lastSample = now
	s.lastSampleBytes = status.BytesTransferred
	// Count every task, but do not decode every durable baseline while holding
	// the foreground I/O mutex. Only the visible transfer page needs that data.
	rows, e := s.db.Query(`SELECT node,state,error<>'',available,` + needsAttentionSQL + ` FROM ops WHERE state NOT IN ('done','cancelled','resolved')`)
	if e != nil {
		return status, e
	}
	dirty := map[int64]bool{}
	failedNodes := map[int64]bool{}
	conflicts := map[int64]bool{}
	for rows.Next() {
		var node int64
		var state string
		var failed, attention bool
		var available int64
		if e := rows.Scan(&node, &state, &failed, &available, &attention); e != nil {
			rows.Close()
			return status, e
		}
		dirty[node] = true
		switch state {
		case "conflict":
			status.Conflicts++
			conflicts[node] = true
		case "uploading":
			status.Uploading++
		default:
			status.Queued++
			if failed {
				status.Errors++
			}
			switch {
			case attention:
				status.NeedsAttention++
				failedNodes[node] = true
			case state == "retry":
				status.Retrying++
			case state == "verify":
				status.Verifying++
			}
			if (state == "retry" || state == "verify") && available > now.UnixNano() && status.Online && !status.Paused && !attention {
				next := time.Unix(0, available).Unix()
				if status.NextAttemptAt == 0 || next < status.NextAttemptAt {
					status.NextAttemptAt = next
				}
			}
		}
	}
	if e = rows.Err(); e != nil {
		rows.Close()
		return status, e
	}
	rows.Close()
	// The partial index streams conflicts first and keeps durable row order
	// within both groups, without sorting the full queue on every UI poll.
	rows, e = s.db.Query(`SELECT ` + opCols + ` FROM ops WHERE state NOT IN ('done','cancelled','resolved') ORDER BY (state='conflict') DESC,rowid LIMIT 500`)
	if e != nil {
		return status, e
	}
	for rows.Next() {
		o, err := scanOp(rows)
		if err != nil {
			rows.Close()
			return status, err
		}
		if o.State == "uploading" {
			if progress, ok := s.uploads.Load(o.ID); ok {
				o.Bytes = min(o.Size, max(int64(0), progress.(*atomic.Int64).Load()))
			}
		}
		o.IsDirectory = o.Base.IsDir || o.Kind == "mkdir"
		if o.State != "retry" && o.State != "verify" {
			o.ReasonCode = ""
			if o.State != "conflict" && o.State != "queued" && o.State != "uploading" {
				o.ReasonCode = "unknown_state"
			}
		} else if status.Online && !status.Paused && o.Available > now.UnixNano() {
			o.NextAttemptAt = time.Unix(0, o.Available).Unix()
		}
		status.Transfers = append(status.Transfers, *o)
	}
	if e = rows.Err(); e != nil {
		rows.Close()
		return status, e
	}
	rows.Close()
	for i := range status.Transfers {
		o := &status.Transfers[i]
		if o.State != "conflict" {
			continue
		}
		target := o.Path
		if o.Kind == "move" {
			target = o.Dest
		}
		if target == "" {
			continue
		}
		o.ConflictOriginal = s.conflictFile(target, false, o.Node)
		if len(o.ID) >= 12 && o.Kind != "delete" {
			o.ConflictCopy = s.conflictFile(conflictName(target, o.ID), true, 0)
		}
	}
	s.downloads.Range(func(key, value any) bool {
		p := value.(*downloadProgress)
		status.Transfers = append(status.Transfers, Operation{ID: fmt.Sprintf("download-%d", key.(int64)), Path: p.path, Kind: "download", State: "downloading", Bytes: p.bytes.Load(), Size: p.total})
		return true
	})
	// Badges need only namespace and availability fields. Decoding the remote
	// baseline JSON of every node under the I/O mutex made UI polls compete with
	// saving and dispatch as directories grew.
	rows, e = s.db.Query(`SELECT id,parent,name,dir,complete,enumerated,conflict FROM nodes WHERE deleted=0 ORDER BY id`)
	if e != nil {
		return status, e
	}
	nodes := map[int64]*Node{}
	children := map[int64][]int64{}
	for rows.Next() {
		n := &Node{}
		e := rows.Scan(&n.ID, &n.Parent, &n.Name, &n.Dir, &n.Complete, &n.Enumerated, &n.Conflict)
		if e != nil {
			rows.Close()
			return status, e
		}
		nodes[n.ID] = n
		children[n.Parent] = append(children[n.Parent], n.ID)
	}
	if e = rows.Err(); e != nil {
		rows.Close()
		return status, e
	}
	rows.Close()
	rows, e = s.db.Query(`SELECT node FROM pins`)
	if e != nil {
		return status, e
	}
	rules := map[int64]bool{}
	for rows.Next() {
		var id int64
		if e = rows.Scan(&id); e != nil {
			rows.Close()
			return status, e
		}
		rules[id] = true
	}
	rows.Close()
	paths := map[int64]string{1: ""}
	// Everything below uses this immutable namespace snapshot. Badge derivation
	// and disk accounting must not hold up acknowledged NFS writes.
	s.mu.Unlock()
	locked = false
	pinned := map[int64]bool{}
	ready := map[int64]bool{}
	var nodePath func(int64) string
	nodePath = func(id int64) string {
		if p, ok := paths[id]; ok {
			return p
		}
		n := nodes[id]
		if n == nil {
			return ""
		}
		p := nodePath(n.Parent)
		if p != "" {
			p += "/"
		}
		p += n.Name
		paths[id] = p
		return p
	}
	var isPinned func(int64) bool
	isPinned = func(id int64) bool {
		if id == 0 {
			return false
		}
		if v, ok := pinned[id]; ok {
			return v
		}
		n := nodes[id]
		if n == nil {
			return false
		}
		v := rules[id] || isPinned(n.Parent)
		pinned[id] = v
		return v
	}
	var isReady func(int64) bool
	isReady = func(id int64) bool {
		if v, ok := ready[id]; ok {
			return v
		}
		n := nodes[id]
		if n == nil {
			return false
		}
		v := n.Complete
		if n.Dir {
			v = n.Enumerated
			for _, child := range children[id] {
				if !isReady(child) {
					v = false
				}
			}
		}
		ready[id] = v
		return v
	}
	status.MissingPins = []string{}
	for id, n := range nodes {
		pin := isPinned(id)
		available := isReady(id)
		if pin {
			status.PinTotal++
			if available {
				status.PinReady++
			} else {
				status.MissingPins = append(status.MissingPins, nodePath(id))
			}
		}
		badge := "online"
		if pin {
			badge = "downloading"
			if available {
				badge = "ready"
			}
		}
		if dirty[id] {
			badge = "pending"
		}
		if failedNodes[id] {
			badge = "error"
		}
		if n.Conflict || conflicts[id] {
			badge = "conflict"
		}
		status.Badges[nodePath(id)] = badge
		if !n.Dir {
			status.Cached[nodePath(id)] = n.Complete
		}
	}
	sort.Strings(status.MissingPins)
	if len(status.MissingPins) > 50 {
		status.MissingPins = status.MissingPins[:50]
	}
	status.MinimumFreeBytes = s.opts.MinFreeBytes
	if _, available, err := s.Usage(); err == nil {
		free := int64(available)
		status.FreeBytes = &free
		if status.OutOfSpace {
			status.SpaceShortfallBytes = max(0, s.opts.MinFreeBytes+s.spaceRequest.Load()-free)
		}
	}
	if failure := s.lastSaveFailure.Load(); failure != nil {
		status.LastSaveFailedAt, status.LastSaveFailureCode, status.LastSaveFailurePath = failure.at, failure.code, failure.path
	}
	if status.Online && !status.IdentityBlocked && status.Errors == 0 && status.Conflicts == 0 && !status.OutOfSpace && status.Queued+status.Uploading == 0 {
		status.LastError = ""
	}
	status.BytesUsed, e = s.statusBytesUsed()
	return status, e
}

func (s *Store) conflictFile(p string, isCopy bool, expectedID int64) *ConflictFile {
	if normalized, err := clean(p); err != nil || normalized != p {
		return nil
	}
	n, err := s.lookup(p)
	if err != nil || (isCopy && !n.Conflict) || (expectedID != 0 && n.ID != expectedID) {
		return nil
	}
	return &ConflictFile{Path: p, Size: n.Size, ModifiedAt: time.Unix(0, n.Mtime).Unix(), IsDirectory: n.Dir, Complete: n.Complete}
}

// Allocated-space display may lag by at most two seconds. Space reservation
// and eviction always call bytesUsed/Usage directly; only UI polling shares
// this sample so it does not stat every cached file four times per second.
func (s *Store) statusBytesUsed() (int64, error) {
	s.statusUsageMu.Lock()
	defer s.statusUsageMu.Unlock()
	if time.Since(s.statusUsageAt) < 2*time.Second {
		return s.statusUsageBytes, nil
	}
	used, err := s.bytesUsed()
	if err == nil {
		s.statusUsageBytes, s.statusUsageAt = used, time.Now()
	}
	return used, err
}
func (s *Store) bytesUsed() (int64, error) {
	var total int64
	for _, dir := range []string{"content", "snapshots"} {
		files, e := filepath.Glob(filepath.Join(s.opts.Path, dir, "*.bin"))
		if e != nil {
			return 0, e
		}
		sort.Strings(files)
		for _, p := range files {
			info, e := os.Stat(p)
			if errors.Is(e, os.ErrNotExist) {
				continue
			}
			if e != nil {
				return 0, e
			}
			if st, ok := info.Sys().(*syscall.Stat_t); ok {
				total += st.Blocks * 512
			} else {
				total += info.Size()
			}
		}
	}
	for _, name := range []string{"state.sqlite", "state.sqlite-wal"} {
		info, e := os.Stat(filepath.Join(s.opts.Path, name))
		if e == nil {
			total += info.Size()
		} else if !errors.Is(e, os.ErrNotExist) {
			return 0, e
		}
	}
	return total, nil
}
func (s *Store) trimCache() {
	report := func(err error) {
		s.mu.Lock()
		s.lastError = err.Error()
		s.mu.Unlock()
	}
	s.mu.Lock()
	if e := s.flushAccesses(); e != nil {
		s.lastError = e.Error()
	}
	limit := s.opts.CacheBytes
	s.mu.Unlock()
	used, e := s.trimBytesUsed()
	if e != nil {
		report(fmt.Errorf("扫描缓存占用失败: %w", e))
		return
	}
	if used <= limit {
		return
	}
	s.mu.Lock()
	nodes, e := s.descendants(1)
	s.mu.Unlock()
	if e != nil {
		report(fmt.Errorf("查询缓存淘汰候选失败: %w", e))
		return
	}
	sort.Slice(nodes, func(i, j int) bool { return nodes[i].Accessed < nodes[j].Accessed })
	for _, n := range nodes {
		if used <= limit {
			break
		}
		if n.Dir {
			continue
		}
		// The candidate order is advisory. Pin, dirty, open, conflict and
		// namespace state can all change while the filesystem scan runs.
		evicted, e := s.trimCandidate(n.ID)
		if e != nil {
			report(e)
			return
		}
		if evicted {
			used, e = s.trimBytesUsed()
			if e != nil {
				report(fmt.Errorf("重新扫描缓存占用失败: %w", e))
				return
			}
		}
	}
	s.mu.Lock()
	_, e = s.db.Exec(`PRAGMA incremental_vacuum(4096)`)
	s.mu.Unlock()
	if e != nil {
		report(fmt.Errorf("回收缓存元数据空间失败: %w", e))
	}
}

// Both initial and post-unlink accounting run without Store.mu. Keep actual
// scans rather than estimating from logical file sizes or stale allocations.
func (s *Store) trimBytesUsed() (int64, error) {
	s.hit("before-trim-scan")
	return s.bytesUsed()
}

func (s *Store) trimCandidate(id int64) (bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	n, err := s.nodeByID(id)
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, fmt.Errorf("读取缓存节点 %d 失败: %w", id, err)
	}
	if n.Dir || n.Deleted {
		return false, nil
	}
	protected, err := s.protected(n)
	if err != nil {
		return false, fmt.Errorf("检查缓存节点 %d 保护状态失败: %w", id, err)
	}
	if protected {
		return false, nil
	}
	// Do not release mu between revalidation, FULL metadata commit and unlink.
	if err := s.evictNode(n); err != nil {
		return false, fmt.Errorf("释放缓存节点 %d 失败: %w", id, err)
	}
	return true, nil
}
