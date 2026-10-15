package store

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Sigurd-git/cloudmount/engine/internal/remote"
)

func trimTestCleanFile(t *testing.T, s *Store, name string) *Operation {
	t.Helper()
	o := backgroundTestUpload(t, s, name, name+" cached bytes")
	if err := s.prepareSnapshot(o); err != nil {
		t.Fatal(err)
	}
	if err := s.finishUpload(o, remote.Version{Exists: true, Size: o.Size, Hash: o.Hash}); err != nil {
		t.Fatal(err)
	}
	return o
}

func trimTestLimit(t *testing.T, s *Store) {
	t.Helper()
	s.mu.Lock()
	defer s.mu.Unlock()
	s.opts.CacheBytes = 1
	// Distinct priorities make the first eviction deterministic. The SQLite
	// files alone exceed this test limit; every unprotected candidate is visited.
	if _, err := s.db.Exec(`UPDATE nodes SET accessed=id`); err != nil {
		t.Fatal(err)
	}
}

func TestTrimScansReleaseNamespaceLockAndRevalidateProtection(t *testing.T) {
	for _, scanNumber := range []int64{1, 2} {
		t.Run(fmt.Sprintf("scan-%d", scanNumber), func(t *testing.T) {
			s := newMetadataTestStore(t)
			operations := make(map[string]*Operation)
			for _, name := range []string{"victim", "pinned", "dirty", "inuse", "conflict"} {
				operations[name] = trimTestCleanFile(t, s, name)
			}
			trimTestLimit(t, s)
			entered, release := make(chan struct{}), make(chan struct{})
			var once sync.Once
			t.Cleanup(func() { once.Do(func() { close(release) }) })
			var scans atomic.Int64
			s.opts.Failpoint = func(name string) {
				if name == "before-trim-scan" && scans.Add(1) == scanNumber {
					close(entered)
					<-release
				}
			}
			done := make(chan struct{})
			s.wg.Add(1)
			go func() { defer s.wg.Done(); s.trimCache(); close(done) }()
			select {
			case <-entered:
			case <-time.After(4 * time.Second):
				t.Fatal("trim did not reach the scan barrier")
			}
			// Scan 2 is after victim's unlink: the remaining candidates were
			// captured before these new protection states existed. Conflict in
			// particular lives on Node, so a stale candidate pointer is unsafe.
			type foregroundResult struct {
				err  error
				held io.Closer
			}
			foreground := make(chan foregroundResult, 1)
			s.wg.Add(1)
			go func() {
				defer s.wg.Done()
				var result foregroundResult
				result.err = func() error {
					if err := s.Pin("pinned"); err != nil {
						return err
					}
					f, err := s.OpenFile("dirty", os.O_WRONLY|os.O_TRUNC, 0600)
					if err != nil {
						return err
					}
					_, err = f.Write([]byte("new acknowledged edit"))
					closeErr := f.Close()
					if err != nil {
						return err
					}
					if closeErr != nil {
						return closeErr
					}
					result.held, err = s.Open("inuse")
					if err != nil {
						return err
					}
					s.mu.Lock()
					_, err = s.db.Exec(`UPDATE nodes SET conflict=1 WHERE id=?`, operations["conflict"].Node)
					s.mu.Unlock()
					if err != nil {
						return err
					}
					f, err = s.Create("foreground-created")
					if err != nil {
						return err
					}
					_, err = f.Write([]byte("foreground acknowledged bytes"))
					closeErr = f.Close()
					if err != nil {
						return err
					}
					return closeErr
				}()
				foreground <- result
			}()
			select {
			case result := <-foreground:
				if result.held != nil {
					defer result.held.Close()
				}
				if result.err != nil {
					t.Fatal(result.err)
				}
			case <-time.After(4 * time.Second):
				once.Do(func() { close(release) })
				t.Fatal("foreground pin/edit/open/create blocked behind disk accounting")
			}
			once.Do(func() { close(release) })
			select {
			case <-done:
			case <-time.After(4 * time.Second):
				t.Fatal("trim did not finish")
			}
			if _, err := os.Stat(s.content(operations["victim"].Node)); !os.IsNotExist(err) {
				t.Fatalf("unprotected clean victim was not removed: %v", err)
			}
			for _, name := range []string{"pinned", "dirty", "inuse", "conflict", "foreground-created"} {
				f, err := s.Open(name)
				if err != nil {
					t.Fatal(err)
				}
				data, readErr := io.ReadAll(f)
				f.Close()
				want := name + " cached bytes"
				if name == "dirty" {
					want = "new acknowledged edit"
				} else if name == "foreground-created" {
					want = "foreground acknowledged bytes"
				}
				if readErr != nil || string(data) != want {
					t.Fatalf("new protection state lost %s: data=%q want=%q err=%v", name, data, want, readErr)
				}
			}
		})
	}
}

func TestTrimScanErrorsAreReportedAndStopFurtherEviction(t *testing.T) {
	for _, scanNumber := range []int64{1, 2} {
		t.Run(fmt.Sprintf("scan-%d", scanNumber), func(t *testing.T) {
			s := newMetadataTestStore(t)
			first := trimTestCleanFile(t, s, "first")
			second := trimTestCleanFile(t, s, "second")
			trimTestLimit(t, s)
			var scans atomic.Int64
			var injectionErr error
			s.opts.Failpoint = func(name string) {
				if name == "before-trim-scan" && scans.Add(1) == scanNumber {
					injectionErr = os.Symlink("scan-loop.bin", filepath.Join(s.opts.Path, "content", "scan-loop.bin"))
				}
			}
			s.trimCache()
			if injectionErr != nil {
				t.Fatal(injectionErr)
			}
			s.mu.Lock()
			message := s.lastError
			s.mu.Unlock()
			prefix := "扫描缓存占用失败"
			if scanNumber == 2 {
				prefix = "重新扫描缓存占用失败"
			}
			if !strings.Contains(message, prefix) || !strings.Contains(message, "scan-loop.bin") {
				t.Fatalf("scan error was ignored: %q", message)
			}
			if _, err := os.Stat(s.content(second.Node)); err != nil {
				t.Fatalf("trim continued with unknown used bytes: %v", err)
			}
			_, firstErr := os.Stat(s.content(first.Node))
			if scanNumber == 1 && firstErr != nil || scanNumber == 2 && !os.IsNotExist(firstErr) {
				t.Fatalf("unexpected eviction before failing scan %d: %v", scanNumber, firstErr)
			}
		})
	}
}

func TestTrimRevalidationAndCommitErrorsKeepContent(t *testing.T) {
	for _, failure := range []string{"candidates", "protection", "commit"} {
		t.Run(failure, func(t *testing.T) {
			s := newMetadataTestStore(t)
			o := trimTestCleanFile(t, s, "preserve")
			trimTestLimit(t, s)
			if failure == "commit" {
				backgroundTestCommitHook(t, s, func() int { return 1 })
			} else {
				table := "pins"
				if failure == "candidates" {
					table = "nodes"
				}
				s.mu.Lock()
				_, err := s.db.Exec(`DROP TABLE ` + table)
				s.mu.Unlock()
				if err != nil {
					t.Fatal(err)
				}
			}
			s.trimCache()
			if failure == "commit" {
				backgroundTestCommitHook(t, s, nil)
			}
			s.mu.Lock()
			message := s.lastError
			s.mu.Unlock()
			part := map[string]string{"candidates": "查询缓存淘汰候选失败", "protection": "保护状态失败", "commit": "释放缓存节点"}[failure]
			if !strings.Contains(message, part) {
				t.Fatalf("trim failure was not reported: %q", message)
			}
			if data, err := os.ReadFile(s.content(o.Node)); err != nil || string(data) != "preserve cached bytes" {
				t.Fatalf("failed trim unlinked content: data=%q err=%v", data, err)
			}
		})
	}
}

func TestTrimMetadataCommitPrecedesUnlink(t *testing.T) {
	s := newMetadataTestStore(t)
	o := trimTestCleanFile(t, s, "durability")
	trimTestLimit(t, s)
	var commits atomic.Int64
	var existsAtCommit atomic.Bool
	backgroundTestCommitHook(t, s, func() int {
		if commits.Add(1) == 1 {
			_, err := os.Stat(s.content(o.Node))
			existsAtCommit.Store(err == nil)
		}
		return 0
	})
	s.trimCache()
	if !existsAtCommit.Load() {
		t.Fatal("content was removed before the metadata commit")
	}
	if _, err := os.Stat(s.content(o.Node)); !os.IsNotExist(err) {
		t.Fatalf("committed eviction did not unlink content: %v", err)
	}
	s.mu.Lock()
	n, err := s.nodeByID(o.Node)
	s.mu.Unlock()
	if err != nil || n.Complete {
		t.Fatalf("unlink left a complete metadata claim: node=%+v err=%v", n, err)
	}
}
