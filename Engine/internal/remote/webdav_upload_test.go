package remote

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestWebDAVJournalStagedUpload(t *testing.T) {
	for _, scenario := range []string{"success", "changed-during-upload", "changed-before-move", "lost-put", "lost-move", "ignored-strict", "ignored-allowed"} {
		t.Run(scenario, func(t *testing.T) {
			options := map[string]string{}
			if scenario == "ignored-allowed" {
				options["allow_unconditional_writes"] = "true"
			}
			f, b := newDAVFixtureWithOptions(t, options)
			f.headerETagBackslashQuoted, f.xmlETagUnquoted, f.omitPutModified = true, true, true
			f.add("file 空 %", "original", `"v1"`, false)
			ctx := WithOperationID(context.Background(), "stable-dav-upload")
			expected, err := b.Stat(ctx, "file 空 %")
			if err != nil {
				t.Fatal(err)
			}
			temporary, _ := uploadTemporaryPath(ctx, "file 空 %")
			want := "original"
			switch scenario {
			case "success", "ignored-allowed":
				want = "new content"
			case "changed-during-upload":
				want = "external"
				f.afterPut = func(name string, files map[string]davFile) {
					if name == f.root+"/"+temporary {
						files[f.root+"/file 空 %"] = davFile{data: "external", etag: `"v2"`}
					}
				}
			case "changed-before-move":
				want = "external"
				f.beforeMove = func(_, destination string, files map[string]davFile) {
					files[destination] = davFile{data: "external", etag: `"v2"`}
				}
			case "lost-put":
				f.losePUT = true
			case "lost-move":
				f.loseMoveFrom = f.root + "/" + temporary
				want = "new content"
			case "ignored-strict":
				f.ignoreTaggedConditions = true
			}
			if scenario == "ignored-allowed" {
				f.ignoreTaggedConditions = true
			}
			version, err := b.Put(ctx, "file 空 %", strings.NewReader("new content"), 11, &expected)
			switch scenario {
			case "success", "ignored-allowed":
				if err != nil || version.Size != 11 || version.ModTime == 0 || version.ETag != `"new-version"` {
					t.Fatalf("commit baseline %+v %v", version, err)
				}
			case "changed-during-upload", "changed-before-move":
				if !errors.Is(err, ErrConflict) {
					t.Fatalf("stale commit was allowed: %v", err)
				}
			case "ignored-strict":
				if !errors.Is(err, ErrUnsupported) {
					t.Fatalf("unverified destination CAS allowed: %v", err)
				}
			default:
				if !errors.Is(err, ErrOffline) || !errors.Is(err, io.EOF) {
					t.Fatalf("ambiguous response: %v", err)
				}
			}
			calls, files := f.snapshot()
			if files[f.root+"/file 空 %"].data != want {
				t.Fatalf("original damaged: %+v want %q", files, want)
			}
			puts, moves := 0, 0
			for _, call := range calls {
				if call.method == "DELETE" {
					t.Fatal("upload removed the destination")
				}
				if call.method == "PUT" {
					puts++
					if !strings.Contains(call.uri, uploadTemporaryPrefix) {
						t.Fatalf("streamed to the user path: %+v", call)
					}
				}
				if call.method == "MOVE" {
					moves++
					if scenario != "ignored-allowed" && (!strings.Contains(call.tagged, `(["v1"])`) || call.match != `"new-version"`) {
						t.Fatalf("lost destination/source condition: %+v", call)
					}
					if scenario == "ignored-allowed" && (call.tagged != "" || call.match != "") {
						t.Fatalf("ordinary commit advertised a condition: %+v", call)
					}
				}
			}
			if scenario == "ignored-strict" && puts != 0 || puts > 1 || moves > 1 {
				t.Fatalf("unsafe or replayed mutations: PUT %d MOVE %d", puts, moves)
			}
			if scenario == "ignored-allowed" && b.Conditional() {
				t.Fatal("unconditional destination commit claimed CAS")
			}
			entries, err := b.List(ctx, "")
			if err != nil || len(entries) != 1 || entries[0].Path != "file 空 %" {
				t.Fatalf("temporary file exposed: %+v %v", entries, err)
			}
			if scenario == "lost-put" {
				f.mu.Lock()
				f.losePUT = false
				f.mu.Unlock()
				b = connectDAVFixture(t, f, options)
				if _, err := b.Put(ctx, "file 空 %", strings.NewReader("new content"), 11, &expected); err != nil {
					t.Fatalf("restart recovery: %v", err)
				}
				calls, _ := f.snapshot()
				for _, call := range calls {
					if call.method == "PUT" && !strings.Contains(call.uri, temporary) {
						t.Fatal("retry changed temporary identity")
					}
				}
			}
		})
	}
}

func TestWebDAVStagedCreationUsesOverwriteFalse(t *testing.T) {
	f, b := newDAVFixture(t)
	ctx := WithOperationID(context.Background(), "create-op")
	f.beforeMove = func(_, destination string, files map[string]davFile) {
		files[destination] = davFile{data: "external", etag: `"newcomer"`}
	}
	if _, err := b.Put(ctx, "created", strings.NewReader("ours"), 4, &Version{}); !errors.Is(err, ErrConflict) {
		t.Fatalf("overwrote a concurrent creation: %v", err)
	}
	calls, files := f.snapshot()
	if files[f.root+"/created"].data != "external" {
		t.Fatal("concurrent creation lost")
	}
	for _, call := range calls {
		if call.method == "MOVE" && call.overwrite != "F" {
			t.Fatal("creation lost destination exclusion")
		}
	}
}

func TestWebDAVReplacementWhenMoveCannotOverwrite(t *testing.T) {
	f, b := newDAVFixture(t)
	f.rejectMoveReplace = true
	f.add("._notes.pdf", "original", `"v1"`, false)
	ctx := WithOperationID(context.Background(), "replace-op")
	expected, err := b.Stat(ctx, "._notes.pdf")
	if err != nil {
		t.Fatal(err)
	}
	version, err := b.Put(ctx, "._notes.pdf", strings.NewReader("new content"), 11, &expected)
	if err != nil || version.Size != 11 || version.ETag != `"new-version"` {
		t.Fatalf("replacement after refused MOVE: %+v %v", version, err)
	}
	temporary, _ := uploadTemporaryPath(ctx, "._notes.pdf")
	calls, files := f.snapshot()
	if files[f.root+"/._notes.pdf"].data != "new content" {
		t.Fatalf("destination not replaced: %+v", files)
	}
	if _, exists := files[f.root+"/"+temporary]; exists {
		t.Fatal("temporary left on the server")
	}

	// Later replacements on this connection skip the MOVE the server refuses.
	ctx = WithOperationID(context.Background(), "replace-op-2")
	if _, err := b.Put(ctx, "._notes.pdf", strings.NewReader("newer"), 5, &version); err != nil {
		t.Fatalf("second replacement: %v", err)
	}
	later, files := f.snapshot()
	if files[f.root+"/._notes.pdf"].data != "newer" {
		t.Fatalf("second replacement lost: %+v", files)
	}
	for _, call := range later[len(calls):] {
		if call.method == "MOVE" || call.method == "PUT" && strings.Contains(call.uri, uploadTemporaryPrefix) {
			t.Fatalf("repeated the refused staging: %+v", call)
		}
	}

	// Creation still needs MOVE with Overwrite:F, which this server supports.
	ctx = WithOperationID(context.Background(), "create-op")
	if _, err := b.Put(ctx, "created", strings.NewReader("ours"), 4, &Version{}); err != nil {
		t.Fatalf("creation: %v", err)
	}
}

func TestWebDAVRefusedMoveKeepsConcurrentReplacement(t *testing.T) {
	// Match the app's WebDAV options and Cloudreve, which does not reject the
	// destination's tagged If condition before refusing the MOVE.
	f, b := newDAVFixtureWithOptions(t, map[string]string{"allow_unconditional_writes": "true"})
	f.rejectMoveReplace, f.ignoreTaggedConditions = true, true
	f.add("notes.txt", "original", `"v1"`, false)
	f.beforeMove = func(_, destination string, files map[string]davFile) {
		files[destination] = davFile{data: "external", etag: `"v2"`}
	}
	ctx := WithOperationID(context.Background(), "replace-op")
	expected, err := b.Stat(ctx, "notes.txt")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := b.Put(ctx, "notes.txt", strings.NewReader("new content"), 11, &expected); !errors.Is(err, ErrConflict) {
		t.Fatalf("overwrote a concurrent change: %v", err)
	}
	if _, files := f.snapshot(); files[f.root+"/notes.txt"].data != "external" {
		t.Fatal("concurrent change lost")
	}
}

func TestWebDAVPreflightedCreationRequestBudgetAndCommitMetadata(t *testing.T) {
	f, backend := newDAVFixture(t)
	f.add("probe", "seed", `"seed-version"`, false)
	ctx := WithOperationID(context.Background(), "bounded-create")
	// The store preflight has already probed capabilities and checked absence.
	if _, err := backend.Stat(ctx, "probe"); err != nil {
		t.Fatal(err)
	}
	before, _ := f.snapshot()
	v, err := backend.(PreflightUploader).PutPreflighted(ctx, "created", strings.NewReader("ours"), 4, &Version{})
	if err != nil || v.Size != 4 || v.ModTime == 0 || v.ETag == "" {
		t.Fatalf("incomplete persisted destination metadata: %+v %v", v, err)
	}
	calls, _ := f.snapshot()
	methods := make([]string, 0)
	for _, call := range calls[len(before):] {
		methods = append(methods, call.method)
	}
	if strings.Join(methods, ",") != "PUT,MOVE,PROPFIND" {
		t.Fatalf("redundant remote reads: %v", methods)
	}
}

func TestWebDAVBodyDeadlineIsOwnedByCaller(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/blocked" {
			w.WriteHeader(200)
			w.(http.Flusher).Flush()
			<-r.Context().Done()
			return
		}
		time.Sleep(20 * time.Millisecond)
		_, _ = io.WriteString(w, "complete")
	}))
	defer server.Close()
	b, err := New(context.Background(), Config{Kind: "webdav", Name: "fixture", Options: map[string]string{"url": server.URL}})
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	dav := b.(*webDAV)
	if dav.client.Timeout != 0 || dav.transport.ResponseHeaderTimeout <= 0 || dav.transport.TLSHandshakeTimeout <= 0 || dav.transport.DialContext == nil {
		t.Fatal("body timeout retained or connection/header bounds removed")
	}
	// Even an explicit legacy timeout must not truncate a bounded caller's body.
	dav.client.Timeout = time.Millisecond
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	reader, err := b.Open(ctx, "file", 0, -1)
	if err != nil {
		t.Fatal(err)
	}
	data, err := io.ReadAll(reader)
	_ = reader.Close()
	if err != nil || string(data) != "complete" {
		t.Fatalf("client shortened caller deadline: %q %v", data, err)
	}
	ctx, cancelBody := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancelBody()
	reader, err = b.Open(ctx, "blocked", 0, -1)
	if err != nil {
		t.Fatal(err)
	}
	_, err = io.ReadAll(reader)
	_ = reader.Close()
	if !errors.Is(err, context.DeadlineExceeded) || !errors.Is(err, ErrOffline) {
		t.Fatalf("body ignored caller deadline: %v", err)
	}
}
