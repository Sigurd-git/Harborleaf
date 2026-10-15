package remote

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
)

func versionedReader(t *testing.T, b Backend) VersionedReader {
	t.Helper()
	reader, ok := b.(VersionedReader)
	if !ok {
		t.Fatal("WebDAV did not expose VersionedReader")
	}
	return reader
}

func TestWebDAVVersionedReadUsesOneGET(t *testing.T) {
	for _, test := range []struct {
		name, data, want, rangeHeader string
		offset, length                int64
		ignoreRange                   bool
	}{
		{"full", "0123456789", "0123456789", "", 0, -1, false},
		{"range", "0123456789", "2345", "bytes=2-5", 2, 4, false},
		{"suffix", "0123456789", "3456789", "bytes=3-", 3, -1, false},
		{"range-ignored", "0123456789", "2345", "bytes=2-5", 2, 4, true},
		{"ignored-past-eof", "0123456789", "", "bytes=20-23", 20, 4, true},
		{"zero-length", "0123456789", "", "", 20, 0, false},
		{"empty-file", "", "", "", 0, 0, false},
	} {
		t.Run(test.name, func(t *testing.T) {
			ctx := context.Background()
			f, b := newDAVFixture(t)
			f.ignoreRange = test.ignoreRange
			const name = "文件 space %2F #?.txt"
			f.add(name, test.data, `"v1"`, false)
			expected, err := b.Stat(ctx, name)
			if err != nil {
				t.Fatal(err)
			}
			before, _ := f.snapshot()
			reader, err := versionedReader(t, b).OpenVersioned(ctx, name, test.offset, test.length, &expected)
			if err != nil {
				t.Fatal(err)
			}
			data, readErr := io.ReadAll(reader)
			closeErr := reader.Close()
			if readErr != nil || closeErr != nil || string(data) != test.want {
				t.Fatalf("read %q, read error %v, close error %v", data, readErr, closeErr)
			}
			calls, _ := f.snapshot()
			calls = calls[len(before):]
			if len(calls) != 1 || calls[0].method != "GET" || calls[0].match != expected.ETag || calls[0].rangeHeader != test.rangeHeader {
				t.Fatalf("versioned read added round trips or lost headers: %+v", calls)
			}
			const encoded = "/dav/root%20%E7%A9%BA%20%25/%E6%96%87%E4%BB%B6%20space%20%252F%20%23%3F.txt"
			if calls[0].uri != encoded {
				t.Fatalf("incorrect path encoding: %s", calls[0].uri)
			}
		})
	}
}

func TestWebDAVVersionedReadRejectsChangedVersion(t *testing.T) {
	for _, length := range []int64{-1, 0} {
		ctx := context.Background()
		f, b := newDAVFixture(t)
		f.add("file", "old", `"v1"`, false)
		expected, err := b.Stat(ctx, "file")
		if err != nil {
			t.Fatal(err)
		}
		f.add("file", "changed", `"v2"`, false)
		before, _ := f.snapshot()
		reader, err := versionedReader(t, b).OpenVersioned(ctx, "file", 0, length, &expected)
		if reader != nil || !errors.Is(err, ErrConflict) {
			t.Fatalf("length %d returned changed bytes instead of conflict: %v", length, err)
		}
		calls, _ := f.snapshot()
		calls = calls[len(before):]
		if len(calls) != 1 || calls[0].method != "GET" || calls[0].match != `"v1"` {
			t.Fatalf("412 was retried or preceded by Stat: %+v", calls)
		}
	}
}

func TestWebDAVVersionedReadRequiresReliableCondition(t *testing.T) {
	for _, scenario := range []string{"unverified", "ignored-opt-in", "weak", "nil", "absent", "directory"} {
		t.Run(scenario, func(t *testing.T) {
			ctx := context.Background()
			f, b := newDAVFixtureWithOptions(t, map[string]string{"allow_unconditional_writes": "true"})
			f.ignoreConditions = scenario == "ignored-opt-in"
			f.add("file", "old", `"v1"`, false)
			expected := &Version{Exists: true, ETag: `"v1"`}
			if scenario != "unverified" {
				if _, err := b.Stat(ctx, "file"); err != nil {
					t.Fatal(err)
				}
			}
			switch scenario {
			case "weak":
				expected.ETag = `W/"v1"`
			case "nil":
				expected = nil
			case "absent":
				expected.Exists = false
			case "directory":
				expected.IsDir = true
			}
			before, _ := f.snapshot()
			reader, err := versionedReader(t, b).OpenVersioned(ctx, "file", 0, -1, expected)
			if reader != nil || !errors.Is(err, ErrUnsupported) {
				t.Fatalf("unreliable versioned read accepted: %v", err)
			}
			calls, _ := f.snapshot()
			if len(calls) != len(before) {
				t.Fatal("unsupported fast path sent a request")
			}
		})
	}
}

func TestWebDAVVersionedReadRejectsContradictoryResponseETag(t *testing.T) {
	ctx := context.Background()
	f, b := newDAVFixture(t)
	f.add("file", "old", `"v1"`, false)
	expected, err := b.Stat(ctx, "file")
	if err != nil {
		t.Fatal(err)
	}
	// This server passed the read-only probes but subsequently ignores GET's
	// precondition. The returned ETag must prevent accepting its changed bytes.
	f.mu.Lock()
	f.ignoreConditions = true
	f.files[f.root+"/file"] = davFile{data: "changed", etag: `"v2"`}
	f.mu.Unlock()
	before, _ := f.snapshot()
	reader, err := versionedReader(t, b).OpenVersioned(ctx, "file", 0, -1, &expected)
	if reader != nil || !errors.Is(err, ErrConflict) || b.Conditional() {
		t.Fatalf("contradictory version accepted: %v, conditional %v", err, b.Conditional())
	}
	if reader, err := versionedReader(t, b).OpenVersioned(ctx, "file", 0, -1, &expected); reader != nil || !errors.Is(err, ErrUnsupported) {
		t.Fatalf("contradictory server retained the fast path: %v", err)
	}
	calls, _ := f.snapshot()
	if len(calls)-len(before) != 1 {
		t.Fatal("contradictory GET was retried or followed by extra requests")
	}
}

func TestWebDAVVersionedReadValidatesRangeAndStream(t *testing.T) {
	for _, scenario := range []string{"invalid-range", "truncated-body"} {
		t.Run(scenario, func(t *testing.T) {
			var gets atomic.Int32
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Method == "HEAD" {
					if r.Header.Get("If-None-Match") == "*" {
						w.WriteHeader(304)
					} else {
						w.WriteHeader(412)
					}
					return
				}
				if r.Method != "GET" || r.Header.Get("If-Match") != `"v1"` {
					t.Errorf("unexpected method or missing If-Match: %s %s", r.Method, r.Header.Get("If-Match"))
					w.WriteHeader(400)
					return
				}
				gets.Add(1)
				w.Header().Set("ETag", `"v1"`)
				if scenario == "invalid-range" {
					w.Header().Set("Content-Range", "bytes 0-3/8")
					w.WriteHeader(206)
					_, _ = io.WriteString(w, "oops")
				} else {
					w.Header().Set("Content-Length", "8")
					_, _ = io.WriteString(w, "short")
				}
			}))
			defer server.Close()
			b, err := New(context.Background(), Config{Kind: "webdav", Name: "fixture", Options: map[string]string{"url": server.URL}})
			if err != nil {
				t.Fatal(err)
			}
			defer b.Close()
			expected := Version{Exists: true, ETag: `"v1"`}
			b.(*webDAV).probeConditional(context.Background(), "file", expected.ETag)
			if !b.Conditional() {
				t.Fatal("read-only probes did not establish conditions")
			}
			offset, length := int64(0), int64(-1)
			if scenario == "invalid-range" {
				offset, length = 2, 4
			}
			reader, err := versionedReader(t, b).OpenVersioned(context.Background(), "file", offset, length, &expected)
			if scenario == "invalid-range" {
				if reader != nil || err == nil {
					t.Fatal("returned bytes from the wrong range")
				}
			} else {
				if err != nil {
					t.Fatal(err)
				}
				_, err = io.ReadAll(reader)
				_ = reader.Close()
				if !errors.Is(err, io.ErrUnexpectedEOF) || !errors.Is(err, ErrOffline) {
					t.Fatalf("truncated download lost verification error: %v", err)
				}
			}
			if gets.Load() != 1 {
				t.Fatalf("bad read was replayed: %d", gets.Load())
			}
		})
	}
}
