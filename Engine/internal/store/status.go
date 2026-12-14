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

// Ignore policy-rejected Finder metadata in status displays. Require a
// regular upload with the exact basename. Preserve other
// failure classes, operations and directory baselines even on that volume.
const finderMetadataUploadSQL = `CASE WHEN kind='upload' AND dest='' AND state IN ('queued','uploading','retry','verify')
	AND (path='.DS_Store' OR path GLOB '*/.DS_Store') AND (error='' OR reason_code IN ('permission_denied','unsupported'))
	AND json_valid(base)
	THEN coalesce(json_extract(base,'$.isDir'),0)=0 AND NOT EXISTS(SELECT 1 FROM nodes WHERE id=ops.node AND dir=1)
	ELSE 0 END`

func (c *transferCounts) add(state string, failed, attention bool, available int64, now time.Time, running bool) {
	if state == "uploading" {
		c.Uploading++
		return
	}
	c.Queued++
	if failed {
		c.Errors++
	}
	switch {
	case attention:
		c.NeedsAttention++
	case state == "retry":
		c.Retrying++
	case state == "verify":
		c.Verifying++
	}
	if (state == "retry" || state == "verify") && available > now.UnixNano() && running && !attention {
		next := time.Unix(0, available).Unix()
		if c.NextAttemptAt == 0 || next < c.NextAttemptAt {
			c.NextAttemptAt = next
		}
	}
}

func (s *Store) Status() (Status, error) {
	return s.status(nil, true, true, false)
}

// DesktopStatus returns the volume summary and, when requested, the visible
// folder's badges and transfer page.
func (s *Store) DesktopStatus(folder *string, transfers bool) (Status, error) {
	if folder != nil {
		value, err := clean(*folder)
		if err != nil {
			return Status{}, err
		}
		folder = &value
	}
	return s.status(folder, transfers, false, false)
}

// MacStatus supplies the connection overview without materializing path maps
// for the whole volume. Finder requests the badges it needs separately.
func (s *Store) MacStatus() (Status, error) {
	return s.status(nil, true, false, true)
}

type statusNode struct {
	parent                              int64
	name                                string
	dir, complete, enumerated, conflict bool
}

type statusTree struct {
	changes, externalChanges int64
	nodes                    map[int64]statusNode
	children                 map[int64][]int64
}

// Called under Store.mu. The full tree is immutable after publication. SQLite
// counts writes on this connection and also reports changes from other
// connections, so successive polls can share an unchanged namespace snapshot.
func (s *Store) readStatusTree(folderID int64, full bool) (*statusTree, error) {
	const query = `SELECT id,parent,name,dir,complete,enumerated,conflict FROM nodes WHERE deleted=0`
	tree := &statusTree{nodes: make(map[int64]statusNode)}
	if full {
		if err := s.db.QueryRow(`SELECT total_changes(), data_version FROM pragma_data_version`).Scan(&tree.changes, &tree.externalChanges); err != nil {
			return nil, err
		}
		if cached := s.statusTree; cached != nil && cached.changes == tree.changes && cached.externalChanges == tree.externalChanges {
			return cached, nil
		}
		tree.children = make(map[int64][]int64)
	}
	var arguments []any
	statement := query
	if !full {
		statement += ` AND parent=?`
		arguments = append(arguments, folderID)
	}
	rows, err := s.db.Query(statement, arguments...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id int64
		var node statusNode
		if err := rows.Scan(&id, &node.parent, &node.name, &node.dir, &node.complete, &node.enumerated, &node.conflict); err != nil {
			return nil, err
		}
		tree.nodes[id] = node
		if full {
			tree.children[node.parent] = append(tree.children[node.parent], id)
		}
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	if full {
		s.statusTree = tree
	}
	return tree, nil
}

func (s *Store) status(folder *string, transfers, full, overview bool) (Status, error) {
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
	running := status.Online && !status.Paused
	// Count every task, but do not decode every durable baseline while holding
	// the foreground I/O mutex. Only the visible transfer page needs that data.
	webDAV := s.opts.RemoteKind == "webdav" && !status.IdentityBlocked
	finderUpload := "0"
	if webDAV {
		finderUpload = finderMetadataUploadSQL
	}
	rows, e := s.db.Query(`SELECT node,state,error<>'',available,` + needsAttentionSQL + `,` + finderUpload + ` FROM ops WHERE state NOT IN ('done','cancelled','resolved')`)
	if e != nil {
		return status, e
	}
	dirty := map[int64]bool{}
	failedNodes := map[int64]bool{}
	conflicts := map[int64]bool{}
	visible := transferPresentation{Transfers: []Operation{}}
	// Each entry marks visible work. Its value indicates an error badge.
	visibleWork := map[int64]bool{}
	hideFinderMetadata := false
	for rows.Next() {
		var node int64
		var state string
		var failed, attention, finderMetadata bool
		var available int64
		if e := rows.Scan(&node, &state, &failed, &available, &attention, &finderMetadata); e != nil {
			rows.Close()
			return status, e
		}
		dirty[node] = true
		if state == "conflict" {
			status.Conflicts++
			conflicts[node] = true
			continue
		}
		status.transferCounts.add(state, failed, attention, available, now, running)
		badgeError := state != "uploading" && attention
		if badgeError {
			failedNodes[node] = true
		}
		if webDAV && !finderMetadata {
			visible.transferCounts.add(state, failed, attention, available, now, running)
			visibleWork[node] = visibleWork[node] || badgeError
		} else if finderMetadata && failed {
			// The dispatcher retains prior errors while a retry is uploading.
			hideFinderMetadata = true
		}
	}
	if e = rows.Err(); e != nil {
		rows.Close()
		return status, e
	}
	rows.Close()
	if hideFinderMetadata {
		status.TransferPresentation = &visible
	}
	if transfers {
		status.Transfers, e = s.statusTransferPage(now, running, "")
		if e != nil {
			return status, e
		}
		if hideFinderMetadata {
			// Filter before choosing the first 500 transfers so hidden metadata
			// cannot crowd out user files or displace genuine conflicts.
			visible.Transfers, e = s.statusTransferPage(now, running, ` AND NOT (`+finderMetadataUploadSQL+`)`)
			if e != nil {
				return status, e
			}
		}
		var downloads []Operation
		s.downloads.Range(func(key, value any) bool {
			p := value.(*downloadProgress)
			op := Operation{ID: fmt.Sprintf("download-%d", key.(int64)), Path: p.path, Kind: "download", State: "downloading", Bytes: p.bytes.Load(), Size: p.total}
			downloads = append(downloads, op)
			return true
		})
		sort.Slice(downloads, func(i, j int) bool { return downloads[i].ID < downloads[j].ID })
		status.Transfers = append(status.Transfers, downloads...)
		if hideFinderMetadata {
			visible.Transfers = append(visible.Transfers, downloads...)
		}
	}
	if overview {
		var count int
		if e = s.db.QueryRow(`SELECT count(*) FROM nodes WHERE deleted=0 AND dir=0 AND complete=1`).Scan(&count); e != nil {
			return status, e
		}
		status.CachedFileCount = &count
		addCache := func(items []Operation) error {
			for _, item := range items {
				if _, ok := status.Cached[item.Path]; ok {
					continue
				}
				node, err := s.lookup(item.Path)
				if errors.Is(err, os.ErrNotExist) || errors.Is(err, syscall.ENOTDIR) {
					continue
				}
				if err != nil {
					return err
				}
				if !node.Dir {
					status.Cached[item.Path] = node.Complete
				}
			}
			return nil
		}
		if e = addCache(status.Transfers); e != nil {
			return status, e
		}
		if hideFinderMetadata {
			if e = addCache(visible.Transfers); e != nil {
				return status, e
			}
		}
	}
	rows, e = s.db.Query(`SELECT node,1 FROM pins UNION ALL SELECT node,-1 FROM pin_exclusions`)
	if e != nil {
		return status, e
	}
	rules := map[int64]pinRule{}
	hasPins := false
	for rows.Next() {
		var id int64
		var rule pinRule
		if e = rows.Scan(&id, &rule); e != nil {
			rows.Close()
			return status, e
		}
		rules[id] = rule
		hasPins = hasPins || rule == keepPin
	}
	if e = rows.Err(); e != nil {
		rows.Close()
		return status, e
	}
	rows.Close()
	folderID := int64(-1)
	paths := map[int64]string{1: ""}
	if folder != nil {
		parent, err := s.lookup(*folder)
		if err != nil && !errors.Is(err, os.ErrNotExist) && !errors.Is(err, syscall.ENOTDIR) {
			return status, err
		}
		if parent != nil && parent.Dir && !parent.Deleted {
			folderID = parent.ID
			paths[folderID] = *folder
		}
	}
	// A summary with no pins does not need the namespace at all. The desktop
	// file list otherwise needs only that folder unless pin counts span the tree.
	var nodes map[int64]statusNode
	var children map[int64][]int64
	if full || hasPins || folderID >= 0 {
		tree, err := s.readStatusTree(folderID, full || hasPins)
		if err != nil {
			return status, err
		}
		nodes, children = tree.nodes, tree.children
	}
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
		n, ok := nodes[id]
		if !ok {
			return ""
		}
		p := nodePath(n.parent)
		if p != "" {
			p += "/"
		}
		p += n.name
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
		n, ok := nodes[id]
		if !ok {
			return false
		}
		rule := rules[id]
		v := rule == keepPin || (rule == inheritPin && isPinned(n.parent))
		pinned[id] = v
		return v
	}
	var isReady func(int64) bool
	isReady = func(id int64) bool {
		if v, ok := ready[id]; ok {
			return v
		}
		n, ok := nodes[id]
		if !ok {
			return false
		}
		v := n.complete
		if n.dir {
			v = n.enumerated
			for _, child := range children[id] {
				if entry, ok := nodes[child]; ok && !s.ignoreFinderFile(entry.name, entry.dir) && rules[child] != excludePin && !isReady(child) {
					v = false
				}
			}
		}
		ready[id] = v
		return v
	}
	status.MissingPins = []string{}
	for id, n := range nodes {
		pin := hasPins && !s.ignoreFinderFile(n.name, n.dir) && isPinned(id)
		available := pin && isReady(id)
		if pin {
			status.PinTotal++
			if available {
				status.PinReady++
			} else if full || overview {
				status.MissingPins = append(status.MissingPins, nodePath(id))
			}
		}
		if overview || (!full && n.parent != folderID) {
			continue
		}
		badge := "online"
		if pin {
			badge = "downloading"
			if available {
				badge = "ready"
			}
		}
		availabilityBadge := badge
		if dirty[id] {
			badge = "pending"
		}
		if failedNodes[id] {
			badge = "error"
		}
		if n.conflict || conflicts[id] {
			badge = "conflict"
		}
		path := nodePath(id)
		status.Badges[path] = badge
		if hideFinderMetadata && (badge == "pending" || badge == "error") {
			displayBadge := availabilityBadge
			if failed, hasWork := visibleWork[id]; hasWork {
				displayBadge = "pending"
				if failed {
					displayBadge = "error"
				}
			}
			if displayBadge != badge {
				if visible.BadgeOverrides == nil {
					visible.BadgeOverrides = make(map[string]string)
				}
				visible.BadgeOverrides[path] = displayBadge
			}
		}
		if full && !n.dir {
			status.Cached[path] = n.complete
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

func (s *Store) statusTransferPage(now time.Time, running bool, filter string) ([]Operation, error) {
	// The partial index streams conflicts first and keeps durable row order
	// within both groups, without sorting the full queue on every UI poll.
	rows, err := s.db.Query(`SELECT ` + opCols + ` FROM ops WHERE state NOT IN ('done','cancelled','resolved')` + filter + ` ORDER BY (state='conflict') DESC,rowid LIMIT 500`)
	if err != nil {
		return nil, err
	}
	transfers := []Operation{}
	for rows.Next() {
		o, err := scanOp(rows)
		if err != nil {
			rows.Close()
			return nil, err
		}
		if o.State == "uploading" {
			if progress, ok := s.uploads.Load(o.ID); ok {
				o.Bytes = min(o.Size, max(int64(0), progress.(*atomic.Int64).Load()))
			}
		}
		o.IsDirectory = o.Base.IsDir || o.Kind == "mkdir"
		if o.State == "conflict" {
			o.ReasonCode = conflictReasonCode(o)
		} else if o.State != "retry" && o.State != "verify" {
			o.ReasonCode = ""
			if o.State != "queued" && o.State != "uploading" {
				o.ReasonCode = "unknown_state"
			}
		} else if running && o.Available > now.UnixNano() {
			o.NextAttemptAt = time.Unix(0, o.Available).Unix()
		}
		transfers = append(transfers, *o)
	}
	err = rows.Err()
	rows.Close()
	if err != nil {
		return nil, err
	}
	for i := range transfers {
		o := &transfers[i]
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
	return transfers, nil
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
	return s.scanStorage(nil)
}

// Detail and the existing status counter must use identical units. Only an
// explicit storage request needs the individual allocations and file IDs.
func (s *Store) scanStorage(detail *storageScan) (int64, error) {
	var total int64
	for _, dir := range []string{"content", "snapshots"} {
		base := filepath.Join(s.opts.Path, dir)
		files, e := os.ReadDir(base)
		if e != nil {
			return 0, e
		}
		for _, file := range files {
			if !strings.HasSuffix(file.Name(), ".bin") {
				continue
			}
			info, e := os.Stat(filepath.Join(base, file.Name()))
			if errors.Is(e, os.ErrNotExist) {
				continue
			}
			if e != nil {
				return 0, e
			}
			size := allocatedBytes(info, info.Size())
			total += size
			if detail != nil {
				detail.record(dir, file.Name(), size)
			}
		}
	}
	for _, name := range []string{"state.sqlite", "state.sqlite-wal"} {
		info, e := os.Stat(filepath.Join(s.opts.Path, name))
		if e == nil {
			total += info.Size()
			if detail != nil {
				detail.DatabaseBytes += info.Size()
			}
		} else if !errors.Is(e, os.ErrNotExist) {
			return 0, e
		}
	}
	return total, nil
}
func (s *Store) trimCache() {
	if s.blocked.Load() {
		return
	}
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
	// Tombstones are no longer reachable by descendants(1). Neither their
	// cached files nor empty journal pages should wait for a full cache.
	if err := s.maintainStorage(); err != nil {
		report(fmt.Errorf("回收本机存储空间失败: %w", err))
		return
	}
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
	if n.Dir || n.Deleted || s.blocked.Load() {
		return false, nil
	}
	if _, err := os.Lstat(s.content(id)); errors.Is(err, os.ErrNotExist) {
		return false, nil
	} else if err != nil {
		return false, fmt.Errorf("检查缓存节点 %d 失败: %w", id, err)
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
