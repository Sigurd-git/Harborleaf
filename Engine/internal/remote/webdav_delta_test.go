package remote

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
)

func syncEntry(href, etag string, directory bool) string {
	resource := ""
	if directory {
		resource = "<d:collection/>"
	}
	return fmt.Sprintf(`<d:response><d:href>%s</d:href><d:propstat><d:prop><d:resourcetype>%s</d:resourcetype><d:getcontentlength>7</d:getcontentlength><d:getlastmodified>Wed, 14 Oct 2026 12:00:00 GMT</d:getlastmodified><d:getetag>%s</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>`, xmlText(href), resource, xmlText(etag))
}
func syncStatus(href string, status int, condition string) string {
	extra := ""
	if condition != "" {
		extra = "<d:error><d:" + condition + "/></d:error>"
	}
	return fmt.Sprintf(`<d:response><d:href>%s</d:href><d:status>HTTP/1.1 %d Status</d:status>%s</d:response>`, xmlText(href), status, extra)
}
func syncDocument(items, token string) string {
	return `<d:multistatus xmlns:d="DAV:">` + items + `<d:sync-token>` + xmlText(token) + `</d:sync-token></d:multistatus>`
}
func syncBackend(t *testing.T, handler http.HandlerFunc) *webDAV {
	t.Helper()
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	backend, err := New(context.Background(), Config{Kind: "webdav", Name: "sync-fixture", Options: map[string]string{"url": server.URL + "/dav/"}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { backend.Close() })
	return backend.(*webDAV)
}
func TestWebDAVDirectorySyncFullDeltaAndReplacement(t *testing.T) {
	var calls atomic.Int32
	b := syncBackend(t, func(w http.ResponseWriter, r *http.Request) {
		count := calls.Add(1)
		body, _ := io.ReadAll(r.Body)
		if r.Method != "REPORT" || r.URL.Path != "/dav/dir/" || r.Header.Get("Depth") != "0" || !strings.Contains(string(body), "<d:sync-level>1</d:sync-level>") {
			t.Errorf("wrong REPORT: %s %s %s", r.Method, r.URL.Path, body)
		}
		w.WriteHeader(207)
		if count == 1 {
			if !strings.Contains(string(body), "<d:sync-token></d:sync-token>") {
				t.Error("missing empty initial token")
			}
			fmt.Fprint(w, syncDocument(syncEntry("/dav/dir/", `"dir"`, true)+syncEntry("/dav/dir/z", `"old"`, false)+syncEntry("/dav/dir/child/", `"child"`, true), "urn:sync:1&escaped"))
		} else {
			if !strings.Contains(string(body), "urn:sync:1&amp;escaped") {
				t.Error("token not escaped/preserved")
			}
			// Same URI was deleted and remapped since token 1: RFC 6578 requires a
			// changed entry, with the new version, not a tombstone for the old object.
			fmt.Fprint(w, syncDocument(syncEntry("/dav/dir/z", `"replacement"`, false)+syncStatus("/dav/dir/gone", 404, ""), "urn:sync:2"))
		}
	})
	full, err := b.SyncDirectory(context.Background(), "dir", "")
	if err != nil || !full.Full || len(full.Entries) != 2 || full.Entries[0].Path != "dir/child" || !full.Entries[0].IsDir || full.Entries[1].ETag != `"old"` {
		t.Fatalf("full: %+v %v", full, err)
	}
	delta, err := b.SyncDirectory(context.Background(), "dir", full.Token)
	if err != nil || delta.Full || len(delta.Entries) != 1 || delta.Entries[0].ETag != `"replacement"` || len(delta.Deleted) != 1 || delta.Deleted[0] != "dir/gone" {
		t.Fatalf("delta: %+v %v", delta, err)
	}
	if calls.Load() != 2 || b.RequestMetrics().Requests != 2 {
		t.Fatalf("full + delta must cost two requests: %+v", b.RequestMetrics())
	}
}
func TestWebDAVDirectorySyncUnsupportedPerCollection(t *testing.T) {
	for _, status := range []int{405, 501, 403} {
		t.Run(fmt.Sprint(status), func(t *testing.T) {
			var calls atomic.Int32
			b := syncBackend(t, func(w http.ResponseWriter, r *http.Request) {
				calls.Add(1)
				if r.URL.Path == "/dav/supported/" {
					w.WriteHeader(207)
					fmt.Fprint(w, syncDocument("", "urn:sync:ok"))
					return
				}
				w.WriteHeader(status)
				fmt.Fprint(w, `<d:error xmlns:d="DAV:"><d:supported-report/></d:error>`)
			})
			var group sync.WaitGroup
			for range 10 {
				group.Go(func() {
					_, err := b.SyncDirectory(context.Background(), "unsupported", "")
					if !errors.Is(err, ErrUnsupported) {
						t.Errorf("unsupported: %v", err)
					}
				})
			}
			group.Wait()
			if calls.Load() != 1 {
				t.Fatalf("repeated capability probes: %d", calls.Load())
			}
			if _, err := b.SyncDirectory(context.Background(), "supported", ""); err != nil {
				t.Fatal(err)
			}
			if calls.Load() != 2 {
				t.Fatal("capability incorrectly shared across collections")
			}
		})
	}
}

func TestWebDAVDirectorySyncReportNotFound(t *testing.T) {
	for _, test := range []struct {
		name       string
		propStatus int
		collection bool
		want       error
	}{
		{"existing collection", http.StatusMultiStatus, true, ErrUnsupported},
		{"missing collection", http.StatusNotFound, false, ErrNotFound},
		{"file", http.StatusMultiStatus, false, ErrNotFound},
		{"authentication required", http.StatusUnauthorized, false, errAuthentication},
		{"permission denied", http.StatusForbidden, false, errPermission},
	} {
		t.Run(test.name, func(t *testing.T) {
			var reports, stats, lists atomic.Int32
			b := syncBackend(t, func(w http.ResponseWriter, r *http.Request) {
				if strings.TrimSuffix(r.URL.Path, "/") != "/dav/dir" {
					t.Errorf("unexpected target %s", r.URL.Path)
				}
				switch r.Method {
				case "REPORT":
					reports.Add(1)
					http.NotFound(w, r)
				case "PROPFIND":
					depth := r.Header.Get("Depth")
					items := syncEntry("/dav/dir", "", test.collection)
					switch depth {
					case "0":
						stats.Add(1)
					case "1":
						lists.Add(1)
						items += syncEntry("/dav/dir/file", "", false)
					default:
						t.Errorf("unexpected Depth %q", depth)
					}
					w.WriteHeader(test.propStatus)
					if test.propStatus == http.StatusMultiStatus {
						fmt.Fprint(w, `<d:multistatus xmlns:d="DAV:">`+items+`</d:multistatus>`)
					}
				default:
					t.Errorf("unexpected method %s", r.Method)
				}
			})
			for _, token := range []string{"", "urn:sync:prior"} {
				if _, err := b.SyncDirectory(context.Background(), "dir", token); !errors.Is(err, test.want) {
					t.Fatalf("REPORT with token %q: got %v, want %v", token, err, test.want)
				}
			}
			if test.want == ErrUnsupported {
				entries, err := b.List(context.Background(), "dir")
				if err != nil || len(entries) != 1 || entries[0].Path != "dir/file" {
					t.Fatalf("full directory fallback: %+v, %v", entries, err)
				}
				if reports.Load() != 1 || stats.Load() != 1 || lists.Load() != 1 {
					t.Fatalf("REPORT %d, depth-zero %d, depth-one %d", reports.Load(), stats.Load(), lists.Load())
				}
			} else if reports.Load() != 2 || stats.Load() != 2 || lists.Load() != 0 {
				t.Fatalf("failed directory check cached as unsupported: REPORT %d, depth-zero %d, depth-one %d", reports.Load(), stats.Load(), lists.Load())
			}
		})
	}
}
func TestWebDAVDirectorySyncInvalidTokenDoesNotDisable(t *testing.T) {
	var calls atomic.Int32
	b := syncBackend(t, func(w http.ResponseWriter, r *http.Request) {
		if calls.Add(1) == 1 {
			w.WriteHeader(403)
			fmt.Fprint(w, `<d:error xmlns:d="DAV:"><d:valid-sync-token/></d:error>`)
			return
		}
		w.WriteHeader(207)
		fmt.Fprint(w, syncDocument("", "urn:sync:fresh"))
	})
	delta, err := b.SyncDirectory(context.Background(), "dir", "urn:sync:expired")
	if !errors.Is(err, ErrSyncTokenInvalid) || delta.Token != "" {
		t.Fatalf("invalid token: %+v %v", delta, err)
	}
	if _, err := b.SyncDirectory(context.Background(), "dir", ""); err != nil || calls.Load() != 2 {
		t.Fatalf("full reset: %v (%d)", err, calls.Load())
	}
}
func TestWebDAVDirectorySyncChildUnsupportedStillPresent(t *testing.T) {
	var calls atomic.Int32
	b := syncBackend(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		w.WriteHeader(207)
		fmt.Fprint(w, syncDocument(syncStatus("/dav/dir/child/", 403, "supported-report")+syncEntry("/dav/dir/file", `"v"`, false), "urn:sync:1"))
	})
	delta, err := b.SyncDirectory(context.Background(), "dir", "")
	if err != nil || len(delta.Entries) != 2 || !delta.Entries[0].IsDir {
		t.Fatalf("lost child: %+v %v", delta, err)
	}
	if _, err := b.SyncDirectory(context.Background(), "dir/child", ""); !errors.Is(err, ErrUnsupported) || calls.Load() != 1 {
		t.Fatalf("child support cache: %v (%d)", err, calls.Load())
	}
}
func TestWebDAVDirectorySyncRejectsAtomically(t *testing.T) {
	valid := syncEntry("/dav/dir/ok", `"v"`, false)
	cases := map[string]string{
		"malformed":          syncDocument(valid, "urn:sync:1") + "<broken",
		"trailing-root":      syncDocument(valid, "urn:sync:1") + "<extra/>",
		"trailing-text":      syncDocument(valid, "urn:sync:1") + "junk",
		"missing-token":      `<d:multistatus xmlns:d="DAV:">` + valid + `</d:multistatus>`,
		"duplicate-token":    strings.Replace(syncDocument(valid, "urn:sync:1"), "</d:multistatus>", "<d:sync-token>urn:sync:2</d:sync-token></d:multistatus>", 1),
		"wrong-namespace":    strings.ReplaceAll(syncDocument(valid, "urn:sync:1"), "DAV:", "evil:"),
		"relative-token":     syncDocument(valid, "relative"),
		"long-token":         syncDocument(valid, "urn:"+strings.Repeat("x", davSyncMaxToken)),
		"duplicate":          syncDocument(valid+valid, "urn:sync:1"),
		"partial":            syncDocument(valid+syncStatus("/dav/dir/", 507, "number-of-matches-within-limits"), "urn:sync:1"),
		"denied-child":       syncDocument(valid+syncStatus("/dav/dir/denied", 403, ""), "urn:sync:1"),
		"bad-size":           syncDocument(strings.Replace(valid, "<d:getcontentlength>7", "<d:getcontentlength>-1", 1), "urn:sync:1"),
		"missing-type":       syncDocument(strings.Replace(valid, "<d:resourcetype></d:resourcetype>", "", 1), "urn:sync:1"),
		"bad-propstat":       syncDocument(strings.Replace(valid, "200 OK", "500 Failure", 1), "urn:sync:1"),
		"duplicate-property": syncDocument(strings.Replace(valid, "</d:prop>", "<d:getcontentlength>8</d:getcontentlength></d:prop>", 1), "urn:sync:1"),
		"nested-token":       strings.Replace(syncDocument(valid, "urn:sync:1"), "urn:sync:1", "<evil>urn:sync:1</evil>", 1),
		"deep":               syncDocument(strings.Repeat("<x>", davSyncMaxDepth)+strings.Repeat("</x>", davSyncMaxDepth), "urn:sync:1"),
		"directive":          `<!DOCTYPE multistatus>` + syncDocument(valid, "urn:sync:1"),
		"long-href":          syncDocument(syncEntry("/dav/dir/"+strings.Repeat("x", davSyncMaxHref), `"v"`, false), "urn:sync:1"),
		"byte-limit":         syncDocument(valid+strings.Repeat(" ", davSyncMaxBytes), "urn:sync:1"),
		"entry-limit":        syncDocument(strings.Repeat(`<d:response/>`, davSyncMaxEntries+1), "urn:sync:1"),
	}
	for _, href := range []string{"http://evil.invalid/dav/dir/x", "//evil.invalid/dav/dir/x", "/dav/sibling/x", "/dav/dir/nested/x", "/dav/dir/%2F", "/dav/dir/%2e%2e/x", "/dav/dir/x?q=1", "/dav/dir/x?", "/dav/dir/x#", "../x", "/dav/dir/x\\y", "mailto:evil@example.com"} {
		cases["href-"+href] = syncDocument(valid+syncEntry(href, `"bad"`, false), "urn:sync:1")
	}
	for name, body := range cases {
		t.Run(name, func(t *testing.T) {
			b := syncBackend(t, func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(207); fmt.Fprint(w, body) })
			delta, err := b.SyncDirectory(context.Background(), "dir", "urn:sync:old")
			if err == nil || delta.Token != "" || delta.Entries != nil || delta.Deleted != nil || delta.Full {
				t.Fatalf("partial/invalid result accepted: %+v %v", delta, err)
			}
		})
	}
}
func TestWebDAVDirectorySyncInitialDeletionRejected(t *testing.T) {
	b := syncBackend(t, func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(207)
		fmt.Fprint(w, syncDocument(syncStatus("/dav/gone", 404, ""), "urn:sync:1"))
	})
	if delta, err := b.SyncDirectory(context.Background(), "", ""); err == nil || delta.Token != "" {
		t.Fatalf("initial tombstone: %+v %v", delta, err)
	}
}
func TestWebDAVDirectorySyncEscapedHrefsAndRoot(t *testing.T) {
	b := syncBackend(t, func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(207)
		fmt.Fprint(w, syncDocument(syncEntry("/dav/", `"root"`, true)+syncEntry("literal%252F%20%E7%A9%BA", `"v"`, false), "urn:sync:1"))
	})
	delta, err := b.SyncDirectory(context.Background(), "", "")
	if err != nil || len(delta.Entries) != 1 || delta.Entries[0].Path != "literal%2F 空" {
		t.Fatalf("escaped root: %+v %v", delta, err)
	}
}

func TestWebDAVDirectorySyncFallbackListUnchanged(t *testing.T) {
	f, backend := newDAVFixture(t)
	f.add("file", "content", `"v1"`, false)
	b := backend.(*webDAV)
	if _, err := b.SyncDirectory(context.Background(), "", ""); !errors.Is(err, ErrUnsupported) {
		t.Fatal(err)
	}
	before, _ := f.snapshot()
	if _, err := b.SyncDirectory(context.Background(), "", ""); !errors.Is(err, ErrUnsupported) {
		t.Fatal(err)
	}
	after, _ := f.snapshot()
	if len(before) != len(after) {
		t.Fatal("unsupported refresh probed repeatedly")
	}
	entries, err := b.List(context.Background(), "")
	if err != nil || len(entries) != 1 || entries[0].Path != "file" || entries[0].ETag != `"v1"` {
		t.Fatalf("List fallback: %+v %v", entries, err)
	}
}
func TestWebDAVDirectorySyncPermissionIsNotUnsupported(t *testing.T) {
	var calls atomic.Int32
	b := syncBackend(t, func(w http.ResponseWriter, r *http.Request) {
		if calls.Add(1) == 1 {
			w.WriteHeader(403)
			fmt.Fprint(w, `<d:error xmlns:d="DAV:"><d:need-privileges/></d:error>`)
			return
		}
		w.WriteHeader(207)
		fmt.Fprint(w, syncDocument("", "urn:sync:1"))
	})
	if _, err := b.SyncDirectory(context.Background(), "dir", ""); err == nil || errors.Is(err, ErrUnsupported) || errors.Is(err, ErrSyncTokenInvalid) {
		t.Fatalf("permission misclassified: %v", err)
	}
	if _, err := b.SyncDirectory(context.Background(), "dir", ""); err != nil || calls.Load() != 2 {
		t.Fatalf("transient permission poisoned capability: %v", err)
	}
}
func TestWebDAVDirectorySyncManySmallFilesDeltaBudget(t *testing.T) {
	var full strings.Builder
	for i := range 4096 {
		full.WriteString(syncEntry(fmt.Sprintf("/dav/dir/file-%04d", i), `"v1"`, false))
	}
	fullBody := syncDocument(full.String(), "urn:sync:1")
	deltaBody := syncDocument(syncEntry("/dav/dir/file-1234", `"v2"`, false), "urn:sync:2")
	var calls atomic.Int32
	b := syncBackend(t, func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(207)
		if calls.Add(1) == 1 {
			fmt.Fprint(w, fullBody)
		} else {
			fmt.Fprint(w, deltaBody)
		}
	})
	first, err := b.SyncDirectory(context.Background(), "dir", "")
	if err != nil || len(first.Entries) != 4096 {
		t.Fatalf("large full list: count=%d %v", len(first.Entries), err)
	}
	next, err := b.SyncDirectory(context.Background(), "dir", first.Token)
	if err != nil || next.Full || len(next.Entries) != 1 || next.Entries[0].ETag != `"v2"` || b.RequestMetrics().Requests != 2 {
		t.Fatalf("delta budget: %+v %v %+v", next, err, b.RequestMetrics())
	}
	if len(deltaBody)*1000 >= len(fullBody) {
		t.Fatal("delta no longer saves expected directory bandwidth")
	}
	t.Logf("4096 files, one change: full %d bytes, delta %d bytes; one REPORT per refresh, no per-file probes", len(fullBody), len(deltaBody))
}
func TestWebDAVDirectorySyncRetriesReplayToken(t *testing.T) {
	var calls atomic.Int32
	b := syncBackend(t, func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		if !strings.Contains(string(body), "urn:sync:old&amp;opaque") {
			t.Error("retry lost opaque token")
		}
		if calls.Add(1) == 1 {
			w.WriteHeader(429)
			return
		}
		w.WriteHeader(207)
		fmt.Fprint(w, syncDocument("", "urn:sync:next"))
	})
	delta, err := b.SyncDirectory(context.Background(), "dir", "urn:sync:old&opaque")
	if err != nil || delta.Token != "urn:sync:next" || calls.Load() != 2 || b.AdmissionFeedback().ThrottleEpoch != 1 {
		t.Fatalf("REPORT retry: %+v %v", delta, err)
	}
}

func TestWebDAVDirectorySyncTruncatedHTTPBody(t *testing.T) {
	b := syncBackend(t, func(w http.ResponseWriter, r *http.Request) {
		body := syncDocument(syncEntry("/dav/dir/ok", `"v1"`, false), "urn:sync:1")
		w.Header().Set("Content-Length", fmt.Sprint(len(body)+10))
		w.WriteHeader(207)
		fmt.Fprint(w, body)
	})
	delta, err := b.SyncDirectory(context.Background(), "dir", "")
	if !errors.Is(err, io.ErrUnexpectedEOF) || delta.Token != "" || delta.Entries != nil {
		t.Fatalf("truncated transport accepted: %+v %v", delta, err)
	}
}
func TestWebDAVDirectorySyncRejectsInvalidInputBeforeRequest(t *testing.T) {
	var calls atomic.Int32
	b := syncBackend(t, func(w http.ResponseWriter, r *http.Request) { calls.Add(1); t.Error("invalid input reached server") })
	for _, token := range []string{"relative", "urn:sync:bad token", "urn:sync:bad\n", "urn:" + strings.Repeat("x", davSyncMaxToken), "urn:bad%"} {
		if _, err := b.SyncDirectory(context.Background(), "dir", token); !errors.Is(err, ErrSyncTokenInvalid) {
			t.Errorf("token %q: %v", token[:min(len(token), 40)], err)
		}
	}
	for _, dir := range []string{"/absolute", "../escape", "dir//child"} {
		if _, err := b.SyncDirectory(context.Background(), dir, ""); err == nil {
			t.Error("invalid directory accepted")
		}
	}
	if calls.Load() != 0 {
		t.Fatal("invalid input sent requests")
	}
}
func TestWebDAVDirectorySyncUploadTemporariesRemainHidden(t *testing.T) {
	hidden := "/dav/dir/" + uploadTemporaryPrefix + "operation.tmp"
	b := syncBackend(t, func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(207)
		fmt.Fprint(w, syncDocument(syncEntry(hidden, `"v"`, false)+syncStatus(hidden+"-deleted", 404, ""), "urn:sync:1"))
	})
	delta, err := b.SyncDirectory(context.Background(), "dir", "urn:sync:old")
	if err != nil || len(delta.Entries) != 0 || len(delta.Deleted) != 0 || delta.Token != "urn:sync:1" {
		t.Fatalf("temporary namespace leaked: %+v %v", delta, err)
	}
}

func TestWebDAVDirectorySyncEntryLimitAndNestedResponse(t *testing.T) {
	for _, entry := range []string{
		syncEntry("/dav/dir/file", strings.Repeat("v", davSyncMaxEntryBytes), false),
		strings.Replace(syncEntry("/dav/dir/file", `"v1"`, false), "</d:response>", `<d:response><d:href>/dav/dir/lost</d:href></d:response></d:response>`, 1),
	} {
		b := syncBackend(t, func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(207)
			fmt.Fprint(w, syncDocument(entry, "urn:sync:1"))
		})
		delta, err := b.SyncDirectory(context.Background(), "dir", "")
		if err == nil || delta.Token != "" || delta.Entries != nil {
			t.Fatalf("invalid entry accepted: %+v %v", delta, err)
		}
	}
}

func TestWebDAVDirectorySyncInvalidReportDoesNotPublishChildCapability(t *testing.T) {
	var calls atomic.Int32
	b := syncBackend(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		w.WriteHeader(207)
		if r.URL.Path == "/dav/dir/" {
			fmt.Fprint(w, syncDocument(syncStatus("/dav/dir/child/", 403, "supported-report")+syncStatus("/dav/dir/", 507, "number-of-matches-within-limits"), "urn:sync:partial"))
			return
		}
		fmt.Fprint(w, syncDocument("", "urn:sync:child"))
	})
	if delta, err := b.SyncDirectory(context.Background(), "dir", ""); err == nil || delta.Token != "" {
		t.Fatalf("partial accepted: %+v %v", delta, err)
	}
	if _, err := b.SyncDirectory(context.Background(), "dir/child", ""); err != nil || calls.Load() != 2 {
		t.Fatalf("invalid report poisoned child capability: %v (%d)", err, calls.Load())
	}
}
