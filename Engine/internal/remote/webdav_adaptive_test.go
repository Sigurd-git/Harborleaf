package remote

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestWebDAVAdmissionBoundsStreamsAndCancellation(t *testing.T) {
	var calls atomic.Int32
	b := syncBackend(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		w.WriteHeader(200)
		w.(http.Flusher).Flush()
		<-r.Context().Done()
	})
	var readers []io.ReadCloser
	defer func() {
		for _, reader := range readers {
			reader.Close()
		}
	}()
	for range davInitialRequests {
		reader, err := b.Open(context.Background(), "stream", 0, -1)
		if err != nil {
			t.Fatal(err)
		}
		readers = append(readers, reader)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Millisecond)
	defer cancel()
	if _, err := b.Open(ctx, "queued", 0, -1); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("queued cancellation: %v", err)
	}
	metrics := b.RequestMetrics()
	if calls.Load() != davInitialRequests || metrics.Active != davInitialRequests || metrics.Peak != davInitialRequests {
		t.Fatalf("stream bound failed: calls=%d %+v", calls.Load(), metrics)
	}
	readers[0].Close()
	reader, err := b.Open(context.Background(), "admitted", 0, -1)
	if err != nil {
		t.Fatal(err)
	}
	readers = append(readers, reader)
	if calls.Load() != davInitialRequests+1 {
		t.Fatal("closing a body failed to release admission")
	}
	for _, reader := range readers {
		reader.Close()
	}
	if metrics = b.RequestMetrics(); metrics.Active != 0 || metrics.Completed != davInitialRequests+1 {
		t.Fatalf("leaked/double-released slots: %+v", metrics)
	}
}
func TestWebDAVAdmissionHTTP2Streams(t *testing.T) {
	var major atomic.Int32
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { major.Store(int32(r.ProtoMajor)); fmt.Fprint(w, "ok") }))
	server.EnableHTTP2 = true
	server.StartTLS()
	defer server.Close()
	backend, err := New(context.Background(), Config{Kind: "webdav", Name: "http2-fixture", Options: map[string]string{"url": server.URL}})
	if err != nil {
		t.Fatal(err)
	}
	defer backend.Close()
	b := backend.(*webDAV)
	// Trust the fixture certificate, preserving verification and ALPN.
	b.transport.TLSClientConfig = server.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
	for range 3 {
		if got := readRemote(t, b, "file", 0, -1); got != "ok" {
			t.Fatal(got)
		}
	}
	if major.Load() != 2 || b.RequestMetrics().Requests != 3 || b.RequestMetrics().Active != 0 {
		t.Fatalf("HTTP/2 request accounting: proto=%d %+v", major.Load(), b.RequestMetrics())
	}
}
func TestWebDAVThrottleFeedbackAndSharedRetryAfter(t *testing.T) {
	var calls atomic.Int32
	b := syncBackend(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		if r.Method == "PUT" {
			io.Copy(io.Discard, r.Body)
			w.Header().Set("Retry-After", "1")
			w.WriteHeader(429)
			return
		}
		fmt.Fprint(w, "ok")
	})
	target, _ := b.target("file", false)
	request, _ := b.request(context.Background(), "PUT", target, strings.NewReader("body"))
	_, err := b.do(request, false)
	var throttle *ThrottleError
	if !errors.As(err, &throttle) || !errors.Is(err, ErrOffline) || throttle.StatusCode != 429 || throttle.RetryAfter != time.Second {
		t.Fatalf("explicit throttle contract: %v", err)
	}
	feedback := b.AdmissionFeedback()
	if feedback.ThrottleEpoch != 1 || feedback.RetryAfter <= 0 || feedback.RetryAfter > time.Second {
		t.Fatalf("feedback: %+v", feedback)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Millisecond)
	defer cancel()
	if _, err := b.Open(ctx, "other-worker", 0, -1); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("cooldown cancellation: %v", err)
	}
	if calls.Load() != 1 {
		t.Fatal("another worker bypassed shared Retry-After")
	}
	ctx2, cancel2 := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel2()
	reader, err := b.Open(ctx2, "after-cooldown", 0, -1)
	if err != nil {
		t.Fatal(err)
	}
	io.Copy(io.Discard, reader)
	reader.Close()
	metrics := b.RequestMetrics()
	if calls.Load() != 2 || metrics.Requests != 2 || metrics.Throttles != 1 || metrics.Limit != 4 || metrics.Active != 0 {
		t.Fatalf("throttle metrics: %+v (%d)", metrics, calls.Load())
	}
}
func TestWebDAVRecoveredReadRetainsThrottleEpoch(t *testing.T) {
	var calls atomic.Int32
	b := syncBackend(t, func(w http.ResponseWriter, r *http.Request) {
		if calls.Add(1) == 1 {
			w.WriteHeader(503)
			return
		}
		fmt.Fprint(w, "ok")
	})
	if got := readRemote(t, b, "read", 0, -1); got != "ok" {
		t.Fatal(got)
	}
	feedback, metrics := b.AdmissionFeedback(), b.RequestMetrics()
	if feedback.ThrottleEpoch != 1 || metrics.Requests != 2 || metrics.Completed != 2 || metrics.Throttles != 1 {
		t.Fatalf("lost retry signal or extra requests: %+v %+v", feedback, metrics)
	}
}
func TestWebDAVNeverReplaysThrottledMutations(t *testing.T) {
	for _, method := range []string{"PUT", "MOVE", "DELETE", "MKCOL"} {
		t.Run(method, func(t *testing.T) {
			var calls atomic.Int32
			b := syncBackend(t, func(w http.ResponseWriter, r *http.Request) {
				calls.Add(1)
				io.Copy(io.Discard, r.Body)
				w.WriteHeader(503)
			})
			target, _ := b.target("file", false)
			request, _ := b.request(context.Background(), method, target, strings.NewReader("body"))
			_, err := b.do(request, false)
			var throttle *ThrottleError
			if !errors.As(err, &throttle) || calls.Load() != 1 || b.RequestMetrics().Active != 0 {
				t.Fatalf("ambiguous mutation replay/leak: %v (%d)", err, calls.Load())
			}
		})
	}
}
func TestWebDAVAdmissionGrowsOnlyUnderDemandAndClosesWaiters(t *testing.T) {
	a := &davAdmission{}
	for range 100 {
		release, err := a.acquire(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		release(true)
	}
	if a.limit != davInitialRequests {
		t.Fatal("serial work grew concurrency")
	}
	for a.limit < davMaxRequests {
		limit := a.limit
		releases := make([]func(bool), 0, limit)
		for range limit {
			release, err := a.acquire(context.Background())
			if err != nil {
				t.Fatal(err)
			}
			releases = append(releases, release)
		}
		for _, release := range releases {
			release(true)
		}
		if a.limit != limit+1 {
			t.Fatalf("healthy saturated window did not grow: %d -> %d", limit, a.limit)
		}
	}
	a.observe(429, "0", 0)
	if a.limit != davMaxRequests/2 {
		t.Fatal("overload did not halve HTTP limit")
	}
	done := make(chan error, 1)
	go func() { _, err := a.acquire(context.Background()); done <- err }()
	a.close()
	select {
	case err := <-done:
		if err == nil {
			t.Fatal("admitted after close")
		}
	case <-time.After(time.Second):
		t.Fatal("close did not wake waiter")
	}
}
func TestWebDAVRetryAfterParsing(t *testing.T) {
	if delay := davServerRetryDelay("120", 0); delay != 120*time.Second {
		t.Fatalf("Retry-After was shortened: %s", delay)
	}
	if delay := retryDelay("-1", 1); delay != 200*time.Millisecond {
		t.Fatal(delay)
	}
	if delay := davServerRetryDelay("9223372036854775807", 0); delay <= 0 {
		t.Fatalf("Retry-After overflow: %s", delay)
	}
	future := time.Now().Add(90 * time.Second).UTC().Format(http.TimeFormat)
	if delay := davServerRetryDelay(future, 0); delay < 88*time.Second || delay > 90*time.Second {
		t.Fatalf("HTTP-date: %s", delay)
	}
}
func TestWebDAVPreflightedBatchRequestMetrics(t *testing.T) {
	for _, preflighted := range []bool{false, true} {
		t.Run(fmt.Sprint(preflighted), func(t *testing.T) {
			f, backend := newDAVFixture(t)
			b := backend.(*webDAV)
			f.add("probe", "seed", `"seed-version"`, false)
			if _, err := b.Stat(context.Background(), "probe"); err != nil {
				t.Fatal(err)
			}
			before := b.RequestMetrics()
			for i := range 16 {
				ctx := WithOperationID(context.Background(), fmt.Sprintf("batch-%d", i))
				var version Version
				var err error
				if preflighted {
					version, err = b.PutPreflighted(ctx, fmt.Sprintf("created-%d", i), strings.NewReader("ours"), 4, &Version{})
				} else {
					version, err = b.Put(ctx, fmt.Sprintf("created-%d", i), strings.NewReader("ours"), 4, &Version{})
				}
				if err != nil || version.Size != 4 || version.ModTime == 0 || version.ETag == "" {
					t.Fatalf("lost commit metadata: %+v %v", version, err)
				}
			}
			want := uint64(16 * 4)
			if preflighted {
				want = 16 * 3
			}
			metrics := b.RequestMetrics()
			if metrics.Requests-before.Requests != want || metrics.Completed != metrics.Requests || metrics.Active != 0 {
				t.Fatalf("batch HTTP requests want %d: before=%+v after=%+v", want, before, metrics)
			}
			t.Logf("16 small files: %d HTTP requests, preflighted=%v; final MOVE and PROPFIND retained", want, preflighted)
		})
	}
}

func TestWebDAVExhaustedReadsExposeRetryDelay(t *testing.T) {
	var calls atomic.Int32
	b := syncBackend(t, func(w http.ResponseWriter, r *http.Request) { calls.Add(1); w.WriteHeader(429) })
	_, err := b.Open(context.Background(), "file", 0, -1)
	var retry interface{ RetryDelay() time.Duration }
	if !errors.As(err, &retry) || retry.RetryDelay() <= 0 || !errors.Is(err, ErrOffline) || calls.Load() != 4 {
		t.Fatalf("exhausted read contract: %v (%d)", err, calls.Load())
	}
	if feedback := b.AdmissionFeedback(); feedback.ThrottleEpoch != 4 || feedback.RetryAfter <= 0 {
		t.Fatalf("feedback: %+v", feedback)
	}
}
