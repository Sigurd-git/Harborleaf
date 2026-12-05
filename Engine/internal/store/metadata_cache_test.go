package store

import (
	"errors"
	"fmt"
	"io"
	"os"
	"reflect"
	"sort"
	"testing"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/nfsserver"
	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

// These tests need the Store's own connection: a separately opened SQLite
// connection does not exercise its per-Store update hook. No backend is started.
func newMetadataTestStore(t testing.TB) *Store {
	t.Helper()
	s, err := Open(Options{Path: t.TempDir(), Volume: "00112233-4455-4677-8899-aabbccddeeff", Identity: "metadata-cache-test", MinFreeBytes: 1})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if err := s.Close(); err != nil {
			t.Errorf("Close: %v", err)
		}
	})
	s.mu.Lock()
	_, err = s.db.Exec(`UPDATE nodes SET enumerated=1 WHERE id=1`)
	s.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	return s
}

// The caller holds the namespace mutex, just as production mutations do.
func insertMetadataTestNode(t testing.TB, s *Store, parent int64, name string, directory bool) int64 {
	t.Helper()
	result, err := s.db.Exec(`INSERT INTO nodes(parent,name,dir,size,mtime,complete,enumerated,base) VALUES(?,?,?,17,1,1,1,?)`, parent, name, directory, encode(remote.Version{Exists: true, ETag: "initial"}))
	if err != nil {
		t.Fatal(err)
	}
	id, err := result.LastInsertId()
	if err != nil {
		t.Fatal(err)
	}
	return id
}

func TestDirectorySnapshotsReconcileOnlyAffectedParents(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	wide := insertMetadataTestNode(t, s, 1, "wide", true)
	busy := insertMetadataTestNode(t, s, 1, "busy", true)
	target := insertMetadataTestNode(t, s, 1, "target", true)
	insertMetadataTestNode(t, s, wide, "音-é", false)
	child := insertMetadataTestNode(t, s, busy, "AbC", false)
	s.mu.Unlock()
	requireMetadataDirectory(t, s, "wide", "音-é")
	requireMetadataDirectory(t, s, "busy", "AbC")
	requireMetadataDirectory(t, s, "target")
	s.mu.Lock()
	wideBacking := &s.metadata.directories[wide].entries[0]
	_, err := s.db.Exec(`UPDATE nodes SET size=99 WHERE id=?`, child)
	s.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	requireMetadataDirectory(t, s, "wide", "音-é")
	if &s.metadata.directories[wide].entries[0] != wideBacking {
		t.Fatal("unrelated child update rebuilt wide directory")
	}
	if got := requireMetadataDirectory(t, s, "busy", "AbC")[0].Size(); got != 99 {
		t.Fatalf("same-parent metadata update hidden: size=%d", got)
	}
	// Eviction must not lose the old parent of a moved/deleted entry. Mutate
	// raw SQL without parent mtime updates, so correctness cannot depend on
	// the public Rename helper touching both directory nodes.
	s.mu.Lock()
	s.metadata.nodes.Clear()
	s.metadata.children.Clear()
	s.metadata.count.Store(0)
	_, err = s.db.Exec(`UPDATE nodes SET parent=?,name='aBc音' WHERE id=?`, target, child)
	s.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	requireMetadataDirectory(t, s, "wide", "音-é")
	requireMetadataDirectory(t, s, "busy")
	if got := requireMetadataDirectory(t, s, "target", "aBc音")[0].(fileInfo).PersistentNodeID(); got != uint64(child) {
		t.Fatal("move changed persistent ID")
	}
	s.mu.Lock()
	_, err = s.db.Exec(`DELETE FROM nodes WHERE id=?`, child)
	fresh := insertMetadataTestNode(t, s, target, "aBc音", false)
	s.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	if got := requireMetadataDirectory(t, s, "target", "aBc音")[0].(fileInfo).PersistentNodeID(); got != uint64(fresh) || fresh == child {
		t.Fatal("delete/recreate retained old ID")
	}
	if &s.metadata.directories[wide].entries[0] != wideBacking {
		t.Fatal("move/delete/recreate rebuilt unrelated directory")
	}
}

func TestDirectorySnapshotReconcileRolledBackMoveAndInsert(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	source := insertMetadataTestNode(t, s, 1, "source", true)
	target := insertMetadataTestNode(t, s, 1, "target", true)
	child := insertMetadataTestNode(t, s, source, "original", false)
	s.mu.Unlock()
	for _, statement := range []string{
		`UPDATE nodes SET parent=?,name='temporary' WHERE id=?`,
		`INSERT INTO nodes(parent,name,dir,mtime) VALUES(?,'temporary',0,?)`,
	} {
		requireMetadataDirectory(t, s, "source", "original")
		requireMetadataDirectory(t, s, "target")
		s.mu.Lock()
		tx, err := s.db.Begin()
		if err == nil {
			_, err = tx.Exec(statement, target, child)
			rollbackErr := tx.Rollback()
			if err == nil {
				err = rollbackErr
			}
		}
		s.mu.Unlock()
		if err != nil {
			t.Fatal(err)
		}
		requireMetadataDirectory(t, s, "source", "original")
		requireMetadataDirectory(t, s, "target")
	}
}

func TestNFSPreparedDirectoryTracksStoreRevision(t *testing.T) {
	s := newMetadataTestStore(t)
	for _, name := range []string{"wide", "busy"} {
		if err := s.MkdirAll(name, 0700); err != nil {
			t.Fatal(err)
		}
	}
	createMetadataTestFile(t, s, "wide/音.txt")
	createMetadataTestFile(t, s, "busy/other")
	h := nfsserver.New(s, s, false)
	fs, _, err := h.FromHandle(h.ToHandle(s, []string{"wide"}))
	if err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 2; i++ { // first read creates Store snapshot, second prepares NFS.
		if _, err := fs.ReadDir("/wide"); err != nil {
			t.Fatal(err)
		}
	}
	entries, err := fs.ReadDir("/wide")
	if err != nil {
		t.Fatal(err)
	}
	v := h.VerifierFor("/wide", entries)
	if got := h.DataForVerifier("/wide", v); len(got) != 1 {
		t.Fatal("Store revision did not permit prepared continuation")
	}
	createMetadataTestFile(t, s, "busy/unrelated")
	if got := h.DataForVerifier("/wide", v); len(got) != 1 {
		t.Fatal("unrelated namespace update discarded prepared continuation")
	}
	// Unsynced content mutations must invalidate cached READDIRPLUS attributes,
	// even though the names/IDs cookie verifier appropriately stays the same.
	f, err := s.OpenFile("wide/音.txt", os.O_RDWR, 0600)
	if err != nil {
		t.Fatal(err)
	}
	_, writeErr := f.Write([]byte("unsynced data"))
	closeErr := f.Close()
	if writeErr != nil || closeErr != nil {
		t.Fatalf("write=%v close=%v", writeErr, closeErr)
	}
	if got := h.DataForVerifier("/wide", v); got != nil {
		t.Fatal("prepared continuation hid unsynced size/mtime")
	}
	entries, err = fs.ReadDir("/wide")
	if err != nil || entries[0].Size() != 13 {
		t.Fatalf("unsynced attributes: entries=%v err=%v", entries, err)
	}
	if err := s.Rename("wide/音.txt", "busy/moved"); err != nil {
		t.Fatal(err)
	}
	if got := h.DataForVerifier("/wide", v); got != nil {
		t.Fatal("prepared continuation hid cross-directory rename")
	}
	entries, err = fs.ReadDir("/wide")
	if err != nil || len(entries) != 0 || h.VerifierFor("/wide", entries) == v {
		t.Fatalf("renamed listing/verifier: entries=%v err=%v", entries, err)
	}
	// A newly rebuilt Store snapshot is prepared on its next read, when its
	// token can be checked both before and after wrapping.
	entries, err = fs.ReadDir("/wide")
	if err != nil {
		t.Fatal(err)
	}
	// A known empty directory must be a cache hit, distinct from nil (miss).
	if got := h.DataForVerifier("/wide", h.VerifierFor("/wide", entries)); got == nil || len(got) != 0 {
		t.Fatal("empty directory continuation confused cache hit with miss")
	}
	if got := h.DataForVerifier("/unknown", v); got != nil {
		t.Fatal("unknown directory returned a prepared empty listing")
	}
	emptyVerifier := h.VerifierFor("/wide", entries)
	if err := s.Remove("wide"); err != nil {
		t.Fatal(err)
	}
	if err := s.MkdirAll("wide", 0700); err != nil {
		t.Fatal(err)
	}
	if got := h.DataForVerifier("/wide", emptyVerifier); got != nil {
		t.Fatal("deleted/recreated directory reused prepared identity")
	}
}

func BenchmarkDirectory4096UnrelatedUpdates(b *testing.B) {
	for _, global := range []bool{true, false} {
		b.Run(fmt.Sprintf("global=%v", global), func(b *testing.B) {
			s := newMetadataTestStore(b)
			s.mu.Lock()
			wide := insertMetadataTestNode(b, s, 1, "wide", true)
			busy := insertMetadataTestNode(b, s, 1, "busy", true)
			child := insertMetadataTestNode(b, s, busy, "updating", false)
			tx, err := s.db.Begin()
			if err != nil {
				b.Fatal(err)
			}
			for i := 0; i < 4096; i++ {
				if _, err := tx.Exec(`INSERT INTO nodes(parent,name,dir,mtime,complete) VALUES(?,?,0,1,1)`, wide, fmt.Sprintf("f-%04d", i)); err != nil {
					b.Fatal(err)
				}
			}
			if err := tx.Commit(); err != nil {
				b.Fatal(err)
			}
			s.mu.Unlock()
			if _, err := s.ReadDir("wide"); err != nil {
				b.Fatal(err)
			}
			samples := make([]time.Duration, 0, b.N)
			b.ReportAllocs()
			b.ResetTimer()
			for i := 0; i < b.N; i++ {
				s.mu.Lock()
				_, err = s.db.Exec(`UPDATE nodes SET size=size+1 WHERE id=?`, child)
				if global {
					// Model the original global-epoch behavior, including the
					// unavoidable full SQL scan after an unrelated update.
					s.metadata.clearDirectories()
				}
				s.mu.Unlock()
				if err != nil {
					b.Fatal(err)
				}
				start := time.Now()
				entries, err := s.ReadDir("wide")
				samples = append(samples, time.Since(start))
				if err != nil || len(entries) != 4096 {
					b.Fatalf("listing: count=%d err=%v", len(entries), err)
				}
			}
			b.StopTimer()
			sort.Slice(samples, func(i, j int) bool { return samples[i] < samples[j] })
			b.ReportMetric(float64(samples[(len(samples)-1)*95/100].Nanoseconds())/1e6, "ReadDir-P95-ms")
		})
	}
}

func BenchmarkNFSStore4096PreparedContinuation(b *testing.B) {
	s := newMetadataTestStore(b)
	s.mu.Lock()
	wide := insertMetadataTestNode(b, s, 1, "wide", true)
	busy := insertMetadataTestNode(b, s, 1, "busy", true)
	child := insertMetadataTestNode(b, s, busy, "updating", false)
	tx, err := s.db.Begin()
	if err != nil {
		b.Fatal(err)
	}
	for i := 0; i < 4096; i++ {
		if _, err := tx.Exec(`INSERT INTO nodes(parent,name,dir,mtime,complete) VALUES(?,?,0,1,1)`, wide, fmt.Sprintf("f-%04d", i)); err != nil {
			b.Fatal(err)
		}
	}
	if err := tx.Commit(); err != nil {
		b.Fatal(err)
	}
	s.mu.Unlock()
	h := nfsserver.New(s, s, false)
	fs, _, err := h.FromHandle(h.ToHandle(s, []string{"wide"}))
	if err != nil {
		b.Fatal(err)
	}
	for i := 0; i < 2; i++ {
		if _, err := fs.ReadDir("/wide"); err != nil {
			b.Fatal(err)
		}
	}
	entries, err := fs.ReadDir("/wide")
	if err != nil {
		b.Fatal(err)
	}
	v := h.VerifierFor("/wide", entries)
	samples := make([]time.Duration, 0, b.N)
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		s.mu.Lock()
		_, err := s.db.Exec(`UPDATE nodes SET size=size+1 WHERE id=?`, child)
		s.mu.Unlock()
		if err != nil {
			b.Fatal(err)
		}
		start := time.Now()
		entries := h.DataForVerifier("/wide", v)
		samples = append(samples, time.Since(start))
		if len(entries) != 4096 {
			b.Fatal("unrelated update lost prepared Store continuation")
		}
	}
	b.StopTimer()
	sort.Slice(samples, func(i, j int) bool { return samples[i] < samples[j] })
	b.ReportMetric(float64(samples[(len(samples)-1)*95/100].Nanoseconds())/1e6, "continuation-P95-ms")
}

func requireMetadataCacheConsistent(t *testing.T, s *Store) {
	t.Helper()
	count, children := int64(0), int64(0)
	s.metadata.nodes.Range(func(key, value any) bool {
		count++
		node := value.(Node)
		if key.(int64) != node.ID {
			t.Errorf("cached key %v does not match node ID %d", key, node.ID)
		}
		return true
	})
	s.metadata.children.Range(func(key, value any) bool {
		children++
		identity := key.(childIdentity)
		cached, exists := s.metadata.nodes.Load(value.(int64))
		if !exists {
			t.Errorf("child %+v points to absent cached node %v", identity, value)
			return true
		}
		node := cached.(Node)
		if node.Deleted || node.Parent != identity.parent || node.Name != identity.name {
			t.Errorf("child %+v points to incompatible node %+v", identity, node)
		}
		return true
	})
	if count != s.metadata.count.Load() || count > 16384 || count < 0 || children > count {
		t.Fatalf("cache size: nodes=%d children=%d recorded=%d", count, children, s.metadata.count.Load())
	}
}

func TestMetadataCacheCopiesAndCommittedUpdates(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	defer s.mu.Unlock()
	id := insertMetadataTestNode(t, s, 1, "original", false)
	node, err := s.lookup("original")
	if err != nil {
		t.Fatal(err)
	}
	original := *node
	node.Name, node.Size, node.Complete, node.Base.ETag = "uncommitted copy", 99, false, "changed copy"
	if cached, err := s.nodeByID(id); err != nil || *cached != original {
		t.Fatalf("mutating returned Node changed cache: node=%+v err=%v", cached, err)
	}
	cacheHit, err := s.nodeByID(id)
	if err != nil {
		t.Fatal(err)
	}
	cacheHit.Parent, cacheHit.Name, cacheHit.Base.Hash = 99, "changed cache hit", "changed hash"
	if cached, err := s.lookup("original"); err != nil || *cached != original {
		t.Fatalf("mutating a cache-hit Node changed cache: node=%+v err=%v", cached, err)
	}
	base := remote.Version{Exists: true, Size: 23, ModTime: 9, ETag: "updated", Hash: "hash"}
	if _, err := s.db.Exec(`UPDATE nodes SET name='renamed',size=23,mtime=9,generation=4,complete=0,enumerated=0,conflict=1,base=?,refreshed=12,accessed=13 WHERE id=?`, encode(base), id); err != nil {
		t.Fatal(err)
	}
	if _, exists := s.metadata.nodes.Load(id); exists {
		t.Fatal("UPDATE returned before invalidating the cached node")
	}
	if _, exists := s.metadata.children.Load(childIdentity{1, "original"}); exists {
		t.Fatal("UPDATE retained the old name index")
	}
	if _, err := s.lookup("original"); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("old name still resolves: %v", err)
	}
	updated, err := s.lookup("renamed")
	if err != nil {
		t.Fatal(err)
	}
	want := original
	want.Name, want.Size, want.Mtime, want.Generation = "renamed", 23, 9, 4
	want.Complete, want.Enumerated, want.Conflict, want.Base = false, false, true, base
	want.Refreshed, want.Accessed = 12, 13
	if *updated != want {
		t.Fatalf("cached update = %+v; want %+v", *updated, want)
	}
	requireMetadataCacheConsistent(t, s)
}

func TestMetadataCacheRollbackAndStatementAbort(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	defer s.mu.Unlock()
	first := insertMetadataTestNode(t, s, 1, "first", false)
	second := insertMetadataTestNode(t, s, 1, "second", false)
	for _, name := range []string{"first", "second"} {
		if _, err := s.lookup(name); err != nil {
			t.Fatal(err)
		}
	}
	for _, statement := range []string{`UPDATE nodes SET name='temporary',size=99 WHERE id=?`, `DELETE FROM nodes WHERE id=?`} {
		tx, err := s.db.Begin()
		if err != nil {
			t.Fatal(err)
		}
		if _, err := tx.Exec(statement, first); err != nil {
			tx.Rollback()
			t.Fatal(err)
		}
		if _, exists := s.metadata.nodes.Load(first); exists {
			tx.Rollback()
			t.Fatal("transaction mutation did not invalidate its cached row")
		}
		if err := tx.Rollback(); err != nil {
			t.Fatal(err)
		}
		if restored, err := s.lookup("first"); err != nil || restored.ID != first || restored.Size != 17 {
			t.Fatalf("rollback restored stale/wrong data: node=%+v err=%v", restored, err)
		}
		if _, err := s.lookup("temporary"); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("rolled back name remains visible: %v", err)
		}
	}
	// SQLite may invoke hooks for earlier rows before a later unique-name
	// violation aborts the entire statement. Invalidated rows must reload the
	// original durable values, while unaffected rows remain usable.
	if _, err := s.db.Exec(`UPDATE nodes SET name='collision' WHERE id IN (?,?)`, first, second); err == nil {
		t.Fatal("expected unique live-name violation")
	}
	for name, id := range map[string]int64{"first": first, "second": second} {
		if node, err := s.lookup(name); err != nil || node.ID != id {
			t.Fatalf("statement abort lost %q: node=%+v err=%v", name, node, err)
		}
	}
	if _, err := s.lookup("collision"); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("aborted statement leaked name: %v", err)
	}
	requireMetadataCacheConsistent(t, s)
}

func TestMetadataCacheRolledBackInsertAndDeleteRecreate(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	defer s.mu.Unlock()
	tx, err := s.db.Begin()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := tx.Exec(`INSERT INTO nodes(parent,name,dir,mtime) VALUES(1,'phantom',0,1)`); err != nil {
		tx.Rollback()
		t.Fatal(err)
	}
	if err := tx.Rollback(); err != nil {
		t.Fatal(err)
	}
	if _, err := s.lookup("phantom"); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("rolled back insertion visible: %v", err)
	}
	phantom := insertMetadataTestNode(t, s, 1, "phantom", false)
	if node, err := s.lookup("phantom"); err != nil || node.ID != phantom {
		t.Fatalf("prior miss hid subsequent insertion: node=%+v err=%v", node, err)
	}
	for _, physicalDelete := range []bool{false, true} {
		name := fmt.Sprintf("recreated-%v", physicalDelete)
		old := insertMetadataTestNode(t, s, 1, name, false)
		if _, err := s.lookup(name); err != nil {
			t.Fatal(err)
		}
		statement := `UPDATE nodes SET deleted=1 WHERE id=?`
		if physicalDelete {
			statement = `DELETE FROM nodes WHERE id=?`
		}
		if _, err := s.db.Exec(statement, old); err != nil {
			t.Fatal(err)
		}
		if _, err := s.lookup(name); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("deleted name %q resolves: %v", name, err)
		}
		fresh := insertMetadataTestNode(t, s, 1, name, false)
		if fresh == old {
			t.Fatal("deleted identity reused")
		}
		if node, err := s.lookup(name); err != nil || node.ID != fresh {
			t.Fatalf("recreated name resolves old identity: node=%+v err=%v", node, err)
		}
		if _, err := s.pathOf(old); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("old handle resolves recreated name: %v", err)
		}
		if !physicalDelete {
			if _, err := s.nodeByID(old); err != nil {
				t.Fatal(err)
			}
			if _, err := s.db.Exec(`UPDATE nodes SET generation=generation+1 WHERE id=?`, old); err != nil {
				t.Fatal(err)
			}
			if node, err := s.lookup(name); err != nil || node.ID != fresh {
				t.Fatalf("updating tombstone disrupted live replacement: node=%+v err=%v", node, err)
			}
		}
	}
	requireMetadataCacheConsistent(t, s)
}

func TestMetadataCacheDirectoryRenameAndNamespaceMetadata(t *testing.T) {
	s := newMetadataTestStore(t)
	if err := s.MkdirAll("source/sub", 0700); err != nil {
		t.Fatal(err)
	}
	if err := s.MkdirAll("target", 0700); err != nil {
		t.Fatal(err)
	}
	f, err := s.Create("source/sub/file")
	if err != nil {
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
	id, err := s.NodeID("source/sub/file")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.PathForID(id); err != nil {
		t.Fatal(err)
	}
	baseline := time.Unix(100, 0)
	for _, name := range []string{"", "target"} {
		if err := s.Chtimes(name, baseline, baseline); err != nil {
			t.Fatal(err)
		}
		if _, err := s.Stat(name); err != nil {
			t.Fatal(err)
		}
	}
	if err := s.Rename("source", "target/moved"); err != nil {
		t.Fatal(err)
	}
	if current, err := s.NodeID("target/moved/sub/file"); err != nil || current != id {
		t.Fatalf("subtree identity changed: id=%d err=%v want=%d", current, err, id)
	}
	if current, err := s.PathForID(id); err != nil || current != "target/moved/sub/file" {
		t.Fatalf("cached ancestors retained old path: path=%q err=%v", current, err)
	}
	if _, err := s.NodeID("source/sub/file"); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("renamed old subtree still resolves: %v", err)
	}
	for _, name := range []string{"", "target"} {
		info, err := s.Stat(name)
		if err != nil || !info.ModTime().After(baseline) || info.Size() != 0 {
			t.Fatalf("cached parent %q metadata not updated: info=%v err=%v", name, info, err)
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	requireMetadataCacheConsistent(t, s)
}

func TestMetadataCacheHookSurvivesConnectionReplacement(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	defer s.mu.Unlock()
	id := insertMetadataTestNode(t, s, 1, "before-reconnect", false)
	if _, err := s.lookup("before-reconnect"); err != nil {
		t.Fatal(err)
	}
	// Close the idle physical connection without closing Store or its read
	// cache. The next Exec must receive a fresh connection with the same hook.
	s.db.SetMaxIdleConns(0)
	if _, err := s.db.Exec(`UPDATE nodes SET name='after-reconnect',size=42 WHERE id=?`, id); err != nil {
		t.Fatal(err)
	}
	s.db.SetMaxIdleConns(1)
	if _, exists := s.metadata.nodes.Load(id); exists {
		t.Fatal("replacement connection did not invalidate the cached row")
	}
	if _, err := s.lookup("before-reconnect"); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("replacement connection retained old name: %v", err)
	}
	if node, err := s.lookup("after-reconnect"); err != nil || node.ID != id || node.Size != 42 {
		t.Fatalf("replacement connection lost committed update: node=%+v err=%v", node, err)
	}
	requireMetadataCacheConsistent(t, s)
}

func TestMetadataCacheCapacityAndStoreIsolation(t *testing.T) {
	s := newMetadataTestStore(t)
	other := newMetadataTestStore(t)
	other.mu.Lock()
	otherID := insertMetadataTestNode(t, other, 1, "independent", false)
	if _, err := other.lookup("independent"); err != nil {
		other.mu.Unlock()
		t.Fatal(err)
	}
	other.mu.Unlock()
	s.mu.Lock()
	defer s.mu.Unlock()
	tx, err := s.db.Begin()
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	insert, err := tx.Prepare(`INSERT INTO nodes(parent,name,dir,mtime) VALUES(1,?,0,1)`)
	if err != nil {
		t.Fatal(err)
	}
	defer insert.Close()
	ids := make([]int64, 16384+32)
	for index := range ids {
		result, err := insert.Exec(fmt.Sprintf("file-%05d", index))
		if err != nil {
			t.Fatal(err)
		}
		ids[index], err = result.LastInsertId()
		if err != nil {
			t.Fatal(err)
		}
	}
	if err := tx.Commit(); err != nil {
		t.Fatal(err)
	}
	for index, id := range ids {
		if _, err := s.nodeByID(id); err != nil {
			t.Fatal(err)
		}
		if s.metadata.count.Load() > 16384 {
			t.Fatalf("node %d exceeded cache capacity: %d", index, s.metadata.count.Load())
		}
		if index == 16383 || index == 16384 {
			requireMetadataCacheConsistent(t, s)
		}
	}
	requireMetadataCacheConsistent(t, s)
	if node, err := s.lookup("file-00000"); err != nil || node.ID != ids[0] {
		t.Fatalf("entry evicted at capacity did not reload: node=%+v err=%v", node, err)
	}
	if _, err := s.db.Exec(`UPDATE nodes SET name='changed' WHERE id=?`, ids[0]); err != nil {
		t.Fatal(err)
	}
	other.mu.Lock()
	defer other.mu.Unlock()
	if cached, exists := other.metadata.nodes.Load(otherID); !exists || cached.(Node).Name != "independent" {
		t.Fatalf("another Store's hook invalidated this Store: cached=%v exists=%v", cached, exists)
	}
	if node, err := other.lookup("independent"); err != nil || node.ID != otherID {
		t.Fatalf("Store isolation lost identity: node=%+v err=%v", node, err)
	}
	var synchronous int
	if err := s.db.QueryRow(`PRAGMA synchronous`).Scan(&synchronous); err != nil || synchronous != 2 {
		t.Fatalf("SQLite synchronous=%d err=%v; want FULL(2)", synchronous, err)
	}
	var journal string
	if err := s.db.QueryRow(`PRAGMA journal_mode`).Scan(&journal); err != nil || journal != "wal" {
		t.Fatalf("SQLite journal=%q err=%v; want WAL", journal, err)
	}
}

func metadataDirectoryNames(entries []os.FileInfo) []string {
	names := make([]string, len(entries))
	for index, entry := range entries {
		names[index] = entry.Name()
	}
	return names
}

func requireMetadataDirectory(t *testing.T, s *Store, directory string, want ...string) []os.FileInfo {
	t.Helper()
	entries, err := s.ReadDir(directory)
	if err != nil {
		t.Fatal(err)
	}
	if got := metadataDirectoryNames(entries); !reflect.DeepEqual(got, append([]string{}, want...)) {
		t.Fatalf("ReadDir(%q) = %v; want %v", directory, got, want)
	}
	return entries
}

func createMetadataTestFile(t *testing.T, s *Store, name string) {
	t.Helper()
	f, err := s.Create(name)
	if err != nil {
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
}

func TestMetadataCacheDirectorySnapshotsNamespaceChangesAndCopies(t *testing.T) {
	s := newMetadataTestStore(t)
	for _, name := range []string{"source", "target"} {
		if err := s.MkdirAll(name, 0700); err != nil {
			t.Fatal(err)
		}
	}
	createMetadataTestFile(t, s, "source/z")
	createMetadataTestFile(t, s, "source/a")
	first := requireMetadataDirectory(t, s, "source", "a", "z")
	first[0] = nil // The initial SQL result must not alias the saved snapshot.
	warm := requireMetadataDirectory(t, s, "source", "a", "z")
	warm[0], warm[1] = warm[1], warm[0]
	warm[0] = nil // A cache-hit result must also have its own backing slice.
	requireMetadataDirectory(t, s, "source", "a", "z")
	requireMetadataDirectory(t, s, "target")
	createMetadataTestFile(t, s, "source/new")
	requireMetadataDirectory(t, s, "source", "a", "new", "z")
	if err := s.Rename("source/new", "source/b"); err != nil {
		t.Fatal(err)
	}
	requireMetadataDirectory(t, s, "source", "a", "b", "z")
	if err := s.Rename("source/b", "target/moved"); err != nil {
		t.Fatal(err)
	}
	requireMetadataDirectory(t, s, "source", "a", "z")
	requireMetadataDirectory(t, s, "target", "moved")
	old := requireMetadataDirectory(t, s, "source", "a", "z")[0].(fileInfo).node.ID
	if err := s.Remove("source/a"); err != nil {
		t.Fatal(err)
	}
	requireMetadataDirectory(t, s, "source", "z")
	createMetadataTestFile(t, s, "source/a")
	recreated := requireMetadataDirectory(t, s, "source", "a", "z")[0].(fileInfo).node.ID
	if recreated == old {
		t.Fatalf("ReadDir retained deleted identity %d after recreation", old)
	}
	if err := s.Rename("source", "renamed"); err != nil {
		t.Fatal(err)
	}
	requireMetadataDirectory(t, s, "renamed", "a", "z")
	requireMetadataDirectory(t, s, "", "renamed", "target")
	if _, err := s.ReadDir("source"); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("old directory snapshot survived rename: %v", err)
	}
}

func TestMetadataCacheDirectorySnapshotsRollbackAndLRU(t *testing.T) {
	s := newMetadataTestStore(t)
	createMetadataTestFile(t, s, "original")
	id, err := s.NodeID("original")
	if err != nil {
		t.Fatal(err)
	}
	for _, statement := range []string{
		`UPDATE nodes SET name='temporary' WHERE id=?`,
		`UPDATE nodes SET deleted=1 WHERE id=?`,
		`INSERT INTO nodes(parent,name,dir,mtime) VALUES(1,'phantom',0,?)`,
	} {
		requireMetadataDirectory(t, s, "", "original")
		s.mu.Lock()
		previousEpoch := s.metadata.epoch.Load()
		tx, err := s.db.Begin()
		if err == nil {
			_, err = tx.Exec(statement, id)
			if rollbackError := tx.Rollback(); err == nil {
				err = rollbackError
			}
		}
		_, valid := s.metadata.directory(1)
		currentEpoch := s.metadata.epoch.Load()
		s.mu.Unlock()
		if err != nil {
			t.Fatal(err)
		}
		if currentEpoch <= previousEpoch || valid {
			t.Fatalf("rollback left old snapshot valid: epoch %d -> %d, valid=%v", previousEpoch, currentEpoch, valid)
		}
		requireMetadataDirectory(t, s, "", "original")
	}
	// Updating only access time must also discard the snapshot and reload the
	// fresh node value. No namespace change is needed to invalidate the epoch.
	s.mu.Lock()
	_, err = s.db.Exec(`UPDATE nodes SET accessed=123456 WHERE id=?`, id)
	_, valid := s.metadata.directory(1)
	s.mu.Unlock()
	if err != nil || valid {
		t.Fatalf("LRU update retained snapshot: valid=%v err=%v", valid, err)
	}
	entries := requireMetadataDirectory(t, s, "", "original")
	if node := entries[0].(fileInfo).node; node.Accessed != 123456 {
		t.Fatalf("LRU-only update returned stale node: %+v", node)
	}
	// Reads buffer advisory access times without another durable transaction.
	// A later checkpoint publishes them and invalidates the directory epoch.
	f, err := s.OpenFile("original", os.O_RDWR, 0600)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := f.Write([]byte("cached bytes")); err != nil {
		f.Close()
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
	requireMetadataDirectory(t, s, "", "original")
	beforeRead := s.metadata.epoch.Load()
	f, err = s.Open("original")
	if err != nil {
		t.Fatal(err)
	}
	data, readError := io.ReadAll(f)
	closeError := f.Close()
	if readError != nil || closeError != nil || string(data) != "cached bytes" {
		t.Fatalf("cached read: data=%q read=%v close=%v", data, readError, closeError)
	}
	if s.metadata.epoch.Load() != beforeRead {
		t.Fatal("cached file read performed an unnecessary metadata transaction")
	}
	if err := s.Flush(); err != nil {
		t.Fatal(err)
	}
	if s.metadata.epoch.Load() <= beforeRead {
		t.Fatal("checkpoint did not invalidate access-time snapshot")
	}
	requireMetadataDirectory(t, s, "", "original")
}

func TestMetadataCacheDirectorySnapshotCapacity(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	tx, err := s.db.Begin()
	if err != nil {
		s.mu.Unlock()
		t.Fatal(err)
	}
	defer tx.Rollback()
	insert, err := tx.Prepare(`INSERT INTO nodes(parent,name,dir,mtime,complete,enumerated) VALUES(?,?,?,1,1,1)`)
	if err != nil {
		s.mu.Unlock()
		t.Fatal(err)
	}
	defer insert.Close()
	for index := 0; index < 1025; index++ {
		if _, err := insert.Exec(1, fmt.Sprintf("empty-%04d", index), true); err != nil {
			s.mu.Unlock()
			t.Fatal(err)
		}
	}
	wideIDs := make([]int64, 4)
	for index, count := range []int{8192, 8192, 1, 16385} {
		result, err := insert.Exec(1, fmt.Sprintf("wide-%d", index), true)
		if err != nil {
			s.mu.Unlock()
			t.Fatal(err)
		}
		wideIDs[index], err = result.LastInsertId()
		if err != nil {
			s.mu.Unlock()
			t.Fatal(err)
		}
		for child := 0; child < count; child++ {
			if _, err := insert.Exec(wideIDs[index], fmt.Sprintf("file-%05d", child), false); err != nil {
				s.mu.Unlock()
				t.Fatal(err)
			}
		}
	}
	if err := tx.Commit(); err != nil {
		s.mu.Unlock()
		t.Fatal(err)
	}
	s.mu.Unlock()
	checkCapacity := func() {
		t.Helper()
		s.mu.Lock()
		defer s.mu.Unlock()
		entries := 0
		for _, snapshot := range s.metadata.directories {
			entries += len(snapshot.entries)
		}
		if len(s.metadata.directories) > 1024 || entries > 16384 || entries != s.metadata.directoryEntries {
			t.Fatalf("directory cache bounds: dirs=%d entries=%d recorded=%d", len(s.metadata.directories), entries, s.metadata.directoryEntries)
		}
	}
	for index := 0; index < 1025; index++ {
		requireMetadataDirectory(t, s, fmt.Sprintf("empty-%04d", index))
		checkCapacity()
	}
	for index, count := range []int{8192, 8192, 1} {
		entries, err := s.ReadDir(fmt.Sprintf("wide-%d", index))
		if err != nil || len(entries) != count {
			t.Fatalf("wide directory %d: entries=%d want=%d err=%v", index, len(entries), count, err)
		}
		checkCapacity()
	}
	s.mu.Lock()
	_, cached := s.metadata.directory(wideIDs[2])
	entries := s.metadata.directoryEntries
	s.mu.Unlock()
	if !cached || entries != 1 {
		t.Fatalf("entry-capacity reset retained old lists: cached=%v entries=%d", cached, entries)
	}
	// An evicted directory must reload its exact full listing from SQLite.
	if entries, err := s.ReadDir("wide-0"); err != nil || len(entries) != 8192 {
		t.Fatalf("evicted directory did not reload: entries=%d err=%v", len(entries), err)
	}
	checkCapacity()
	if entries, err := s.ReadDir("wide-3"); err != nil || len(entries) != 16385 {
		t.Fatalf("oversized directory listing was truncated: entries=%d err=%v", len(entries), err)
	}
	s.mu.Lock()
	_, oversizedCached := s.metadata.directory(wideIDs[3])
	s.mu.Unlock()
	if oversizedCached {
		t.Fatal("oversized directory exceeded the snapshot entry limit")
	}
	checkCapacity()
}
