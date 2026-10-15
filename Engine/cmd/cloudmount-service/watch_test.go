package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/Sigurd-git/cloudmount/engine/internal/remote"
	"github.com/Sigurd-git/cloudmount/engine/internal/store"
)

type watchBackend struct{ actionBackend }

func (watchBackend) List(_ context.Context, dir string) ([]remote.Entry, error) {
	if dir != "" {
		return nil, nil
	}
	return []remote.Entry{
		{Path: "file", Version: remote.Version{Exists: true, ETag: `"initial"`}},
		{Path: "keep", Version: remote.Version{Exists: true, ETag: `"keep"`}},
	}, nil
}

type watchFixture struct {
	store  *store.Store
	server *httptest.Server
	cancel context.CancelFunc
	ended  chan struct{}
}

func newWatchFixture(t *testing.T) *watchFixture {
	t.Helper()
	s, err := store.Open(store.Options{Path: t.TempDir(), Volume: "00112233-4455-4677-8899-aabbccddeeff", Identity: "watch-http-fixture", MinFreeBytes: 1, DirectoryTTL: time.Hour})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if err := s.Close(); err != nil {
			t.Error(err)
		}
	})
	if err := s.Pause(true); err != nil {
		t.Fatal(err)
	}
	if err := s.Start(func(context.Context) (remote.Backend, error) { return watchBackend{}, nil }); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	ended := make(chan struct{}, 128)
	handler := statusWatchHandler(s)
	mux := http.NewServeMux()
	mux.HandleFunc("POST /v1/watch", func(w http.ResponseWriter, r *http.Request) { defer func() { ended <- struct{}{} }(); handler(w, r) })
	server := httptest.NewUnstartedServer(mux)
	server.Config.BaseContext = func(net.Listener) context.Context { return ctx }
	server.Start()
	t.Cleanup(func() { cancel(); server.Close() })
	return &watchFixture{s, server, cancel, ended}
}

type watchLine struct {
	event watchEvent
	err   error
}
type watchStream struct {
	response *http.Response
	cancel   context.CancelFunc
	lines    <-chan watchLine
	done     <-chan struct{}
}

func openWatch(t *testing.T, f *watchFixture, paths []string) *watchStream {
	t.Helper()
	body, err := json.Marshal(map[string]any{"paths": paths})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	request, err := http.NewRequestWithContext(ctx, "POST", f.server.URL+"/v1/watch", strings.NewReader(string(body)))
	if err != nil {
		cancel()
		t.Fatal(err)
	}
	response, err := f.server.Client().Do(request)
	if err != nil {
		cancel()
		t.Fatal(err)
	}
	if response.StatusCode != 200 {
		response.Body.Close()
		cancel()
		t.Fatalf("watch HTTP %d", response.StatusCode)
	}
	if response.Header.Get("Content-Type") != "application/x-ndjson" || response.Header.Get("Cache-Control") != "no-store" {
		response.Body.Close()
		cancel()
		t.Fatalf("stream headers: %v", response.Header)
	}
	lines := make(chan watchLine, 32)
	done := make(chan struct{})
	go func() {
		defer close(done)
		defer close(lines)
		scanner := bufio.NewScanner(response.Body)
		for scanner.Scan() {
			var event watchEvent
			err := json.Unmarshal(scanner.Bytes(), &event)
			select {
			case lines <- watchLine{event, err}:
			case <-ctx.Done():
				return
			}
			if err != nil {
				return
			}
		}
		if err := scanner.Err(); err != nil {
			select {
			case lines <- watchLine{err: err}:
			case <-ctx.Done():
			}
		}
	}()
	t.Cleanup(func() {
		cancel()
		response.Body.Close()
		select {
		case <-done:
		case <-time.After(time.Second):
			t.Error("watch reader did not finish")
		}
	})
	return &watchStream{response, cancel, lines, done}
}
func nextWatchEvent(t *testing.T, s *watchStream) watchEvent {
	t.Helper()
	select {
	case line, ok := <-s.lines:
		if !ok || line.err != nil {
			t.Fatalf("NDJSON stream closed or invalid: %v", line.err)
		}
		return line.event
	case <-time.After(3 * time.Second):
		t.Fatal("no NDJSON event within 3 seconds")
		return watchEvent{}
	}
}
func requireWatchEnded(t *testing.T, f *watchFixture) {
	t.Helper()
	select {
	case <-f.ended:
	case <-time.After(time.Second):
		t.Fatal("watch handler did not end")
	}
}
func TestStatusWatchHTTPNDJSONSnapshotAndDeltas(t *testing.T) {
	f := newWatchFixture(t)
	stream := openWatch(t, f, []string{"file", "keep", "missing"})
	first := nextWatchEvent(t, stream)
	if !first.Reset || first.Revision != 1 || first.Version != 2 || first.PID != os.Getpid() || first.VolumeID != "00112233-4455-4677-8899-aabbccddeeff" || !first.Online || !first.Paused || !first.Initialized || first.Heartbeat || !reflect.DeepEqual(first.Badges, map[string]string{"file": "online", "keep": "online"}) || len(first.Removed) != 0 {
		t.Fatalf("first snapshot: %+v", first)
	}
	if err := f.store.Pin("file"); err != nil {
		t.Fatal(err)
	}
	pin := nextWatchEvent(t, stream)
	if pin.Reset || pin.Revision != 2 || !reflect.DeepEqual(pin.Badges, map[string]string{"file": "ready"}) || len(pin.Removed) != 0 {
		t.Fatalf("pin delta: %+v", pin)
	}
	file, err := f.store.OpenFile("file", os.O_RDWR, 0600)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = file.Write([]byte("durable local edit")); err != nil {
		t.Fatal(err)
	}
	if err = file.Close(); err != nil {
		t.Fatal(err)
	}
	dirty := nextWatchEvent(t, stream)
	if dirty.Reset || dirty.Revision != 3 || dirty.Badges["file"] != "pending" || len(dirty.Badges) != 1 || dirty.Queued != 1 || len(dirty.Removed) != 0 {
		t.Fatalf("write delta: %+v", dirty)
	}
	if err := f.store.Remove("file"); err != nil {
		t.Fatal(err)
	}
	removed := nextWatchEvent(t, stream)
	if removed.Reset || removed.Revision != 4 || len(removed.Badges) != 0 || !reflect.DeepEqual(removed.Removed, []string{"file"}) {
		t.Fatalf("remove delta: %+v", removed)
	}
	// An unrelated local creation may alter global queue flags but must never
	// leak its badge into a subscription that did not request that pathname.
	other, err := f.store.Create("unwatched")
	if err != nil {
		t.Fatal(err)
	}
	if err := other.Close(); err != nil {
		t.Fatal(err)
	}
	event := nextWatchEvent(t, stream)
	if len(event.Badges) != 0 || len(event.Removed) != 0 || event.Revision != 5 {
		t.Fatalf("unwatched badge leaked: %+v", event)
	}
	stream.cancel()
	requireWatchEnded(t, f)
}
func TestStatusWatchHTTPRejectsInvalidRequests(t *testing.T) {
	f := newWatchFixture(t)
	many := strings.Repeat(`"file",`, 256) + `"file"`
	cases := []string{"", `null`, `{}`, `{"paths":[]}`, `{"paths":null}`, `{"paths":"file"}`, `{"paths":[1]}`, `{"paths":["file"],"unknown":true}`, `{"paths":["file"]} {}`, `{"paths":["file"]} junk`, `{"paths":["file"]`, fmt.Sprintf(`{"paths":[%s]}`, many), `{"paths":["` + strings.Repeat("x", 65536) + `"]}`}
	for _, path := range []string{"/file", "../file", "dir/../file", "dir//file", "./file", "file/", "a\x00b"} {
		data, _ := json.Marshal(map[string]any{"paths": []string{path}})
		cases = append(cases, string(data))
	}
	for index, body := range cases {
		t.Run(fmt.Sprint(index), func(t *testing.T) {
			response, err := f.server.Client().Post(f.server.URL+"/v1/watch", "application/json", strings.NewReader(body))
			if err != nil {
				t.Fatal(err)
			}
			defer response.Body.Close()
			if response.StatusCode != 400 {
				t.Fatalf("invalid request HTTP %d", response.StatusCode)
			}
		})
	}
	for _, method := range []string{"GET", "PUT", "DELETE"} {
		request, _ := http.NewRequest(method, f.server.URL+"/v1/watch", nil)
		response, err := f.server.Client().Do(request)
		if err != nil {
			t.Fatal(err)
		}
		response.Body.Close()
		if response.StatusCode != 405 {
			t.Fatalf("%s: %d", method, response.StatusCode)
		}
	}
	// Rejections must release slots, including path validation after admission.
	stream := openWatch(t, f, []string{"file"})
	if !nextWatchEvent(t, stream).Reset {
		t.Fatal("valid request after rejection failed")
	}
}
func TestStatusWatchHTTPAdmissionLimitAndClientCancel(t *testing.T) {
	f := newWatchFixture(t)
	streams := make([]*watchStream, 0, 16)
	for range 16 {
		stream := openWatch(t, f, []string{"file"})
		nextWatchEvent(t, stream)
		streams = append(streams, stream)
	}
	response, err := f.server.Client().Post(f.server.URL+"/v1/watch", "application/json", strings.NewReader(`{"paths":["file"]}`))
	if err != nil {
		t.Fatal(err)
	}
	io.Copy(io.Discard, response.Body)
	response.Body.Close()
	if response.StatusCode != 429 || response.Header.Get("Retry-After") != "2" {
		t.Fatalf("17th subscription: %d %v", response.StatusCode, response.Header)
	}
	requireWatchEnded(t, f) // rejected handler
	streams[0].cancel()
	requireWatchEnded(t, f)
	replacement := openWatch(t, f, []string{"keep"})
	if !nextWatchEvent(t, replacement).Reset {
		t.Fatal("cancel did not free slot")
	}
	replacement.cancel()
	requireWatchEnded(t, f)
	for _, stream := range streams[1:] {
		stream.cancel()
		requireWatchEnded(t, f)
	}
}
func TestStatusWatchHTTPShutdownEndsStreams(t *testing.T) {
	f := newWatchFixture(t)
	streams := []*watchStream{openWatch(t, f, []string{"file"}), openWatch(t, f, []string{"keep"})}
	for _, stream := range streams {
		nextWatchEvent(t, stream)
	}
	// Match main.go: service cancellation reaches Server.BaseContext before
	// graceful Shutdown; Shutdown alone intentionally waits for active streams.
	f.cancel()
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if err := f.server.Config.Shutdown(ctx); err != nil {
		t.Fatal(err)
	}
	for _, stream := range streams {
		requireWatchEnded(t, f)
		select {
		case <-stream.done:
		case <-time.After(time.Second):
			t.Fatal("Shutdown left NDJSON reader open")
		}
		for line := range stream.lines {
			if line.err != nil {
				t.Errorf("server shutdown truncated NDJSON stream: %v", line.err)
			}
		}
	}
}

func TestStatusWatchHTTPRejectsControlCharacterPaths(t *testing.T) {
	f := newWatchFixture(t)
	for _, test := range []struct{ name, path string }{{"CR", "a\rb"}, {"LF", "a\nb"}} {
		t.Run(test.name, func(t *testing.T) {
			body, _ := json.Marshal(map[string]any{"paths": []string{test.path}})
			response, err := f.server.Client().Post(f.server.URL+"/v1/watch", "application/json", strings.NewReader(string(body)))
			if err != nil {
				t.Fatal(err)
			}
			defer response.Body.Close()
			if response.StatusCode != 400 {
				t.Errorf("control-character path accepted: HTTP %d, want 400", response.StatusCode)
			}
		})
	}
}
func TestStatusWatchHTTPBroadcastsToIndependentSubscribers(t *testing.T) {
	f := newWatchFixture(t)
	first, second := openWatch(t, f, []string{"file"}), openWatch(t, f, []string{"file"})
	nextWatchEvent(t, first)
	nextWatchEvent(t, second)
	if err := f.store.Pin("file"); err != nil {
		t.Fatal(err)
	}
	for _, stream := range []*watchStream{first, second} {
		event := nextWatchEvent(t, stream)
		if event.Revision != 2 || event.Reset || !reflect.DeepEqual(event.Badges, map[string]string{"file": "ready"}) {
			t.Fatalf("mutation not broadcast: %+v", event)
		}
	}
	first.cancel()
	requireWatchEnded(t, f)
	if err := f.store.Unpin("file"); err != nil {
		t.Fatal(err)
	}
	event := nextWatchEvent(t, second)
	if event.Revision != 3 || !reflect.DeepEqual(event.Badges, map[string]string{"file": "online"}) {
		t.Fatalf("one cancellation interrupted another subscriber: %+v", event)
	}
}

func TestStatusWatchHTTPPathLimitAndRejectedPathsReleaseSlots(t *testing.T) {
	f := newWatchFixture(t)
	// Invalid path validation happens after taking a subscription slot. More
	// than 16 consecutive rejections must not exhaust the next valid request.
	for range 20 {
		response, err := f.server.Client().Post(f.server.URL+"/v1/watch", "application/json", strings.NewReader(`{"paths":["file","../outside"]}`))
		if err != nil {
			t.Fatal(err)
		}
		response.Body.Close()
		if response.StatusCode != 400 {
			t.Fatalf("invalid selection HTTP %d", response.StatusCode)
		}
	}
	paths := make([]string, 256)
	for index := range paths {
		paths[index] = fmt.Sprintf("missing-%03d", index)
	}
	paths[0], paths[1], paths[2] = "", "file", "keep"
	stream := openWatch(t, f, paths)
	first := nextWatchEvent(t, stream)
	if !first.Reset || first.Revision != 1 || !reflect.DeepEqual(first.Badges, map[string]string{"": "online", "file": "online", "keep": "online"}) {
		t.Fatalf("256-path snapshot: %+v", first)
	}
}
