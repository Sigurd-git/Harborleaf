package remote

import (
	"bytes"
	"context"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"path"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/rclone/rclone/fs/config/obscure"
)

type davFile struct {
	data      string
	directory bool
	etag      string
}
type davCall struct{ method, uri, match, none, destination, overwrite, depth, rangeHeader, tagged string }
type davFixture struct {
	mu                                                          sync.Mutex
	files                                                       map[string]davFile
	calls                                                       []davCall
	ignoreConditions, ignoreRange, losePUT, weak                bool
	server                                                      *httptest.Server
	root                                                        string
	afterMove                                                   func(string, string, map[string]davFile)
	beforeMove                                                  func(string, string, map[string]davFile)
	afterList                                                   func(string, string, map[string]davFile)
	beforeDelete                                                func(string, map[string]davFile)
	afterDelete                                                 func(string, map[string]davFile)
	loseMoveFrom                                                string
	loseDelete                                                  bool
	headerETagBackslashQuoted, xmlETagUnquoted, omitPutModified bool
	ignoreTaggedConditions                                      bool
	rejectMoveReplace                                           bool
	afterPut                                                    func(string, map[string]davFile)
}

func (f *davFixture) taggedConditionMatches(value string) bool {
	if value == "" || f.ignoreConditions || f.ignoreTaggedConditions {
		return true
	}
	end := strings.Index(value, ">")
	if !strings.HasPrefix(value, "<") || end < 1 {
		return false
	}
	target, err := url.Parse(value[1:end])
	if err != nil {
		return false
	}
	condition := strings.TrimSpace(value[end+1:])
	if !strings.HasPrefix(condition, "([") || !strings.HasSuffix(condition, "])") {
		return false
	}
	file, exists := f.files[strings.TrimSuffix(target.Path, "/")]
	return exists && file.etag == condition[2:len(condition)-2]
}

func (f *davFixture) headerETag(value string) string {
	if f.headerETagBackslashQuoted {
		return strings.ReplaceAll(value, `"`, `\"`)
	}
	return value
}

func xmlText(value string) string {
	var result bytes.Buffer
	_ = xml.EscapeText(&result, []byte(value))
	return result.String()
}
func (f *davFixture) serve(w http.ResponseWriter, r *http.Request) {
	user, password, _ := r.BasicAuth()
	if user != "test-user" || password != "test-password" {
		http.Error(w, "test-password: auth refused", 401)
		return
	}
	data, readErr := io.ReadAll(r.Body)
	if readErr != nil {
		http.Error(w, "bad body", 400)
		return
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, davCall{r.Method, r.RequestURI, r.Header.Get("If-Match"), r.Header.Get("If-None-Match"), r.Header.Get("Destination"), r.Header.Get("Overwrite"), r.Header.Get("Depth"), r.Header.Get("Range"), r.Header.Get("If")})
	name := strings.TrimSuffix(r.URL.Path, "/")
	if r.Method == "DELETE" && f.beforeDelete != nil {
		f.beforeDelete(name, f.files)
	}
	file, exists := f.files[name]
	if r.Method != "MOVE" && !f.taggedConditionMatches(r.Header.Get("If")) {
		w.WriteHeader(412)
		return
	}
	if !f.ignoreConditions {
		if match := r.Header.Get("If-Match"); match != "" && (!exists || match != file.etag) {
			w.WriteHeader(412)
			return
		}
		if r.Header.Get("If-None-Match") == "*" && exists {
			if r.Method == "HEAD" || r.Method == "GET" {
				w.WriteHeader(304)
			} else {
				w.WriteHeader(412)
			}
			return
		}
	}
	switch r.Method {
	case "HEAD":
		if !exists {
			w.WriteHeader(404)
			return
		}
		w.Header().Set("ETag", f.headerETag(file.etag))
	case "PROPFIND":
		if !exists {
			w.WriteHeader(404)
			return
		}
		w.Header().Set("Content-Type", "application/xml")
		w.WriteHeader(207)
		fmt.Fprint(w, `<d:multistatus xmlns:d="DAV:">`)
		for key, item := range f.files {
			if key != name && (r.Header.Get("Depth") != "1" || path.Dir(key) != name) {
				continue
			}
			u := url.URL{Path: key}
			if item.directory {
				u.Path += "/"
			}
			resourceType := ""
			if item.directory {
				resourceType = "<d:collection/>"
			}
			etag := item.etag
			if f.xmlETagUnquoted && strongETag(etag) {
				etag = etag[1 : len(etag)-1]
			}
			fmt.Fprintf(w, `<d:response><d:href>%s</d:href><d:propstat><d:prop><d:resourcetype>%s</d:resourcetype><d:getcontentlength>%d</d:getcontentlength><d:getlastmodified>Wed, 14 Oct 2026 12:00:00 GMT</d:getlastmodified><d:getetag>%s</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat><d:propstat><d:prop><d:getetag>ignored</d:getetag></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat></d:response>`, xmlText(u.EscapedPath()), resourceType, len(item.data), xmlText(etag))
		}
		fmt.Fprint(w, `</d:multistatus>`)
		if f.afterList != nil {
			f.afterList(name, r.Header.Get("Depth"), f.files)
		}
	case "GET":
		if !exists {
			w.WriteHeader(404)
			return
		}
		w.Header().Set("ETag", f.headerETag(file.etag))
		body := file.data
		if value := r.Header.Get("Range"); value != "" && !f.ignoreRange {
			var start, end int
			if strings.HasSuffix(value, "-") {
				fmt.Sscanf(value, "bytes=%d-", &start)
				end = len(body) - 1
			} else {
				fmt.Sscanf(value, "bytes=%d-%d", &start, &end)
			}
			if start >= len(body) {
				w.WriteHeader(416)
				return
			}
			if end >= len(body) {
				end = len(body) - 1
			}
			w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, end, len(body)))
			w.WriteHeader(206)
			body = body[start : end+1]
		}
		fmt.Fprint(w, body)
	case "PUT":
		if _, exists := f.files[path.Dir(name)]; !exists {
			w.WriteHeader(409)
			return
		}
		etag := `"new-version"`
		if f.weak {
			etag = `W/"new-version"`
		}
		f.files[name] = davFile{data: string(data), etag: etag}
		if f.afterPut != nil {
			f.afterPut(name, f.files)
		}
		if f.losePUT {
			connection, _, err := w.(http.Hijacker).Hijack()
			if err == nil {
				connection.Close()
			}
			return
		}
		w.Header().Set("ETag", f.headerETag(etag))
		if !f.omitPutModified {
			w.Header().Set("Last-Modified", "Wed, 14 Oct 2026 12:00:00 GMT")
		}
		w.WriteHeader(201)
	case "DELETE":
		if !exists {
			w.WriteHeader(404)
			return
		}
		for key := range f.files {
			if key == name || strings.HasPrefix(key, name+"/") {
				delete(f.files, key)
			}
		}
		if f.afterDelete != nil {
			f.afterDelete(name, f.files)
		}
		if f.loseDelete {
			f.loseDelete = false
			connection, _, err := w.(http.Hijacker).Hijack()
			if err == nil {
				connection.Close()
			}
			return
		}
		w.WriteHeader(204)
	case "MKCOL":
		if exists {
			w.WriteHeader(405)
			return
		}
		if _, exists := f.files[path.Dir(name)]; !exists {
			w.WriteHeader(409)
			return
		}
		f.files[name] = davFile{directory: true}
		w.WriteHeader(201)
	case "MOVE":
		if !exists {
			w.WriteHeader(404)
			return
		}
		destination, err := url.Parse(r.Header.Get("Destination"))
		if err != nil {
			w.WriteHeader(400)
			return
		}
		dest := strings.TrimSuffix(destination.Path, "/")
		if f.beforeMove != nil {
			f.beforeMove(name, dest, f.files)
		}
		if !f.taggedConditionMatches(r.Header.Get("If")) {
			w.WriteHeader(412)
			return
		}
		if _, exists := f.files[dest]; exists && f.rejectMoveReplace {
			// Cloudreve 4 ignores Overwrite and cannot rename onto a taken name.
			w.WriteHeader(405)
			return
		}
		if _, exists := f.files[dest]; exists && r.Header.Get("Overwrite") == "F" {
			w.WriteHeader(412)
			return
		}
		moved := map[string]davFile{}
		for key, item := range f.files {
			if key == name || strings.HasPrefix(key, name+"/") {
				delete(f.files, key)
				moved[dest+strings.TrimPrefix(key, name)] = item
			}
		}
		for key, item := range moved {
			f.files[key] = item
		}
		if f.afterMove != nil {
			f.afterMove(name, dest, f.files)
		}
		if f.loseMoveFrom == name {
			f.loseMoveFrom = ""
			connection, _, err := w.(http.Hijacker).Hijack()
			if err == nil {
				connection.Close()
			}
			return
		}
		w.WriteHeader(201)
	default:
		w.WriteHeader(405)
	}
}
func newDAVFixture(t *testing.T) (*davFixture, Backend) {
	t.Helper()
	return newDAVFixtureWithOptions(t, nil)
}
func newDAVFixtureWithOptions(t *testing.T, overrides map[string]string) (*davFixture, Backend) {
	t.Helper()
	f := &davFixture{root: "/dav/root 空 %", files: map[string]davFile{}}
	f.files[f.root] = davFile{directory: true}
	f.server = httptest.NewServer(http.HandlerFunc(f.serve))
	t.Cleanup(f.server.Close)
	return f, connectDAVFixture(t, f, overrides)
}
func connectDAVFixture(t *testing.T, f *davFixture, overrides map[string]string) Backend {
	t.Helper()
	password, err := obscure.Obscure("test-password")
	if err != nil {
		t.Fatal(err)
	}
	options := map[string]string{"type": "webdav", "url": f.server.URL + "/dav", "user": "test-user", "pass": password}
	for key, value := range overrides {
		options[key] = value
	}
	b, err := New(context.Background(), Config{Kind: "webdav", Name: "fixture", Root: "/root 空 %", Options: options})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { b.Close() })
	return b
}
func (f *davFixture) add(name, data, etag string, directory bool) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.files[f.root+"/"+name] = davFile{data, directory, etag}
}
func (f *davFixture) snapshot() ([]davCall, map[string]davFile) {
	f.mu.Lock()
	defer f.mu.Unlock()
	files := map[string]davFile{}
	for key, value := range f.files {
		files[key] = value
	}
	return append([]davCall(nil), f.calls...), files
}
func readRemote(t *testing.T, b Backend, name string, offset, length int64) string {
	t.Helper()
	reader, err := b.Open(context.Background(), name, offset, length)
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()
	data, err := io.ReadAll(reader)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func TestWebDAVPathsAndProperties(t *testing.T) {
	f, b := newDAVFixture(t)
	name := "文件 space %2F #?.txt"
	f.add(name, "0123456789", `"v1"`, false)
	f.add("子目录", "", "", true)
	if b.Conditional() {
		t.Fatal("unverified backend claimed CAS")
	}
	entries, err := b.List(context.Background(), "")
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 2 || entries[0].Path != "子目录" || !entries[0].IsDir || entries[1].Path != name || entries[1].Size != 10 || entries[1].ETag != `"v1"` || entries[1].Hash != "" || entries[1].ModTime == 0 {
		t.Fatalf("unexpected entries: %#v", entries)
	}
	if !b.Conditional() {
		t.Fatal("HEAD rejection did not establish conditions")
	}
	version, err := b.Stat(context.Background(), name)
	if err != nil || version.Size != 10 {
		t.Fatalf("stat: %+v %v", version, err)
	}
	if value := readRemote(t, b, name, 2, 4); value != "2345" {
		t.Fatal(value)
	}
	calls, _ := f.snapshot()
	expected := "/dav/root%20%E7%A9%BA%20%25/%E6%96%87%E4%BB%B6%20space%20%252F%20%23%3F.txt"
	var probes int
	for _, call := range calls {
		if call.method == "GET" && call.uri != expected {
			t.Fatalf("path encoded incorrectly: %s", call.uri)
		}
		if call.method == "HEAD" {
			probes++
		}
	}
	if probes != 2 {
		t.Fatalf("probed %d times", probes)
	}
}

func TestWebDAVRangeIgnored(t *testing.T) {
	f, b := newDAVFixture(t)
	f.ignoreRange = true
	f.add("file", "0123456789", "", false)
	for _, test := range []struct {
		offset, length int64
		want           string
	}{{3, 4, "3456"}, {3, -1, "3456789"}, {20, 4, ""}, {0, 0, ""}, {0, 100, "0123456789"}} {
		t.Run(fmt.Sprintf("%d/%d", test.offset, test.length), func(t *testing.T) {
			if got := readRemote(t, b, "file", test.offset, test.length); got != test.want {
				t.Fatalf("got %q want %q", got, test.want)
			}
		})
	}
	if _, err := b.Open(context.Background(), "file", -1, 1); err == nil {
		t.Fatal("negative offset accepted")
	}
}

func TestWebDAVConditionalMutations(t *testing.T) {
	f, b := newDAVFixture(t)
	f.add("file", "old", `"v1"`, false)
	ctx := context.Background()
	version, err := b.Stat(ctx, "file")
	if err != nil {
		t.Fatal(err)
	}
	stale := version
	stale.ETag = `"stale"`
	if _, err := b.Put(ctx, "file", strings.NewReader("overwrite"), 9, &stale); !errors.Is(err, ErrConflict) {
		t.Fatalf("stale PUT: %v", err)
	}
	if _, err := b.Put(ctx, "file", strings.NewReader("overwrite"), 9, &Version{Exists: false}); !errors.Is(err, ErrConflict) {
		t.Fatalf("create conflict: %v", err)
	}
	updated, err := b.Put(ctx, "file", strings.NewReader("new"), 3, &version)
	if err != nil || updated.ETag != `"new-version"` || updated.Size != 3 {
		t.Fatalf("PUT: %+v %v", updated, err)
	}
	if err := b.Delete(ctx, "file", &stale); !errors.Is(err, ErrConflict) {
		t.Fatalf("stale DELETE: %v", err)
	}
	if err := b.Delete(ctx, "file", &updated); err != nil {
		t.Fatal(err)
	}
	if _, err := b.Put(ctx, "created", strings.NewReader("create"), 6, &Version{Exists: false}); err != nil {
		t.Fatal(err)
	}
	calls, files := f.snapshot()
	if _, exists := files[f.root+"/file"]; exists {
		t.Fatal("DELETE did not commit")
	}
	puts := 0
	deletes := 0
	for _, call := range calls {
		if call.method == "PUT" {
			puts++
			if call.match == "" && call.none != "*" {
				t.Fatal("conditional PUT lost its header")
			}
		}
		if call.method == "DELETE" {
			deletes++
			if call.match == "" {
				t.Fatal("conditional DELETE lost its header")
			}
		}
	}
	if puts != 4 || deletes != 2 {
		t.Fatalf("mutations retried: PUT %d DELETE %d", puts, deletes)
	}
}

func TestWebDAVWeakAndIgnoredConditions(t *testing.T) {
	t.Run("weak", func(t *testing.T) {
		f, b := newDAVFixture(t)
		f.weak = true
		f.add("file", "old", `W/"weak"`, false)
		version, err := b.Stat(context.Background(), "file")
		if err != nil {
			t.Fatal(err)
		}
		if b.Conditional() {
			t.Fatal("weak etag claimed CAS")
		}
		if _, err := b.Put(context.Background(), "file", strings.NewReader("new"), 3, &version); err != nil {
			t.Fatal(err)
		}
		calls, _ := f.snapshot()
		for _, call := range calls {
			if call.method == "HEAD" || call.match != "" {
				t.Fatal("weak etag used as a condition")
			}
		}
	})
	t.Run("ignored", func(t *testing.T) {
		f, b := newDAVFixture(t)
		f.ignoreConditions = true
		f.add("file", "old", `"v1"`, false)
		version, err := b.Stat(context.Background(), "file")
		if err != nil {
			t.Fatal(err)
		}
		if b.Conditional() {
			t.Fatal("ignoring server claimed CAS")
		}
		if _, err := b.Put(context.Background(), "file", strings.NewReader("bad"), 3, &version); !errors.Is(err, ErrUnsupported) {
			t.Fatalf("ignored condition: %v", err)
		}
		if _, err := b.Put(context.Background(), "new", strings.NewReader("bad"), 3, &Version{}); !errors.Is(err, ErrUnsupported) {
			t.Fatalf("ignored create: %v", err)
		}
		calls, files := f.snapshot()
		if files[f.root+"/file"].data != "old" {
			t.Fatal("overwrote on ignoring server")
		}
		for _, call := range calls {
			if call.method == "PUT" {
				t.Fatal("PUT sent to ignoring server")
			}
		}
	})
}

func TestWebDAVDirectoriesAndMove(t *testing.T) {
	f, b := newDAVFixture(t)
	ctx := context.Background()
	if err := b.Mkdir(ctx, "dir 空"); err != nil {
		t.Fatal(err)
	}
	if err := b.Mkdir(ctx, "dir 空"); err != nil {
		t.Fatalf("existing directory: %v", err)
	}
	f.add("dir 空/file", "keep", `"v1"`, false)
	if err := b.Move(ctx, "dir 空", "renamed %", nil); err != nil {
		t.Fatal(err)
	}
	if got := readRemote(t, b, "renamed %/file", 0, -1); got != "keep" {
		t.Fatal(got)
	}
	if err := b.Delete(ctx, "renamed %", nil); !errors.Is(err, ErrUnsupported) {
		t.Fatalf("directory DELETE: %v", err)
	}
	f.add("existing", "do not replace", "", false)
	if err := b.Move(ctx, "renamed %/file", "existing", nil); !errors.Is(err, ErrConflict) {
		t.Fatalf("move overwrote target: %v", err)
	}
	calls, files := f.snapshot()
	if files[f.root+"/existing"].data != "do not replace" {
		t.Fatal("destination changed")
	}
	for _, call := range calls {
		if call.method == "DELETE" {
			t.Fatal("recursive DELETE sent")
		}
		if call.method == "MOVE" && call.overwrite != "F" {
			t.Fatal("unsafe destination overwrite")
		}
		if call.method == "MOVE" && strings.Contains(call.destination, "renamed") && !strings.Contains(call.destination, "renamed%20%25") {
			t.Fatalf("bad destination: %s", call.destination)
		}
	}
}

func TestWebDAVErrorsAndLostResponse(t *testing.T) {
	t.Run("status", func(t *testing.T) {
		f, b := newDAVFixture(t)
		ctx := context.Background()
		if _, err := b.Stat(ctx, "missing"); !errors.Is(err, ErrNotFound) {
			t.Fatalf("404: %v", err)
		}
		if _, err := b.Put(ctx, "missing-parent/file", strings.NewReader("x"), 1, nil); !errors.Is(err, ErrConflict) {
			t.Fatalf("409: %v", err)
		}
		bad, err := New(ctx, Config{Kind: "webdav", Name: "auth", Options: map[string]string{"url": f.server.URL, "user": "invalid"}})
		if err != nil {
			t.Fatal(err)
		}
		defer bad.Close()
		_, err = bad.Stat(ctx, "")
		if err == nil || !strings.Contains(err.Error(), "401") || strings.Contains(err.Error(), "test-password") {
			t.Fatalf("401 not sanitized: %v", err)
		}
	})
	t.Run("committed PUT without response", func(t *testing.T) {
		f, b := newDAVFixture(t)
		f.losePUT = true
		_, err := b.Put(context.Background(), "file", strings.NewReader("committed"), 9, &Version{})
		if !errors.Is(err, ErrOffline) || !errors.Is(err, io.EOF) {
			t.Fatalf("lost response: %v", err)
		}
		calls, files := f.snapshot()
		if files[f.root+"/file"].data != "committed" {
			t.Fatal("fixture did not commit")
		}
		puts := 0
		for _, call := range calls {
			if call.method == "PUT" {
				puts++
			}
		}
		if puts != 1 {
			t.Fatalf("ambiguous PUT retried %d times", puts)
		}
	})
}

func TestWebDAVHrefContainment(t *testing.T) {
	_, backend := newDAVFixture(t)
	b := backend.(*webDAV)
	requested, _ := b.target("dir", true)
	for _, href := range []string{"/outside/file", "/dav/root%20%E7%A9%BA%20%25/%2e%2e/outside", "../../outside", "http://other.invalid/dav/root%20%E7%A9%BA%20%25/file", "/dav/root%20%E7%A9%BA%20%25/file%2Fchild", "/dav/root%20%E7%A9%BA%20%25evil/file", "/dav/root%20%E7%A9%BA%20%25/file?token=secret"} {
		if _, err := b.hrefPath(href, requested); err == nil {
			t.Errorf("accepted escaping href %q", href)
		}
	}
	for _, test := range []struct{ href, want string }{{"../literal%252F", ""}, {"child%20%E7%A9%BA%25", "dir/child 空%"}, {"/dav/root%20%E7%A9%BA%20%25/literal%252F", "literal%2F"}} {
		got, err := b.hrefPath(test.href, requested)
		if test.want == "" {
			if err == nil {
				t.Fatal("dot path accepted")
			}
			continue
		}
		if err != nil || got != test.want {
			t.Fatalf("href %q: %q %v", test.href, got, err)
		}
	}
}

func TestWebDAVURLBaseEncoding(t *testing.T) {
	for _, root := range []string{"根 空%20", "/根 空%20"} {
		b, err := New(context.Background(), Config{Kind: "webdav", Name: "test", Root: root, Options: map[string]string{"url": "https://example.invalid/base%20space/%25%E7%A9%BA"}})
		if err != nil {
			t.Fatal(err)
		}
		defer b.Close()
		target, err := b.(*webDAV).target("x%2F/子 #?.txt", false)
		if err != nil {
			t.Fatal(err)
		}
		if got, want := target.EscapedPath(), "/base%20space/%25%E7%A9%BA/%E6%A0%B9%20%E7%A9%BA%2520/x%252F/%E5%AD%90%20%23%3F.txt"; got != want {
			t.Fatalf("got %s want %s", got, want)
		}
	}
}

func TestWebDAVRetryTimeoutAndNoMutationReplay(t *testing.T) {
	var attempts atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		attempts.Add(1)
		if r.Method == "PUT" {
			io.Copy(io.Discard, r.Body)
			w.WriteHeader(503)
			return
		}
		if attempts.Load() < 3 {
			w.Header().Set("Retry-After", "0")
			w.WriteHeader(503)
			return
		}
		fmt.Fprint(w, "ok")
	}))
	defer server.Close()
	b, err := New(context.Background(), Config{Kind: "webdav", Name: "retry", Options: map[string]string{"url": server.URL}})
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	if got := readRemote(t, b, "file", 0, -1); got != "ok" || attempts.Load() != 3 {
		t.Fatalf("retry result %q attempts %d", got, attempts.Load())
	}
	attempts.Store(0)
	if _, err := b.Put(context.Background(), "file", strings.NewReader("x"), 1, nil); !errors.Is(err, ErrOffline) || attempts.Load() != 1 {
		t.Fatalf("PUT replay: %v (%d)", err, attempts.Load())
	}
	attempts.Store(0)
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	if _, err := b.Open(ctx, "file", 0, -1); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("backoff cancellation: %v", err)
	}
}

func TestWebDAVBodyTimeoutAndTruncation(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/slow" {
			w.WriteHeader(200)
			w.(http.Flusher).Flush()
			<-r.Context().Done()
			return
		}
		w.Header().Set("Content-Length", "20")
		fmt.Fprint(w, "short")
		w.(http.Flusher).Flush()
		connection, _, err := w.(http.Hijacker).Hijack()
		if err == nil {
			connection.Close()
		}
	}))
	defer server.Close()
	for _, name := range []string{"slow", "truncated"} {
		timeout := "2s"
		if name == "slow" {
			timeout = "50ms"
		}
		b, err := New(context.Background(), Config{Kind: "webdav", Name: "timeout", Options: map[string]string{"url": server.URL, "timeout": timeout}})
		if err != nil {
			t.Fatal(err)
		}
		defer b.Close()
		reader, err := b.Open(context.Background(), name, 0, -1)
		if err != nil {
			t.Fatal(err)
		}
		_, err = io.ReadAll(reader)
		reader.Close()
		if !errors.Is(err, ErrOffline) {
			t.Fatalf("%s: %v", name, err)
		}
		if name == "truncated" && !errors.Is(err, io.ErrUnexpectedEOF) {
			t.Fatalf("truncation cause lost: %v", err)
		}
	}
}

func TestWebDAVParallelTransfersAndReuse(t *testing.T) {
	var connections atomic.Int32
	var simultaneous atomic.Int32
	allEntered := make(chan struct{})
	release := make(chan struct{})
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/parallel" {
			if simultaneous.Add(1) == 8 {
				close(allEntered)
			}
			<-release
		}
		fmt.Fprint(w, "ok")
	}))
	server.Config.ConnState = func(_ net.Conn, state http.ConnState) {
		if state == http.StateNew {
			connections.Add(1)
		}
	}
	server.Start()
	defer server.Close()
	b, err := New(context.Background(), Config{Kind: "webdav", Name: "pool", Options: map[string]string{"url": server.URL}})
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	for i := 0; i < 5; i++ {
		readRemote(t, b, "healthy", 0, -1)
	}
	if connections.Load() != 1 {
		t.Fatalf("healthy requests did not reuse connection: %d", connections.Load())
	}
	var group sync.WaitGroup
	errs := make(chan error, 8)
	for i := 0; i < 8; i++ {
		group.Add(1)
		go func() {
			defer group.Done()
			reader, err := b.Open(context.Background(), "parallel", 0, -1)
			if err == nil {
				_, err = io.ReadAll(reader)
				reader.Close()
			}
			errs <- err
		}()
	}
	select {
	case <-allEntered:
	case <-time.After(2 * time.Second):
		t.Error("pool did not admit eight transfers")
	}
	close(release)
	group.Wait()
	close(errs)
	for err := range errs {
		if err != nil {
			t.Error(err)
		}
	}
}

func TestWebDAVTLSVerificationAndInvalidRange(t *testing.T) {
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { fmt.Fprint(w, "should not reach") }))
	defer server.Close()
	b, err := New(context.Background(), Config{Kind: "webdav", Name: "tls", Options: map[string]string{"url": server.URL}})
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	if _, err := b.Open(context.Background(), "file", 0, -1); err == nil {
		t.Fatal("accepted untrusted TLS certificate")
	}
	if _, err := b.Open(context.Background(), "file", int64(^uint64(0)>>1), 10); err == nil {
		t.Fatal("overflowing range accepted")
	}
	if _, err := New(context.Background(), Config{Kind: "webdav", Name: "tls", Options: map[string]string{"url": server.URL, "no_check_certificate": "true"}}); err == nil {
		t.Fatal("accepted TLS bypass")
	}
}

func TestWebDAVInvalidPartialRange(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Range", "bytes 0-2/5")
		w.WriteHeader(206)
		fmt.Fprint(w, "abc")
	}))
	defer server.Close()
	b, err := New(context.Background(), Config{Kind: "webdav", Name: "range", Options: map[string]string{"url": server.URL}})
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	if _, err := b.Open(context.Background(), "file", 2, 3); err == nil {
		t.Fatal("accepted wrong-offset partial response")
	}
}

func TestWebDAVConditionProbeFallback(t *testing.T) {
	var probes atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == "HEAD" {
			w.WriteHeader(405)
			return
		}
		if r.Header.Get("If-Match") != "" || r.Header.Get("If-None-Match") != "" {
			probes.Add(1)
			if r.Header.Get("Depth") != "0" {
				t.Error("probe did not limit PROPFIND depth")
			}
			w.WriteHeader(412)
			return
		}
		w.WriteHeader(207)
		fmt.Fprint(w, `<d:multistatus xmlns:d="DAV:"><d:response><d:href>/file</d:href><d:propstat><d:prop><d:getetag>"v1"</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>`)
	}))
	defer server.Close()
	b, err := New(context.Background(), Config{Kind: "webdav", Name: "probe", Options: map[string]string{"url": server.URL}})
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	if _, err := b.Stat(context.Background(), "file"); err != nil {
		t.Fatal(err)
	}
	if !b.Conditional() || probes.Load() != 2 {
		t.Fatalf("fallback probe: conditional %v probes %d", b.Conditional(), probes.Load())
	}
}

func TestWebDAVStreamingPUT(t *testing.T) {
	started := make(chan struct{})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == "HEAD" {
			if r.Header.Get("If-None-Match") == "*" {
				w.WriteHeader(304)
			} else {
				w.WriteHeader(412)
			}
			return
		}
		if r.Method == "PROPFIND" {
			w.WriteHeader(207)
			_, _ = io.WriteString(w, `<d:multistatus xmlns:d="DAV:"><d:response><d:href>/file</d:href><d:propstat><d:prop><d:getcontentlength>6</d:getcontentlength><d:getetag>streamed</d:getetag><d:getlastmodified>Wed, 14 Oct 2026 12:00:00 GMT</d:getlastmodified></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>`)
			return
		}
		prefix := make([]byte, 3)
		if _, err := io.ReadFull(r.Body, prefix); err != nil {
			t.Error(err)
			return
		}
		close(started)
		remainder, err := io.ReadAll(r.Body)
		if err != nil || string(prefix)+string(remainder) != "abcdef" || r.ContentLength != 6 || r.Header.Get("If-None-Match") != "*" {
			t.Errorf("bad streaming request: %q %q %v", prefix, remainder, err)
		}
		w.Header().Set("ETag", `"streamed"`)
		w.WriteHeader(201)
	}))
	defer server.Close()
	b, err := New(context.Background(), Config{Kind: "webdav", Name: "stream", Options: map[string]string{"url": server.URL}})
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	input, output := io.Pipe()
	defer input.Close()
	defer output.Close()
	result := make(chan error, 1)
	go func() { _, err := b.Put(ctx, "file", input, 6, &Version{}); result <- err }()
	if _, err := output.Write([]byte("abc")); err != nil {
		t.Fatal(err)
	}
	select {
	case <-started:
	case <-ctx.Done():
		output.Close()
		t.Fatal("PUT buffered the reader before sending")
	}
	if _, err := output.Write([]byte("def")); err != nil {
		t.Fatal(err)
	}
	output.Close()
	if err := <-result; err != nil {
		t.Fatal(err)
	}
}

func TestWebDAVCollectionRedirectAndOriginProtection(t *testing.T) {
	var stolenCredentials atomic.Bool
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		stolenCredentials.Store(r.Header.Get("Authorization") != "")
		w.WriteHeader(200)
	}))
	defer other.Close()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/dir":
			w.Header().Set("Location", "/dir/")
			w.WriteHeader(301)
		case "/dir/":
			w.WriteHeader(207)
			fmt.Fprint(w, `<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dir/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>`)
		case "/escape":
			w.Header().Set("Location", other.URL+"/escape/")
			w.WriteHeader(302)
		default:
			w.WriteHeader(404)
		}
	}))
	defer server.Close()
	password, _ := obscure.Obscure("secret")
	b, err := New(context.Background(), Config{Kind: "webdav", Name: "redirect", Options: map[string]string{"url": server.URL, "user": "name", "pass": password}})
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	if version, err := b.Stat(context.Background(), "dir"); err != nil || !version.IsDir {
		t.Fatalf("collection redirect: %+v %v", version, err)
	}
	if _, err := b.Stat(context.Background(), "escape"); err == nil {
		t.Fatal("followed cross-origin redirect")
	}
	if stolenCredentials.Load() {
		t.Fatal("forwarded credentials to other origin")
	}
}

func TestWebDAVRejectsEscapingMultistatus(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(207)
		fmt.Fprint(w, `<d:multistatus xmlns:d="DAV:"><d:response><d:href>/outside/file</d:href><d:propstat><d:prop><d:getcontentlength>1</d:getcontentlength></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>`)
	}))
	defer server.Close()
	b, err := New(context.Background(), Config{Kind: "webdav", Name: "containment", Root: "root", Options: map[string]string{"url": server.URL}})
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	if _, err := b.List(context.Background(), ""); err == nil {
		t.Fatal("accepted root-escaping multistatus")
	}
}

func TestWebDAVParallelWritesWaitForConditionProbe(t *testing.T) {
	entered, release := make(chan struct{}), make(chan struct{})
	var mutations atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == "HEAD" {
			close(entered)
			<-release
			w.WriteHeader(200)
			return
		}
		mutations.Add(1)
		io.Copy(io.Discard, r.Body)
		w.WriteHeader(201)
	}))
	defer server.Close()
	b, err := New(context.Background(), Config{Kind: "webdav", Name: "parallel", Options: map[string]string{"url": server.URL}})
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	results := make(chan error, 2)
	put := func() {
		_, err := b.Put(ctx, "file", strings.NewReader("bad"), 3, &Version{Exists: true, ETag: `"v1"`})
		results <- err
	}
	go put()
	select {
	case <-entered:
	case <-ctx.Done():
		close(release)
		t.Fatal("probe did not start")
	}
	go put()
	select {
	case err := <-results:
		t.Errorf("write bypassed pending probe: %v", err)
	case <-time.After(20 * time.Millisecond):
	}
	close(release)
	for i := 0; i < 2; i++ {
		select {
		case err := <-results:
			if !errors.Is(err, ErrUnsupported) {
				t.Error(err)
			}
		case <-ctx.Done():
			t.Fatal("parallel condition check did not complete")
		}
	}
	if mutations.Load() != 0 {
		t.Fatalf("sent %d mutations to an ignoring server", mutations.Load())
	}
}
