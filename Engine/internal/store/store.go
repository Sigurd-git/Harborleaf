// Package store owns the persistent namespace, content journal and sync queue.
// NFS never acknowledges a mutation before its SQLite FULL transaction commits.
package store

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	sqlite3 "github.com/mattn/go-sqlite3"
)

var ErrNeedsNetwork = fmt.Errorf("需要联网：所需内容尚未完整下载: %w", syscall.ENETDOWN)
var ErrIdentity = errors.New("远端目标已改变，旧离线任务已暂停；请恢复原目标后继续")

type Options struct {
	Path, Volume, Identity   string
	RemoteKind               string
	ReadOnly                 bool
	IgnoreFinderMetadata     bool // Mac mount preference; fixed for the life of this service.
	CacheBytes, MinFreeBytes int64
	DirectoryTTL             time.Duration
	Transfers                int
	ReadAheadBytes           int64
	// Failpoint is only set by isolated crash-recovery tests.
	Failpoint func(string)
}

type Node struct {
	ID, Parent                              int64
	Name                                    string
	Dir                                     bool
	Size, Mtime, Generation                 int64
	Complete, Enumerated, Deleted, Conflict bool
	Base                                    remote.Version
	Refreshed, Accessed                     int64
}

type Operation struct {
	IsDirectory      bool           `json:"isDirectory,omitempty"`
	ID               string         `json:"id"`
	Node             int64          `json:"-"`
	Kind             string         `json:"kind"`
	Path             string         `json:"path"`
	Dest             string         `json:"dest,omitempty"`
	Base             remote.Version `json:"-"`
	Generation       int64          `json:"-"`
	Size             int64          `json:"total"`
	Mtime            int64          `json:"-"`
	State            string         `json:"state"`
	Tries            int            `json:"tries"`
	Error            string         `json:"error,omitempty"`
	Available        int64          `json:"-"`
	Hash             string         `json:"-"`
	Depends          string         `json:"-"`
	Bytes            int64          `json:"bytes"`
	ReasonCode       string         `json:"reasonCode,omitempty"`
	NextAttemptAt    int64          `json:"nextAttemptAt,omitempty"`
	ConflictOriginal *ConflictFile  `json:"conflictOriginal,omitempty"`
	ConflictCopy     *ConflictFile  `json:"conflictCopy,omitempty"`
}

type ConflictFile struct {
	Path        string `json:"path"`
	Size        int64  `json:"size"`
	ModifiedAt  int64  `json:"modifiedAt"`
	IsDirectory bool   `json:"isDirectory"`
	Complete    bool   `json:"complete"`
}

type transferCounts struct {
	Queued         int   `json:"queued"`
	Uploading      int   `json:"uploading"`
	Errors         int   `json:"errors"`
	Retrying       int   `json:"retrying"`
	Verifying      int   `json:"verifying"`
	NeedsAttention int   `json:"needsAttention"`
	NextAttemptAt  int64 `json:"nextAttemptAt,omitempty"`
}

type transferPresentation struct {
	transferCounts
	Transfers      []Operation       `json:"transfers"`
	BadgeOverrides map[string]string `json:"badgeOverrides,omitempty"`
}

type Status struct {
	transferCounts
	Version              int                    `json:"version"`
	PID                  int                    `json:"pid"`
	VolumeID             string                 `json:"volumeID"`
	Online               bool                   `json:"online"`
	Paused               bool                   `json:"paused"`
	Initialized          bool                   `json:"initialized"`
	IdentityBlocked      bool                   `json:"identityBlocked"`
	BytesUsed            int64                  `json:"bytesUsed"`
	OutOfSpace           bool                   `json:"outOfSpace"`
	Speed                float64                `json:"speed"`
	BytesTransferred     int64                  `json:"bytesTransferred"`
	PinTotal             int                    `json:"pinTotal"`
	PinReady             int                    `json:"pinReady"`
	Conflicts            int                    `json:"conflicts"`
	ConditionalWrites    bool                   `json:"conditionalWrites"`
	LastError            string                 `json:"lastError"`
	Transfers            []Operation            `json:"transfers"`
	TransferPresentation *transferPresentation  `json:"transferPresentation,omitempty"`
	Badges               map[string]string      `json:"badges"`
	Cached               map[string]bool        `json:"cached,omitempty"`
	CachedFileCount      *int                   `json:"cachedFileCount,omitempty"`
	SyncConcurrency      int                    `json:"syncConcurrency"`
	SyncStages           map[string]stageSample `json:"syncStages,omitempty"`
	MissingPins          []string               `json:"missingPins"`
	FreeBytes            *int64                 `json:"freeBytes,omitempty"`
	MinimumFreeBytes     int64                  `json:"minimumFreeBytes"`
	SpaceShortfallBytes  int64                  `json:"spaceShortfallBytes,omitempty"`
	LastSaveFailedAt     int64                  `json:"lastSaveFailedAt,omitempty"`
	LastSaveFailureCode  string                 `json:"lastSaveFailureCode,omitempty"`
	LastSaveFailurePath  string                 `json:"lastSaveFailurePath,omitempty"`
}

type Store struct {
	mu                             sync.Mutex
	db                             *sql.DB
	lockFile                       *os.File
	opts                           Options
	volume                         [16]byte
	backend                        remote.Backend
	factory                        func(context.Context) (remote.Backend, error)
	online, paused, space, blocked atomic.Bool
	initialized                    atomic.Bool
	lastError                      string
	runtimeIdentityBlocked         bool
	identityEpoch                  uint64
	identityResume                 sync.Mutex
	inuse                          map[int64]int
	nodeLocks                      sync.Map
	wake                           chan struct{}
	ctx                            context.Context
	cancel                         context.CancelFunc
	wg                             sync.WaitGroup
	active                         map[string]bool
	transferred                    atomic.Int64
	start                          time.Time
	lastSample                     time.Time
	lastSampleBytes                int64
	downloads                      sync.Map
	uploads                        sync.Map
	downloadReserved               atomic.Int64
	spaceRequest                   atomic.Int64
	lastSaveFailure                atomic.Pointer[saveFailure]
	nodeStatement                  *sql.Stmt
	metadata                       *metadataCache
	childStatement                 *sql.Stmt
	accesses                       map[int64]int64
	accessLRU                      accessLRU
	backgroundCommits              *backgroundCommitter
	uploadAdmission                uploadAdmission
	statusUsageMu                  sync.Mutex
	statusUsageAt                  time.Time
	statusUsageBytes               int64
	storage                        storageMaintenance
	statusTree                     *statusTree
	readAheadMu                    sync.Mutex
	readAhead                      map[int64]*readAheadStream
	readAheadClosing               bool
	readAheadWorkers               sync.WaitGroup
	syncTuning                     syncTuning
	statusEvents                   *statusNotifier
}

const schema = `
CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS nodes(id INTEGER PRIMARY KEY AUTOINCREMENT, parent INTEGER NOT NULL, name TEXT COLLATE BINARY NOT NULL,
 dir INTEGER NOT NULL, size INTEGER NOT NULL DEFAULT 0, mtime INTEGER NOT NULL, generation INTEGER NOT NULL DEFAULT 0,
 complete INTEGER NOT NULL DEFAULT 0, enumerated INTEGER NOT NULL DEFAULT 0, deleted INTEGER NOT NULL DEFAULT 0,
 conflict INTEGER NOT NULL DEFAULT 0, base TEXT NOT NULL DEFAULT '{}', refreshed INTEGER NOT NULL DEFAULT 0, accessed INTEGER NOT NULL DEFAULT 0);
CREATE UNIQUE INDEX IF NOT EXISTS live_names ON nodes(parent,name) WHERE deleted=0;
CREATE INDEX IF NOT EXISTS parents ON nodes(parent);
CREATE INDEX IF NOT EXISTS deleted_files ON nodes(id) WHERE deleted=1 AND dir=0;
CREATE TABLE IF NOT EXISTS chunks(seq INTEGER PRIMARY KEY AUTOINCREMENT,node INTEGER NOT NULL,generation INTEGER NOT NULL,
 offset INTEGER NOT NULL,length INTEGER NOT NULL,data BLOB);
CREATE INDEX IF NOT EXISTS chunk_nodes ON chunks(node,generation,seq);
CREATE TABLE IF NOT EXISTS ranges(node INTEGER NOT NULL,start INTEGER NOT NULL,end INTEGER NOT NULL,PRIMARY KEY(node,start));
CREATE TABLE IF NOT EXISTS pins(node INTEGER PRIMARY KEY);
CREATE TABLE IF NOT EXISTS pin_exclusions(node INTEGER PRIMARY KEY REFERENCES nodes(id) ON DELETE CASCADE);
CREATE TABLE IF NOT EXISTS directory_sync(node INTEGER PRIMARY KEY, path TEXT NOT NULL, token TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS trash(id TEXT PRIMARY KEY, node INTEGER NOT NULL, original_path TEXT NOT NULL,
 trashed_path TEXT NOT NULL, deleted_at TEXT NOT NULL, restored_at TEXT NOT NULL DEFAULT '',
 size INTEGER NOT NULL, is_directory INTEGER NOT NULL, state TEXT NOT NULL DEFAULT 'trashed',
 operation_id TEXT NOT NULL DEFAULT '', restore_operation_id TEXT NOT NULL DEFAULT '');
CREATE UNIQUE INDEX IF NOT EXISTS active_trash_nodes ON trash(node) WHERE state='trashed';
CREATE TABLE IF NOT EXISTS trash_members(trash_id TEXT NOT NULL REFERENCES trash(id), node INTEGER NOT NULL,
 PRIMARY KEY(trash_id,node));
CREATE TABLE IF NOT EXISTS trash_root(singleton INTEGER PRIMARY KEY CHECK(singleton=1), node INTEGER NOT NULL UNIQUE);
CREATE TABLE IF NOT EXISTS permanent_deletes(operation_id TEXT PRIMARY KEY, path TEXT NOT NULL, node INTEGER NOT NULL,
 is_directory INTEGER NOT NULL, accepted_at TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS permanent_delete_ops(operation_id TEXT NOT NULL REFERENCES permanent_deletes(operation_id),
 sync_id TEXT PRIMARY KEY);
CREATE TABLE IF NOT EXISTS ops(id TEXT PRIMARY KEY,node INTEGER NOT NULL,kind TEXT NOT NULL,path TEXT NOT NULL,dest TEXT NOT NULL DEFAULT '',
 base TEXT NOT NULL,generation INTEGER NOT NULL,size INTEGER NOT NULL,mtime INTEGER NOT NULL,state TEXT NOT NULL,
 tries INTEGER NOT NULL DEFAULT 0,error TEXT NOT NULL DEFAULT '',available INTEGER NOT NULL DEFAULT 0,hash TEXT NOT NULL DEFAULT '',depends TEXT NOT NULL DEFAULT '',bytes INTEGER NOT NULL DEFAULT 0);
CREATE INDEX IF NOT EXISTS dispatch ON ops(state,available);
CREATE INDEX IF NOT EXISTS runnable_ops ON ops(available) WHERE state IN ('queued','retry','verify');
CREATE INDEX IF NOT EXISTS active_transfer_order ON ops((state='conflict') DESC) WHERE state NOT IN ('done','cancelled','resolved');
CREATE INDEX IF NOT EXISTS node_ops ON ops(node,state);
CREATE INDEX IF NOT EXISTS pending_mkdir_paths ON ops(path) WHERE kind='mkdir' AND state NOT IN ('done','cancelled','resolved');
CREATE INDEX IF NOT EXISTS pending_move_destinations ON ops(dest) WHERE kind='move' AND state NOT IN ('done','cancelled','resolved');
CREATE INDEX IF NOT EXISTS pending_paths ON ops(path) WHERE state IN ('queued','retry');
`

func Open(opts Options) (*Store, error) {
	if opts.CacheBytes <= 0 {
		opts.CacheBytes = 20 << 30
	}
	if opts.MinFreeBytes <= 0 {
		opts.MinFreeBytes = 2 << 30
	}
	if opts.DirectoryTTL <= 0 {
		opts.DirectoryTTL = 30 * time.Second
	}
	if opts.Transfers < 1 {
		opts.Transfers = 4
	}
	for _, dir := range []string{opts.Path, filepath.Join(opts.Path, "content"), filepath.Join(opts.Path, "snapshots")} {
		if err := os.MkdirAll(dir, 0700); err != nil {
			return nil, err
		}
		if err := os.Chmod(dir, 0700); err != nil {
			return nil, err
		}
	}
	// A separate lock also protects against two services using the same WAL.
	lock, err := os.OpenFile(filepath.Join(opts.Path, "service.lock"), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return nil, err
	}
	if err = lockStore(lock); err != nil {
		lock.Close()
		return nil, fmt.Errorf("离线文件层已被另一服务使用: %w", err)
	}
	// The process lock guarantees no active reviews own these temporary files.
	if leftover, err := filepath.Glob(filepath.Join(opts.Path, "snapshots", "review-*")); err == nil {
		for _, name := range leftover {
			_ = os.Remove(name)
		}
	}
	cache := &metadataCache{}
	statusEvents := newStatusNotifier()
	sqlite := &sqlite3.SQLiteDriver{ConnectHook: func(connection *sqlite3.SQLiteConn) error {
		connection.RegisterUpdateHook(func(operation int, database, table string, id int64) {
			cache.invalidate(operation, database, table, id)
			if table == "nodes" || table == "ops" || table == "pins" || table == "pin_exclusions" || table == "meta" {
				statusEvents.publish()
			}
		})
		return nil
	}}
	// The driver applies auto_vacuum before WAL writes the first page.
	// Requesting it after journal_mode leaves new databases in NONE mode.
	db := sql.OpenDB(sqliteConnector{dsn: filepath.Join(opts.Path, "state.sqlite") + "?_auto_vacuum=incremental&_journal_mode=WAL&_synchronous=FULL&_busy_timeout=10000&_foreign_keys=on", sqlite: sqlite})
	db.SetMaxOpenConns(1)
	if _, err = db.Exec(schema); err != nil {
		db.Close()
		lock.Close()
		return nil, err
	}
	// An additive field keeps journals readable by earlier versions. Process
	// ownership was acquired above, so two startup migrations cannot race.
	var hasReason bool
	err = db.QueryRow(`SELECT EXISTS(SELECT 1 FROM pragma_table_info('ops') WHERE name='reason_code')`).Scan(&hasReason)
	if err == nil && !hasReason {
		_, err = db.Exec(`ALTER TABLE ops ADD COLUMN reason_code TEXT NOT NULL DEFAULT ''`)
	}
	if err != nil {
		db.Close()
		lock.Close()
		return nil, err
	}
	// Keep the lock descriptor alive for the whole service lifetime.
	if _, err = db.Exec(`INSERT OR IGNORE INTO meta(key,value) VALUES('lockfd',?)`, fmt.Sprint(lock.Fd())); err != nil {
		db.Close()
		lock.Close()
		return nil, err
	}
	ctx, cancel := context.WithCancel(context.Background())
	s := &Store{db: db, opts: opts, metadata: cache, accesses: map[int64]int64{}, active: map[string]bool{}, wake: make(chan struct{}, 1), statusEvents: statusEvents, ctx: ctx, cancel: cancel, start: time.Now()}
	s.lockFile = lock
	compact := strings.ReplaceAll(opts.Volume, "-", "")
	decoded, err := hex.DecodeString(compact)
	if err != nil || len(decoded) != 16 {
		s.Close()
		return nil, errors.New("invalid volume UUID")
	}
	copy(s.volume[:], decoded)
	var identity string
	err = db.QueryRow(`SELECT value FROM meta WHERE key='identity'`).Scan(&identity)
	if err == sql.ErrNoRows {
		tx, e := db.Begin()
		if e != nil {
			s.Close()
			return nil, e
		}
		_, err = tx.Exec(`INSERT INTO meta(key,value) VALUES('identity',?),('volume',?),('initialized','0'),('paused','0')`, opts.Identity, opts.Volume)
		if err == nil {
			_, err = tx.Exec(`INSERT INTO nodes(id,parent,name,dir,mtime,complete) VALUES(1,0,'',1,?,1)`, time.Now().UnixNano())
		}
		if err != nil {
			tx.Rollback()
			s.Close()
			return nil, err
		}
		if err = tx.Commit(); err != nil {
			s.Close()
			return nil, err
		}
	} else if err != nil {
		s.Close()
		return nil, err
	} else if identity != opts.Identity {
		s.blocked.Store(true)
		s.lastError = ErrIdentity.Error()
	}
	var value string
	if db.QueryRow(`SELECT value FROM meta WHERE key='initialized'`).Scan(&value) == nil {
		s.initialized.Store(value == "1")
	}
	if db.QueryRow(`SELECT value FROM meta WHERE key='paused'`).Scan(&value) == nil {
		s.paused.Store(value == "1")
	}
	if db.QueryRow(`SELECT value FROM meta WHERE key='identity_blocked'`).Scan(&value) == nil && value == "1" {
		s.runtimeIdentityBlocked = true
		s.blocked.Store(true)
		s.paused.Store(true)
		s.lastError = ErrIdentity.Error()
	}
	_, err = db.Exec(`UPDATE ops SET state='verify',error='服务重启，先核验远端结果' WHERE state='uploading'`)
	if err != nil {
		s.Close()
		return nil, err
	}
	// Older services could coalesce a new journal edit into a retry without
	// clearing its snapshot hash. Only rebuild from the same complete, live
	// generation. A later edit, replacement or unlink can depend on the old
	// immutable snapshot. Verification also needs its original hash.
	if _, err = db.Exec(`UPDATE ops SET hash='' WHERE kind='upload' AND state IN ('queued','retry') AND hash<>''
		AND EXISTS (SELECT 1 FROM nodes n WHERE n.id=ops.node AND n.dir=0 AND n.deleted=0 AND n.complete=1
			AND n.generation=ops.generation AND n.size=ops.size)
		AND EXISTS (SELECT 1 FROM chunks c WHERE c.node=ops.node AND c.generation=ops.generation)`); err != nil {
		s.Close()
		return nil, err
	}
	// No dispatch or remote work has started. Drop only regular Finder uploads
	// left by an older service (including uncertain uploads just recovered as
	// verify). Keep cached bytes, existing remote files, and conflict choices.
	if opts.IgnoreFinderMetadata && !s.blocked.Load() {
		_, err = db.Exec(`UPDATE ops SET state='cancelled',error='',reason_code='' WHERE kind='upload' AND dest=''
			AND state IN ('queued','retry','verify') AND (path='.DS_Store' OR path GLOB '*/.DS_Store')
			AND CASE WHEN json_valid(base) THEN COALESCE(json_extract(base,'$.isDir'),0)=0 ELSE 0 END
			AND EXISTS(SELECT 1 FROM nodes WHERE nodes.id=ops.node AND nodes.dir=0 AND nodes.name='.DS_Store')`)
		if err != nil {
			s.Close()
			return nil, err
		}
	}
	// Trash references are separate from user pin rules and survive restart.
	if s.inuse, err = s.trashReferences(ctx); err != nil {
		s.Close()
		return nil, err
	}
	s.startBackgroundCommits()
	return s, nil
}

func (s *Store) nodeLock(id int64) *sync.Mutex {
	v, _ := s.nodeLocks.LoadOrStore(id, &sync.Mutex{})
	return v.(*sync.Mutex)
}
func (s *Store) signal() {
	if s.statusEvents != nil {
		s.statusEvents.publish()
	}
	select {
	case s.wake <- struct{}{}:
	default:
	}
}
func (s *Store) hit(name string) {
	if s.opts.Failpoint != nil {
		s.opts.Failpoint(name)
	}
}
func uuid() string {
	var b [16]byte
	if _, e := rand.Read(b[:]); e != nil {
		panic(e)
	}
	b[6] = (b[6] & 15) | 64
	b[8] = (b[8] & 63) | 128
	h := hex.EncodeToString(b[:])
	return h[:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:]
}
func encode(v any) string { b, _ := json.Marshal(v); return string(b) }
func clean(p string) (string, error) {
	if strings.ContainsRune(p, 0) {
		return "", syscall.EINVAL
	}
	for _, part := range strings.Split(p, "/") {
		if part == ".." {
			return "", syscall.EPERM
		}
	}
	p = path.Clean("/" + p)
	return strings.TrimPrefix(p, "/"), nil
}

const nodeCols = `id,parent,name,dir,size,mtime,generation,complete,enumerated,deleted,conflict,base,refreshed,accessed`

type scanner interface{ Scan(...any) error }

func scanNode(row scanner) (*Node, error) {
	n := &Node{}
	var base string
	err := row.Scan(&n.ID, &n.Parent, &n.Name, &n.Dir, &n.Size, &n.Mtime, &n.Generation, &n.Complete, &n.Enumerated, &n.Deleted, &n.Conflict, &base, &n.Refreshed, &n.Accessed)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, os.ErrNotExist
	}
	if err != nil {
		return nil, err
	}
	if err = json.Unmarshal([]byte(base), &n.Base); err != nil {
		return nil, err
	}
	return n, nil
}
func (s *Store) nodeByID(id int64) (*Node, error) {
	if cached, ok := s.metadata.nodes.Load(id); ok {
		node := cached.(Node)
		return &node, nil
	}
	if s.nodeStatement == nil {
		var err error
		s.nodeStatement, err = s.db.Prepare(`SELECT ` + nodeCols + ` FROM nodes WHERE id=?`)
		if err != nil {
			return nil, err
		}
	}
	node, err := scanNode(s.nodeStatement.QueryRow(id))
	if err == nil {
		s.metadata.remember(node)
	}
	return node, err
}
func (s *Store) lookup(p string) (*Node, error) {
	n, err := s.nodeByID(1)
	if p == "" || err != nil {
		return n, err
	}
	for _, name := range strings.Split(p, "/") {
		if err != nil {
			return nil, err
		}
		if !n.Dir {
			return nil, syscall.ENOTDIR
		}
		n, err = s.lookupChild(n.ID, name)
	}
	return n, err
}
func (s *Store) lookupChild(parent int64, name string) (*Node, error) {
	key := childIdentity{parent: parent, name: name}
	if cachedID, ok := s.metadata.children.Load(key); ok {
		node, err := s.nodeByID(cachedID.(int64))
		if err == nil && !node.Deleted && node.Parent == parent && node.Name == name {
			return node, nil
		}
		s.metadata.children.Delete(key)
	}
	if s.childStatement == nil {
		var err error
		s.childStatement, err = s.db.Prepare(`SELECT ` + nodeCols + ` FROM nodes WHERE parent=? AND name=? AND deleted=0`)
		if err != nil {
			return nil, err
		}
	}
	node, err := scanNode(s.childStatement.QueryRow(parent, name))
	if err == nil {
		s.metadata.remember(node)
	}
	return node, err
}
func (s *Store) pathOf(id int64) (string, error) {
	if id == 1 {
		return "", nil
	}
	var parts []string
	visited := make(map[int64]struct{})
	for id != 1 {
		if _, exists := visited[id]; exists {
			return "", syscall.ELOOP
		}
		visited[id] = struct{}{}
		node, err := s.nodeByID(id)
		if err != nil {
			return "", err
		}
		if node.Deleted {
			return "", os.ErrNotExist
		}
		if node.Parent == id || node.Parent == 0 {
			return "", syscall.EIO
		}
		parts = append(parts, node.Name)
		id = node.Parent
	}
	for i, j := 0, len(parts)-1; i < j; i, j = i+1, j-1 {
		parts[i], parts[j] = parts[j], parts[i]
	}
	return strings.Join(parts, "/"), nil
}
func (s *Store) VolumeID() [16]byte { return s.volume }
func (s *Store) NodeID(p string) (uint64, error) {
	p, e := clean(p)
	if e != nil {
		return 0, e
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	n, e := s.lookup(p)
	if e != nil {
		return 0, e
	}
	return uint64(n.ID), nil
}
func (s *Store) PathForID(id uint64) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.pathOf(int64(id))
}
func (s *Store) Usage() (total, free uint64, err error) {
	return diskUsage(s.opts.Path)
}
func (s *Store) content(id int64) string {
	return filepath.Join(s.opts.Path, "content", fmt.Sprintf("%d.bin", id))
}
func (s *Store) snapshotFile(id string) string {
	return filepath.Join(s.opts.Path, "snapshots", id+".bin")
}
func (s *Store) editable() error {
	if s.opts.ReadOnly {
		return syscall.EROFS
	}
	if s.blocked.Load() {
		return ErrIdentity
	}
	return nil
}

func (s *Store) Flush() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if e := s.drainAccesses(); e != nil {
		return e
	}
	_, e := s.db.Exec(`PRAGMA wal_checkpoint(FULL)`)
	return e
}
func (s *Store) Close() error {
	s.readAheadMu.Lock()
	s.readAheadClosing = true
	s.readAheadMu.Unlock()
	if s.cancel != nil {
		s.cancel()
	}
	s.readAheadWorkers.Wait()
	s.wg.Wait()
	// Upload workers can still submit their last durable transition after cancel.
	// Stop accepting only after they exit, then drain before closing SQLite.
	if s.backgroundCommits != nil {
		s.backgroundCommits.close()
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.backend != nil {
		s.backend.Close()
	}
	var e error
	if s.db != nil {
		e = s.drainAccesses()
		_, checkpointError := s.db.Exec(`PRAGMA wal_checkpoint(TRUNCATE)`)
		e = errors.Join(e, checkpointError)
		if x := s.db.Close(); e == nil {
			e = x
		}
		s.db = nil
	}
	if s.lockFile != nil {
		s.lockFile.Close()
		s.lockFile = nil
	}
	return e
}
