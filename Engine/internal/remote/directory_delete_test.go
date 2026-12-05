package remote

import (
	"context"
	"errors"
	"io"
	"net/url"
	"strings"
	"sync"
	"testing"

	"github.com/rclone/rclone/fs/config/obscure"
)

func newDirectoryFixture(t *testing.T) (*davFixture, Backend, string, Version) {
	t.Helper()
	f, b := newDAVFixture(t)
	f.add("parent 空", "", "", true)
	source := "parent 空/empty %"
	f.add(source, "", `W/"dir-v1"`, true)
	version, err := b.Stat(context.Background(), source)
	if err != nil {
		t.Fatal(err)
	}
	return f, b, source, version
}
func directoryDeleter(t *testing.T, b Backend) DirectoryDeleter {
	t.Helper()
	deleter, ok := b.(DirectoryDeleter)
	if !ok {
		t.Fatal("WebDAV did not expose DirectoryDeleter")
	}
	return deleter
}
func reconnectDirectoryFixture(t *testing.T, f *davFixture) Backend {
	t.Helper()
	password, err := obscure.Obscure("test-password")
	if err != nil {
		t.Fatal(err)
	}
	b, err := New(context.Background(), Config{Kind: "webdav", Name: "fixture", Root: "root 空 %", Options: map[string]string{"url": f.server.URL + "/dav", "user": "test-user", "pass": password}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { b.Close() })
	return b
}
func mutationCalls(f *davFixture) []davCall {
	calls, _ := f.snapshot()
	result := []davCall{}
	for _, call := range calls {
		if call.method == "MOVE" || call.method == "DELETE" {
			result = append(result, call)
		}
	}
	return result
}
func assertNoDirectoryDELETE(t *testing.T, f *davFixture) {
	t.Helper()
	for _, call := range mutationCalls(f) {
		if call.method == "DELETE" {
			t.Fatal("DELETE sent after observing protected content or conflict")
		}
	}
}

func TestWebDAVDeleteDirectoryIsolationAndIdempotence(t *testing.T) {
	f, b, source, expected := newDirectoryFixture(t)
	const operationID = "stable-op-1"
	guard, _ := protectedDirectory(source, operationID)
	for i := 0; i < 3; i++ {
		if err := directoryDeleter(t, b).DeleteDirectory(context.Background(), source, &expected, operationID); err != nil {
			t.Fatal(err)
		}
	}
	_, files := f.snapshot()
	if _, exists := files[f.root+"/"+source]; exists {
		t.Fatal("original still exists")
	}
	if _, exists := files[f.root+"/"+guard]; exists {
		t.Fatal("protected directory still exists")
	}
	if _, exists := files[f.root+"/parent 空"]; !exists {
		t.Fatal("parent was removed")
	}
	calls := mutationCalls(f)
	if len(calls) != 2 || calls[0].method != "MOVE" || calls[0].overwrite != "F" || calls[1].method != "DELETE" {
		t.Fatalf("unexpected mutations: %+v", calls)
	}
	destination, err := url.Parse(calls[0].destination)
	if err != nil {
		t.Fatal(err)
	}
	deleted, err := url.Parse(calls[1].uri)
	if err != nil {
		t.Fatal(err)
	}
	if destination.Path != f.root+"/"+guard+"/" || deleted.Path != destination.Path {
		t.Fatalf("deleted original rather than isolated target: %+v", calls)
	}
}

func TestWebDAVDeleteDirectoryProtectedAdditionsRestore(t *testing.T) {
	for _, timing := range []string{"after MOVE", "after first empty list"} {
		t.Run(timing, func(t *testing.T) {
			f, b, source, expected := newDirectoryFixture(t)
			guard, _ := protectedDirectory(source, "addition")
			f.mu.Lock()
			if timing == "after MOVE" {
				f.afterMove = func(_ string, destination string, files map[string]davFile) {
					if destination == f.root+"/"+guard {
						files[destination+"/arrived"] = davFile{data: "keep"}
					}
				}
			} else {
				injected := false
				f.afterList = func(name, depth string, files map[string]davFile) {
					if !injected && name == f.root+"/"+guard && depth == "1" {
						injected = true
						files[name+"/arrived"] = davFile{data: "keep"}
					}
				}
			}
			f.mu.Unlock()
			err := directoryDeleter(t, b).DeleteDirectory(context.Background(), source, &expected, "addition")
			if !errors.Is(err, ErrConflict) {
				t.Fatalf("addition: %v", err)
			}
			assertNoDirectoryDELETE(t, f)
			_, files := f.snapshot()
			if files[f.root+"/"+source+"/arrived"].data != "keep" {
				t.Fatal("arriving content was not restored")
			}
			if _, exists := files[f.root+"/"+guard]; exists {
				t.Fatal("successful restore left a duplicate")
			}
			before := len(mutationCalls(f))
			if err := directoryDeleter(t, b).DeleteDirectory(context.Background(), source, &expected, "addition"); !errors.Is(err, ErrConflict) {
				t.Fatal(err)
			}
			if len(mutationCalls(f)) != before {
				t.Fatal("cancelled operation repeated a MOVE")
			}
		})
	}
}

func TestWebDAVDeleteDirectoryOriginalRecreated(t *testing.T) {
	for _, timing := range []string{"after isolation", "before restore"} {
		t.Run(timing, func(t *testing.T) {
			f, b, source, expected := newDirectoryFixture(t)
			guard, _ := protectedDirectory(source, "occupied")
			originalPath, guardPath := f.root+"/"+source, f.root+"/"+guard
			f.mu.Lock()
			f.afterMove = func(_ string, destination string, files map[string]davFile) {
				if destination != guardPath {
					return
				}
				files[guardPath+"/arrived"] = davFile{data: "protected content"}
				if timing == "after isolation" {
					files[originalPath] = davFile{directory: true}
					files[originalPath+"/new"] = davFile{data: "new original content"}
				}
			}
			if timing == "before restore" {
				f.beforeMove = func(name, _ string, files map[string]davFile) {
					if name == guardPath {
						files[originalPath] = davFile{directory: true}
						files[originalPath+"/new"] = davFile{data: "new original content"}
					}
				}
			}
			f.mu.Unlock()
			if err := directoryDeleter(t, b).DeleteDirectory(context.Background(), source, &expected, "occupied"); !errors.Is(err, ErrConflict) {
				t.Fatal(err)
			}
			assertNoDirectoryDELETE(t, f)
			_, files := f.snapshot()
			if files[originalPath+"/new"].data != "new original content" || files[guardPath+"/arrived"].data != "protected content" {
				t.Fatal("recreated original or protected content was lost")
			}
			before := len(mutationCalls(f))
			fresh := reconnectDirectoryFixture(t, f)
			if err := directoryDeleter(t, fresh).DeleteDirectory(context.Background(), source, &expected, "occupied"); !errors.Is(err, ErrConflict) {
				t.Fatal(err)
			}
			if len(mutationCalls(f)) != before {
				t.Fatal("recovery duplicated the isolated directory")
			}
		})
	}
}

func TestWebDAVDeleteDirectoryLostResponsesAcrossAdapters(t *testing.T) {
	for _, lost := range []string{"isolation MOVE", "protected DELETE", "restore MOVE"} {
		t.Run(lost, func(t *testing.T) {
			f, b, source, expected := newDirectoryFixture(t)
			guard, _ := protectedDirectory(source, "lost-response")
			f.mu.Lock()
			switch lost {
			case "isolation MOVE":
				f.loseMoveFrom = f.root + "/" + source
			case "protected DELETE":
				f.loseDelete = true
			case "restore MOVE":
				f.loseMoveFrom = f.root + "/" + guard
				f.afterMove = func(_ string, destination string, files map[string]davFile) {
					if destination == f.root+"/"+guard {
						files[destination+"/arrived"] = davFile{data: "keep"}
					}
				}
			}
			f.mu.Unlock()
			err := directoryDeleter(t, b).DeleteDirectory(context.Background(), source, &expected, "lost-response")
			if !errors.Is(err, io.EOF) {
				t.Fatalf("lost response cause: %v", err)
			}
			fresh := reconnectDirectoryFixture(t, f)
			err = directoryDeleter(t, fresh).DeleteDirectory(context.Background(), source, &expected, "lost-response")
			if lost == "restore MOVE" {
				if !errors.Is(err, ErrConflict) {
					t.Fatal(err)
				}
				assertNoDirectoryDELETE(t, f)
				_, files := f.snapshot()
				if files[f.root+"/"+source+"/arrived"].data != "keep" {
					t.Fatal("restore recovery lost arriving content")
				}
			} else if err != nil {
				t.Fatal(err)
			}
			calls := mutationCalls(f)
			if len(calls) != 2 {
				t.Fatalf("mutation replay produced a second copy: %+v", calls)
			}
		})
	}
}

func TestWebDAVDeleteDirectoryCompletionDoesNotReisolateNewOriginal(t *testing.T) {
	f, b, source, expected := newDirectoryFixture(t)
	guard, _ := protectedDirectory(source, "finished")
	originalPath := f.root + "/" + source
	f.mu.Lock()
	f.loseDelete = true
	f.afterDelete = func(name string, files map[string]davFile) {
		if name == f.root+"/"+guard {
			files[originalPath] = davFile{directory: true, etag: expected.ETag}
			files[originalPath+"/new"] = davFile{data: "new content"}
		}
	}
	f.mu.Unlock()
	if err := directoryDeleter(t, b).DeleteDirectory(context.Background(), source, &expected, "finished"); !errors.Is(err, io.EOF) {
		t.Fatal(err)
	}
	before := len(mutationCalls(f))
	for _, backend := range []Backend{b, reconnectDirectoryFixture(t, f)} {
		if err := directoryDeleter(t, backend).DeleteDirectory(context.Background(), source, &expected, "finished"); !errors.Is(err, ErrConflict) {
			t.Fatal(err)
		}
	}
	if len(mutationCalls(f)) != before {
		t.Fatal("re-isolated a recreated original after lost DELETE response")
	}
	_, files := f.snapshot()
	if files[originalPath+"/new"].data != "new content" {
		t.Fatal("recreated content lost")
	}
}

func TestWebDAVDeleteDirectoryStrongConditionsRejectLastWindowAddition(t *testing.T) {
	f, b, source, _ := newDirectoryFixture(t)
	f.add(source, "", `"dir-v1"`, true)
	expected, err := b.Stat(context.Background(), source)
	if err != nil {
		t.Fatal(err)
	}
	guard, _ := protectedDirectory(source, "strong")
	guardPath := f.root + "/" + guard
	f.mu.Lock()
	f.beforeDelete = func(name string, files map[string]davFile) {
		if name == guardPath {
			item := files[name]
			item.etag = `"dir-v2"`
			files[name] = item
			files[name+"/arrived"] = davFile{data: "keep"}
		}
	}
	f.mu.Unlock()
	if err := directoryDeleter(t, b).DeleteDirectory(context.Background(), source, &expected, "strong"); !errors.Is(err, ErrConflict) {
		t.Fatal(err)
	}
	_, files := f.snapshot()
	if files[f.root+"/"+source+"/arrived"].data != "keep" {
		t.Fatal("conditional deletion did not restore new content")
	}
	calls := mutationCalls(f)
	if len(calls) != 3 || calls[0].match != `"dir-v1"` || calls[1].method != "DELETE" || calls[1].match != `"dir-v1"` || calls[2].match != `"dir-v2"` {
		t.Fatalf("missing strong conditions or unsafe retry: %+v", calls)
	}
}

func TestWebDAVDeleteDirectoryBaselineAndGuardValidation(t *testing.T) {
	for _, scenario := range []string{"nonempty original", "stale baseline", "guard collision", "file guard", "invalid ID", "root", "reserved name", "operation reused"} {
		t.Run(scenario, func(t *testing.T) {
			f, b, source, expected := newDirectoryFixture(t)
			id := "validation"
			guard, _ := protectedDirectory(source, id)
			switch scenario {
			case "nonempty original":
				f.add(source+"/existing", "keep", "", false)
			case "stale baseline":
				expected.ETag = `W/"stale"`
			case "guard collision":
				f.add(guard, "", `W/"other"`, true)
			case "file guard":
				f.add(guard, "keep", "", false)
			case "invalid ID":
				id = "../escape"
			case "root":
				source = ""
			case "reserved name":
				source = "parent 空/.harborleaf-delete-other"
			case "operation reused":
				if err := directoryDeleter(t, b).DeleteDirectory(context.Background(), source, &expected, id); err != nil {
					t.Fatal(err)
				}
				f.add("other", "", expected.ETag, true)
				source = "other"
			}
			before := len(mutationCalls(f))
			if err := directoryDeleter(t, b).DeleteDirectory(context.Background(), source, &expected, id); err == nil {
				t.Fatal("unsafe directory deletion accepted")
			}
			if len(mutationCalls(f)) != before {
				t.Fatal("validation failure issued a mutation")
			}
		})
	}
}

func TestProtectedDirectoryUsesStableSiblingName(t *testing.T) {
	got, err := protectedDirectory("parent 空/dir %", "550e8400-e29b-41d4-a716-446655440000")
	if err != nil || got != "parent 空/.harborleaf-delete-550e8400-e29b-41d4-a716-446655440000" {
		t.Fatalf("guard: %q %v", got, err)
	}
	if strings.Contains(got, "dir %/") {
		t.Fatal("guard was placed inside the deleted directory")
	}
}

func TestWebDAVDeleteDirectoryConcurrentSameOperation(t *testing.T) {
	f, b, source, expected := newDirectoryFixture(t)
	var workers sync.WaitGroup
	results := make(chan error, 8)
	for i := 0; i < 8; i++ {
		workers.Add(1)
		go func() {
			defer workers.Done()
			results <- directoryDeleter(t, b).DeleteDirectory(context.Background(), source, &expected, "shared-op")
		}()
	}
	workers.Wait()
	close(results)
	for err := range results {
		if err != nil {
			t.Error(err)
		}
	}
	if calls := mutationCalls(f); len(calls) != 2 {
		t.Fatalf("same-ID concurrent calls repeated mutations: %+v", calls)
	}
}
