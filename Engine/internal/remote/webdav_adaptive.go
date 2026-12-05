package remote

import (
	"context"
	"errors"
	"io"
	"net/http"
	"sync"
	"time"
)

// AdmissionFeedback reports explicit HTTP overload even when a later read retry
// succeeds. RetryAfter is the remaining backend-wide cooldown, never negative.
type AdmissionFeedback struct {
	ThrottleEpoch uint64
	RetryAfter    time.Duration
}
type AdmissionReporter interface{ AdmissionFeedback() AdmissionFeedback }

// ThrottleError distinguishes explicit server overload from a broken connection.
// Writes are never replayed: callers must retain the existing ambiguity audit.
type ThrottleError struct {
	StatusCode int
	RetryAfter time.Duration
}

func (e *ThrottleError) Error() string             { return "WebDAV server throttled request" }
func (e *ThrottleError) Unwrap() error             { return ErrOffline }
func (e *ThrottleError) RetryDelay() time.Duration { return e.RetryAfter }

// RequestMetrics counts actual HTTP attempts, including retries and probes.
// It contains no filenames, URLs, credentials, or operation content.
type RequestMetrics struct {
	Limit, Active, Peak            int
	Requests, Completed, Throttles uint64
}
type RequestMetricsReporter interface{ RequestMetrics() RequestMetrics }

const (
	davInitialRequests = 8
	davMaxRequests     = 32
)

// Admission covers streams, not just sockets/headers: HTTP/2 can multiplex many
// streams on one socket. The store owns operation dispatch; this gate bounds
// actual HTTP fanout and shares Retry-After across every method and worker.
type davAdmission struct {
	mu                             sync.Mutex
	changed                        chan struct{}
	limit, active, peak, healthy   int
	requests, completed, throttles uint64
	generation                     uint64
	pauseUntil                     time.Time
	closed                         bool
}

func (a *davAdmission) initialize() {
	if a.changed == nil {
		a.changed = make(chan struct{})
		a.limit = davInitialRequests
	}
}
func (a *davAdmission) signal() { close(a.changed); a.changed = make(chan struct{}) }
func (a *davAdmission) acquire(ctx context.Context) (func(bool), error) {
	for {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		a.mu.Lock()
		a.initialize()
		if a.closed {
			a.mu.Unlock()
			return nil, errors.New("remote backend is closed")
		}
		delay := time.Until(a.pauseUntil)
		if a.active < a.limit && delay <= 0 {
			a.active++
			a.requests++
			if a.active > a.peak {
				a.peak = a.active
			}
			generation, saturated := a.generation, a.active == a.limit
			a.mu.Unlock()
			var once sync.Once
			return func(healthy bool) {
				once.Do(func() {
					a.mu.Lock()
					defer a.mu.Unlock()
					a.active--
					a.completed++
					if healthy && generation == a.generation {
						a.healthy++
						if saturated && a.healthy >= a.limit && a.limit < davMaxRequests {
							a.limit++
							a.healthy = 0
						}
					}
					a.signal()
				})
			}, nil
		}
		changed := a.changed
		a.mu.Unlock()
		if delay > 0 {
			timer := time.NewTimer(delay)
			select {
			case <-ctx.Done():
				timer.Stop()
				return nil, ctx.Err()
			case <-changed:
				timer.Stop()
			case <-timer.C:
			}
		} else {
			select {
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-changed:
			}
		}
	}
}
func (a *davAdmission) observe(status int, retryAfter string, attempt int) {
	if status != http.StatusTooManyRequests && status != http.StatusServiceUnavailable {
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	a.initialize()
	a.throttles++
	a.generation++
	a.healthy = 0
	a.limit = max(1, a.limit/2)
	until := time.Now().Add(davServerRetryDelay(retryAfter, attempt))
	if until.After(a.pauseUntil) {
		a.pauseUntil = until
	}
	a.signal()
}
func (a *davAdmission) close() {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.initialize()
	a.closed = true
	a.signal()
}
func (b *webDAV) AdmissionFeedback() AdmissionFeedback {
	a := &b.admission
	a.mu.Lock()
	defer a.mu.Unlock()
	return AdmissionFeedback{ThrottleEpoch: a.throttles, RetryAfter: max(0, time.Until(a.pauseUntil))}
}
func (b *webDAV) RequestMetrics() RequestMetrics {
	a := &b.admission
	a.mu.Lock()
	defer a.mu.Unlock()
	a.initialize()
	return RequestMetrics{a.limit, a.active, a.peak, a.requests, a.completed, a.throttles}
}

type davAdmittedBody struct {
	io.ReadCloser
	release   func(bool)
	healthy   bool
	remaining int64
}

func (b *davAdmittedBody) Read(data []byte) (int, error) {
	n, err := b.ReadCloser.Read(data)
	if b.remaining > 0 {
		b.remaining -= int64(n)
		if b.remaining == 0 {
			b.release(b.healthy && (err == nil || err == io.EOF))
		}
	}
	if err != nil {
		b.release(b.healthy && err == io.EOF)
	}
	return n, err
}
func (b *davAdmittedBody) Close() error {
	err := b.ReadCloser.Close()
	b.release(b.healthy && err == nil)
	return err
}
