package remote

import (
	"context"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"path"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/rclone/rclone/fs/config/obscure"
)

const propfindBody = `<?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/><d:getcontentlength/><d:getlastmodified/><d:getetag/></d:prop></d:propfind>`

type webDAV struct {
	base                     *url.URL
	user, password           string
	client                   *http.Client
	transport                *http.Transport
	allowUnconditionalWrites bool
	// 0: unknown; 1: probing; 2: rejected a bad precondition;
	// -1: observed ignored preconditions; -2: probe unavailable.
	conditional            atomic.Int32
	probeMu                sync.Mutex
	probeDone              chan struct{}
	closed                 atomic.Bool
	directoryDeletes       sync.Map // stable operation ID -> *directoryDeleteOperation
	destinationConditional atomic.Int32
	destinationProbeGate   chan struct{}
	uploadLocks            sync.Map
	syncCollections        sync.Map // exact collection -> *davSyncCapability
	admission              davAdmission

	// Set after MOVE answered 405 while replacing an existing destination.
	// Cloudreve ignores Overwrite:T and refuses to rename onto a taken name, so
	// later replacements on this connection use a direct PUT instead.
	moveCannotReplace atomic.Bool
}

func newWebDAV(config Config) (Backend, error) {
	base, err := url.Parse(config.Options["url"])
	if err != nil || base == nil || (base.Scheme != "http" && base.Scheme != "https") || base.Host == "" || base.User != nil || base.RawQuery != "" || base.Fragment != "" || base.Opaque != "" {
		return nil, errors.New("invalid WebDAV endpoint")
	}
	if !safeEncodedSegments(base.EscapedPath()) {
		return nil, errors.New("invalid WebDAV endpoint path")
	}
	if strings.EqualFold(config.Options["no_check_certificate"], "true") {
		return nil, errors.New("TLS certificate validation is required")
	}
	root, err := relativePath(strings.TrimPrefix(config.Root, "/"))
	if err != nil {
		return nil, err
	}
	// URL.Path is already decoded once by net/url; Root and operation paths are
	// literal filenames, never pre-escaped strings. EscapedPath encodes each slash-
	// separated segment once, including literal percent characters and Unicode.
	base.Path = strings.TrimSuffix(base.Path, "/")
	if root != "" {
		base.Path += "/" + root
	}
	base.Path += "/"
	base.RawPath = ""
	if !safeURLPath(base.Path) {
		return nil, errors.New("invalid WebDAV root")
	}
	password := ""
	if config.Options["pass"] != "" {
		password, err = obscure.Reveal(config.Options["pass"])
		if err != nil {
			return nil, errors.New("invalid obscured WebDAV password")
		}
	}
	// Caller deadlines bound body streaming. A fixed one-minute client timeout
	// aborts otherwise healthy slow transfers; only an explicit option overrides.
	timeout := time.Duration(0)
	if value := config.Options["timeout"]; value != "" {
		timeout, err = time.ParseDuration(value)
		if err != nil || timeout <= 0 {
			return nil, errors.New("invalid WebDAV timeout")
		}
	}
	allowUnconditionalWrites := false
	if value := config.Options["allow_unconditional_writes"]; value != "" {
		allowUnconditionalWrites, err = strconv.ParseBool(value)
		if err != nil {
			return nil, errors.New("invalid WebDAV allow_unconditional_writes option")
		}
	}
	transport := &http.Transport{
		Proxy:             http.ProxyFromEnvironment,
		DialContext:       (&net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second}).DialContext,
		ForceAttemptHTTP2: true, MaxIdleConns: 128, MaxIdleConnsPerHost: 32, MaxConnsPerHost: 64,
		IdleConnTimeout: 90 * time.Second, TLSHandshakeTimeout: 10 * time.Second,
		ResponseHeaderTimeout: 30 * time.Second, ExpectContinueTimeout: time.Second,
		DisableCompression: true,
	}
	b := &webDAV{base: base, user: config.Options["user"], password: password, transport: transport,
		allowUnconditionalWrites: allowUnconditionalWrites, destinationProbeGate: make(chan struct{}, 1)}
	b.client = &http.Client{Transport: transport, Timeout: timeout,
		// Redirects can leak credentials or change the target of a mutation. DAV
		// requests use exact collection URLs; report any redirect to the caller.
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	return b, nil
}

func safeURLPath(value string) bool {
	if strings.ContainsAny(value, "\x00\r\n") {
		return false
	}
	for _, segment := range strings.Split(value, "/") {
		if segment == "." || segment == ".." {
			return false
		}
	}
	return true
}

func safeEncodedSegments(value string) bool {
	for _, segment := range strings.Split(value, "/") {
		decoded, err := url.PathUnescape(segment)
		if err != nil || strings.Contains(decoded, "/") || !safeURLPath(decoded) {
			return false
		}
	}
	return true
}
func (b *webDAV) target(name string, directory bool) (*url.URL, error) {
	name, err := relativePath(name)
	if err != nil {
		return nil, err
	}
	target := *b.base
	target.Path += name
	if directory && !strings.HasSuffix(target.Path, "/") {
		target.Path += "/"
	}
	target.RawPath = ""
	return &target, nil
}
func (b *webDAV) request(ctx context.Context, method string, target *url.URL, body io.Reader) (*http.Request, error) {
	request, err := http.NewRequestWithContext(ctx, method, target.String(), body)
	if err != nil {
		return nil, remoteError(method, err)
	}
	if b.user != "" || b.password != "" {
		request.SetBasicAuth(b.user, b.password)
	}
	request.Header.Set("User-Agent", "harborleaf-engine")
	request.Header.Set("Accept-Encoding", "identity")
	return request, nil
}

func retryDelay(header string, attempt int) time.Duration {
	return min(30*time.Second, davServerRetryDelay(header, attempt))
}

// Preserve the legacy bounded helper while admission honors the server's full
// Retry-After. Caller cancellation/deadlines bound long cooldowns.
func davServerRetryDelay(header string, attempt int) time.Duration {
	delay := 100 * time.Millisecond << attempt
	if seconds, err := strconv.ParseInt(header, 10, 64); err == nil && seconds >= 0 {
		if seconds > int64((time.Duration(1<<63-1))/time.Second) {
			seconds = int64((time.Duration(1<<63 - 1)) / time.Second)
		}
		if requested := time.Duration(seconds) * time.Second; requested > delay {
			delay = requested
		}
	} else if date, err := http.ParseTime(header); err == nil {
		if requested := time.Until(date); requested > delay {
			delay = requested
		}
	}
	return delay
}

// Only replay reads. An EOF or even an HTTP error after a mutation can mean the
// server committed it; never resend a streaming PUT or hide that uncertainty.
func (b *webDAV) do(request *http.Request, retryRead bool) (*http.Response, error) {
	if b.closed.Load() {
		return nil, errors.New("remote backend is closed")
	}
	redirected := false
	client := b.client
	if _, bounded := request.Context().Deadline(); bounded && client.Timeout > 0 {
		// An explicit legacy timeout option is a fallback for unbounded callers;
		// it must not shorten the sync/download caller's streaming deadline.
		scoped := *client
		scoped.Timeout = 0
		client = &scoped
	}
	for attempt := 0; ; attempt++ {
		release, err := b.admission.acquire(request.Context())
		if err != nil {
			return nil, remoteError(request.Method, err)
		}
		response, err := client.Do(request)
		if err != nil {
			release(false)
			return nil, remoteError(request.Method, err)
		}
		b.admission.observe(response.StatusCode, response.Header.Get("Retry-After"), attempt)
		response.Body = &davAdmittedBody{ReadCloser: response.Body, release: release, healthy: response.StatusCode >= 200 && response.StatusCode < 300, remaining: response.ContentLength}
		// Collections commonly redirect /dir to /dir/. Follow only that exact
		// canonicalization on reads, with the same origin and no query/userinfo.
		if retryRead && !redirected && isRedirect(response.StatusCode) {
			location, err := response.Location()
			if err == nil && location.User == nil && location.RawQuery == "" && location.Fragment == "" &&
				strings.EqualFold(location.Scheme, request.URL.Scheme) && strings.EqualFold(location.Host, request.URL.Host) &&
				location.Path == request.URL.Path+"/" && safeEncodedSegments(location.EscapedPath()) {
				if err := consumeResponse(response); err != nil {
					return nil, err
				}
				request = request.Clone(request.Context())
				request.URL = location
				if request.GetBody != nil {
					request.Body, err = request.GetBody()
					if err != nil {
						return nil, remoteError(request.Method, err)
					}
				}
				redirected = true
				continue
			}
		}
		if !retryRead || attempt >= 3 || (response.StatusCode != 429 && response.StatusCode != 503) {
			if response.StatusCode == 429 || response.StatusCode == 503 {
				delay := davServerRetryDelay(response.Header.Get("Retry-After"), attempt)
				_ = consumeResponse(response)
				return nil, &ThrottleError{StatusCode: response.StatusCode, RetryAfter: delay}
			}
			return response, nil
		}
		delay := davServerRetryDelay(response.Header.Get("Retry-After"), attempt)
		_, _ = io.Copy(io.Discard, io.LimitReader(response.Body, 64<<10))
		_ = response.Body.Close()
		timer := time.NewTimer(delay)
		select {
		case <-request.Context().Done():
			timer.Stop()
			return nil, remoteError(request.Method, request.Context().Err())
		case <-timer.C:
		}
		request = request.Clone(request.Context())
		if request.GetBody != nil {
			request.Body, err = request.GetBody()
			if err != nil {
				return nil, remoteError(request.Method, err)
			}
		}
	}
}

func isRedirect(status int) bool {
	return status == 301 || status == 302 || status == 307 || status == 308
}

func consumeResponse(response *http.Response) error {
	// Fully consume normal empty/small mutation responses to reuse connections.
	// Oversized responses are bounded; Close discards that connection if needed.
	_, err := io.Copy(io.Discard, io.LimitReader(response.Body, 64<<10))
	closeErr := response.Body.Close()
	if err != nil {
		return remoteError("response", err)
	}
	return remoteError("response", closeErr)
}

type davProperty struct {
	ResourceType struct {
		Collection *struct{} `xml:"DAV: collection"`
	} `xml:"DAV: resourcetype"`
	Size     string `xml:"DAV: getcontentlength"`
	Modified string `xml:"DAV: getlastmodified"`
	ETag     string `xml:"DAV: getetag"`
}
type davPropstat struct {
	Status     string      `xml:"DAV: status"`
	Properties davProperty `xml:"DAV: prop"`
}
type davResponse struct {
	Href       string        `xml:"DAV: href"`
	Status     string        `xml:"DAV: status"`
	Properties []davPropstat `xml:"DAV: propstat"`
}
type davMultistatus struct {
	XMLName   xml.Name      `xml:"DAV: multistatus"`
	Responses []davResponse `xml:"DAV: response"`
}

func davStatus(value string) int {
	parts := strings.Fields(value)
	if len(parts) < 2 {
		return 0
	}
	status, _ := strconv.Atoi(parts[1])
	return status
}

// Resolve hrefs once, rejecting different origins, dot traversal, encoded
// separators and anything outside the configured collection. A literal %2F in
// a filename arrives as %252F and is retained rather than decoded a second time.
func (b *webDAV) hrefPath(href string, requested *url.URL) (string, error) {
	reference, err := url.Parse(href)
	if err != nil || reference == nil || href == "" || reference.User != nil || reference.RawQuery != "" || reference.Fragment != "" || !safeURLPath(reference.Path) {
		return "", errors.New("invalid WebDAV href")
	}
	if !safeEncodedSegments(reference.EscapedPath()) {
		return "", errors.New("invalid WebDAV href segment")
	}
	resolved := requested.ResolveReference(reference)
	if !strings.EqualFold(resolved.Scheme, b.base.Scheme) || !strings.EqualFold(resolved.Host, b.base.Host) || !safeURLPath(resolved.Path) {
		return "", errors.New("WebDAV href escaped remote origin")
	}
	root := strings.TrimSuffix(b.base.Path, "/")
	resolvedPath := strings.TrimSuffix(resolved.Path, "/")
	if resolvedPath == root {
		return "", nil
	}
	if !strings.HasPrefix(resolvedPath, root+"/") {
		return "", errors.New("WebDAV href escaped remote root")
	}
	return relativePath(strings.TrimPrefix(resolvedPath, root+"/"))
}

func (b *webDAV) propfind(ctx context.Context, name string, depth string) ([]Entry, error) {
	target, err := b.target(name, depth == "1" || name == "")
	if err != nil {
		return nil, err
	}
	request, err := b.request(ctx, "PROPFIND", target, strings.NewReader(propfindBody))
	if err != nil {
		return nil, err
	}
	request.Header.Set("Depth", depth)
	request.Header.Set("Content-Type", "application/xml; charset=utf-8")
	response, err := b.do(request, true)
	if err != nil {
		return nil, err
	}
	if response.StatusCode != http.StatusMultiStatus {
		_ = consumeResponse(response)
		return nil, statusError("PROPFIND", response.StatusCode)
	}
	target = response.Request.URL
	defer response.Body.Close()
	var document davMultistatus
	if err := xml.NewDecoder(response.Body).Decode(&document); err != nil {
		return nil, remoteError("PROPFIND decode", err)
	}
	// Consume the remainder so truncation after a valid XML document is still an
	// error, rather than treating lost response bytes as a successful read.
	if _, err := io.Copy(io.Discard, response.Body); err != nil {
		return nil, remoteError("PROPFIND response", err)
	}
	entries := make([]Entry, 0, len(document.Responses))
	seen := map[string]bool{}
	for _, item := range document.Responses {
		itemPath, err := b.hrefPath(strings.TrimSpace(item.Href), target)
		if err != nil {
			return nil, err
		}
		if status := davStatus(item.Status); status != 0 && (status < 200 || status >= 300) {
			return nil, statusError("PROPFIND entry", status)
		}
		if seen[itemPath] {
			return nil, errors.New("duplicate WebDAV href")
		}
		seen[itemPath] = true
		version := Version{Exists: true}
		hasProperties := false
		for _, properties := range item.Properties {
			if status := davStatus(properties.Status); status < 200 || status >= 300 {
				continue
			}
			hasProperties = true
			if properties.Properties.ResourceType.Collection != nil {
				version.IsDir = true
			}
			if value := strings.TrimSpace(properties.Properties.Size); value != "" {
				size, err := strconv.ParseInt(value, 10, 64)
				if err != nil || size < 0 {
					return nil, errors.New("invalid WebDAV content length")
				}
				version.Size = size
			}
			if value := strings.TrimSpace(properties.Properties.Modified); value != "" {
				if modTime, err := http.ParseTime(value); err == nil {
					version.ModTime = modTime.UnixNano()
				}
			}
			if value := strings.TrimSpace(properties.Properties.ETag); value != "" {
				version.ETag = normalizeETag(value)
			}
		}
		if !hasProperties {
			return nil, errors.New("WebDAV entry has no readable properties")
		}
		entries = append(entries, Entry{Path: itemPath, Version: version})
	}
	return entries, nil
}

func strongETag(value string) bool {
	if len(value) < 2 || value[0] != '"' || value[len(value)-1] != '"' {
		return false
	}
	for _, r := range value[1 : len(value)-1] {
		if r == '"' || r <= 0x20 || r == 0x7f {
			return false
		}
	}
	return true
}

// A strong ETag alone does not prove the server obeys conditions. Read-only
// HEAD probes verify both If-Match and If-None-Match without touching data;
// PROPFIND is the fallback when HEAD is unavailable. A real conditional request
// returning 412 can also establish rejection. This is per endpoint evidence,
// not a universal promise about every method on a heterogeneous server.
func (b *webDAV) probeConditional(ctx context.Context, name, etag string) {
	etag = normalizeETag(etag)
	if !strongETag(etag) {
		return
	}
	b.probeMu.Lock()
	if current := b.conditional.Load(); current != 0 {
		done := b.probeDone
		b.probeMu.Unlock()
		if current == 1 {
			select {
			case <-done:
			case <-ctx.Done():
			}
		}
		return
	}
	done := make(chan struct{})
	b.probeDone = done
	b.conditional.Store(1)
	b.probeMu.Unlock()
	state := int32(-2)
	defer func() {
		if state == -1 {
			b.conditional.Store(-1)
		} else {
			b.conditional.CompareAndSwap(1, state)
		}
		close(done)
	}()
	target, err := b.target(name, false)
	if err != nil {
		return
	}
	probe := `"harborleaf-condition-probe"`
	if probe == etag {
		probe = `"harborleaf-condition-probe-2"`
	}
	method := "HEAD"
	for _, condition := range []struct{ header, value string }{{"If-Match", probe}, {"If-None-Match", "*"}} {
		status, err := b.readOnlyCondition(ctx, method, target, condition.header, condition.value)
		if err != nil {
			state = 0
			return
		}
		if status == 405 || status == 501 {
			method = "PROPFIND"
			status, err = b.readOnlyCondition(ctx, method, target, condition.header, condition.value)
			if err != nil {
				state = 0
				return
			}
		}
		if status == 412 || (condition.header == "If-None-Match" && status == 304) {
			continue
		}
		if status >= 200 && status < 300 {
			state = -1
		}
		return
	}
	state = 2
}

func (b *webDAV) readOnlyCondition(ctx context.Context, method string, target *url.URL, header, value string) (int, error) {
	var body io.Reader
	if method == "PROPFIND" {
		body = strings.NewReader(propfindBody)
	}
	request, err := b.request(ctx, method, target, body)
	if err != nil {
		return 0, err
	}
	if method == "PROPFIND" {
		request.Header.Set("Depth", "0")
		request.Header.Set("Content-Type", "application/xml; charset=utf-8")
	}
	request.Header.Set(header, value)
	response, err := b.do(request, true)
	if err != nil {
		return 0, err
	}
	if err := consumeResponse(response); err != nil {
		return 0, err
	}
	return response.StatusCode, nil
}

func (b *webDAV) List(ctx context.Context, dir string) ([]Entry, error) {
	return b.list(ctx, dir, false)
}

func (b *webDAV) list(ctx context.Context, dir string, includeUploads bool) ([]Entry, error) {
	dir, err := relativePath(dir)
	if err != nil {
		return nil, err
	}
	entries, err := b.propfind(ctx, dir, "1")
	if err != nil {
		return nil, err
	}
	result := make([]Entry, 0, len(entries))
	for _, entry := range entries {
		if entry.Path == dir {
			if !entry.IsDir {
				return nil, ErrConflict
			}
			b.probeConditional(ctx, entry.Path, entry.ETag)
			continue
		}
		parent := path.Dir(entry.Path)
		if parent == "." {
			parent = ""
		}
		if parent != dir {
			return nil, errors.New("WebDAV depth-one response contains unrelated entry")
		}
		if !includeUploads && reservedUpload(entry.Path) {
			continue
		}
		b.probeConditional(ctx, entry.Path, entry.ETag)
		result = append(result, entry)
	}
	sort.Slice(result, func(i, j int) bool { return result[i].Path < result[j].Path })
	return result, nil
}
func (b *webDAV) Stat(ctx context.Context, name string) (Version, error) {
	name, err := relativePath(name)
	if err != nil {
		return Version{}, err
	}
	entries, err := b.propfind(ctx, name, "0")
	if err != nil {
		return Version{}, err
	}
	if len(entries) != 1 || entries[0].Path != name {
		return Version{}, errors.New("invalid WebDAV depth-zero response")
	}
	b.probeConditional(ctx, name, entries[0].ETag)
	return entries[0].Version, nil
}

func (b *webDAV) Open(ctx context.Context, name string, offset, length int64) (io.ReadCloser, error) {
	return b.open(ctx, name, offset, length, "")
}

// Both read paths share URL encoding, range validation, retries and streaming.
// Only an ordinary zero-length read needs Stat; a versioned one must issue GET
// to evaluate If-Match, even though it returns no bytes.
func (b *webDAV) open(ctx context.Context, name string, offset, length int64, ifMatch string) (io.ReadCloser, error) {
	if err := validRange(offset, length); err != nil {
		return nil, err
	}
	target, err := b.target(name, false)
	if err != nil {
		return nil, err
	}
	if length == 0 && ifMatch == "" {
		if _, err := b.Stat(ctx, name); err != nil {
			return nil, err
		}
		return io.NopCloser(strings.NewReader("")), nil
	}
	request, err := b.request(ctx, "GET", target, nil)
	if err != nil {
		return nil, err
	}
	if ifMatch != "" {
		request.Header.Set("If-Match", ifMatch)
	}
	if length != 0 && (offset > 0 || length > 0) {
		value := fmt.Sprintf("bytes=%d-", offset)
		if length > 0 {
			value += strconv.FormatInt(offset+length-1, 10)
		}
		request.Header.Set("Range", value)
	}
	response, err := b.do(request, true)
	if err != nil {
		return nil, err
	}
	if response.StatusCode != 200 && response.StatusCode != 206 {
		_ = consumeResponse(response)
		return nil, statusError("GET", response.StatusCode)
	}
	if etag := normalizeETag(response.Header.Get("ETag")); ifMatch != "" && etag != "" && etag != ifMatch {
		// A contradictory response is read-only evidence that this endpoint did
		// not enforce the requested version. Never expose its bytes or silently
		// fall back; the caller must reevaluate metadata/hash via the slow path.
		b.conditional.Store(-1)
		_ = response.Body.Close()
		return nil, ErrConflict
	}
	if response.StatusCode == 206 {
		// Never return bytes at the wrong offset when a server supplies a bogus
		// Content-Range. A 200 means Range was ignored and requires a local skip.
		var start, end int64
		if _, err := fmt.Sscanf(response.Header.Get("Content-Range"), "bytes %d-%d/", &start, &end); err != nil || start != offset || end < start {
			_ = response.Body.Close()
			return nil, errors.New("invalid WebDAV Content-Range")
		}
	} else if offset > 0 && length != 0 {
		if _, err := io.CopyN(io.Discard, response.Body, offset); err != nil {
			_ = response.Body.Close()
			if err == io.EOF {
				return io.NopCloser(strings.NewReader("")), nil
			}
			return nil, remoteError("GET skip", err)
		}
	}
	var reader io.Reader = response.Body
	if length >= 0 {
		reader = io.LimitReader(reader, length)
	}
	return &remoteReader{Reader: reader, closer: response.Body}, nil
}

func (b *webDAV) conditions(ctx context.Context, request *http.Request, name string, expected *Version) error {
	if expected == nil {
		return nil
	}
	if !expected.Exists {
		if request.Method != "PUT" {
			return ErrConflict
		}
		b.probeMu.Lock()
		current, done := b.conditional.Load(), b.probeDone
		b.probeMu.Unlock()
		if current == 1 {
			select {
			case <-done:
			case <-ctx.Done():
				return remoteError(request.Method, ctx.Err())
			}
		}
		if b.conditional.Load() == -1 {
			return b.ignoredConditions()
		}
		request.Header.Set("If-None-Match", "*")
		return nil
	}
	if etag := normalizeETag(expected.ETag); strongETag(etag) {
		b.probeConditional(ctx, name, etag)
		if err := ctx.Err(); err != nil {
			return remoteError(request.Method, err)
		}
		if b.conditional.Load() == -1 {
			return b.ignoredConditions()
		}
		request.Header.Set("If-Match", etag)
	}
	// Weak/absent ETags are metadata only. The caller must compare metadata/hash
	// before and verify after mutation; they cannot be promoted to If-Match.
	return nil
}

// Only a read-only probe can select this fallback, before sending a mutation.
// The opt-in caller must preflight metadata/hash and verify ambiguous results;
// no HTTP precondition protects the remaining check-to-commit window. We omit
// condition headers and keep Conditional false, without replaying a failed PUT,
// MOVE or DELETE. Servers that enforce conditions still receive those headers.
func (b *webDAV) ignoredConditions() error {
	if b.allowUnconditionalWrites {
		return nil
	}
	return ErrUnsupported
}

func (b *webDAV) mutation(request *http.Request) (*http.Response, error) {
	response, err := b.do(request, false)
	if err != nil {
		return nil, err
	}
	if response.StatusCode == 412 && (request.Header.Get("If-Match") != "" || request.Header.Get("If-None-Match") != "") {
		b.conditional.Store(2)
	}
	if response.StatusCode < 200 || response.StatusCode >= 300 || response.StatusCode == 207 {
		_ = consumeResponse(response)
		// A multistatus mutation can include failed members; do not claim success.
		return nil, statusError(request.Method, response.StatusCode)
	}
	if err := consumeResponse(response); err != nil {
		return nil, err
	}
	return response, nil
}
func (b *webDAV) Put(ctx context.Context, name string, input io.Reader, size int64, expected *Version) (Version, error) {
	if reservedUpload(name) {
		return Version{}, ErrConflict
	}
	if _, supplied := ctx.Value(operationIDKey{}).(string); supplied {
		return b.putStaged(ctx, name, input, size, expected)
	}
	return b.putDirect(ctx, name, input, size, expected)
}

// Legacy calls without a journal ID still use direct DAV PUT. Engine uploads
// must attach WithOperationID to isolate partial writes in the reserved sibling.
func (b *webDAV) putDirect(ctx context.Context, name string, input io.Reader, size int64, expected *Version) (Version, error) {
	return b.putContent(ctx, name, input, size, expected, false)
}

// An operation-owned temporary needs a source version for conditional MOVE,
// not a persisted timestamp. The final destination is always fully statted.
func (b *webDAV) putTemporary(ctx context.Context, name string, input io.Reader, size int64) (Version, error) {
	return b.putContent(ctx, name, input, size, nil, true)
}

func (b *webDAV) putContent(ctx context.Context, name string, input io.Reader, size int64, expected *Version, temporary bool) (Version, error) {
	name, err := relativePath(name)
	if err != nil {
		return Version{}, err
	}
	if name == "" || size < -1 {
		return Version{}, ErrConflict
	}
	target, err := b.target(name, false)
	if err != nil {
		return Version{}, err
	}
	// Wrap the reader so net/http never supplies GetBody: a PUT is streamed once.
	request, err := b.request(ctx, "PUT", target, struct{ io.Reader }{input})
	if err != nil {
		return Version{}, err
	}
	request.ContentLength = size
	if size == 0 {
		request.Body = http.NoBody
	}
	request.Header.Set("Content-Type", "application/octet-stream")
	if err := b.conditions(ctx, request, name, expected); err != nil {
		return Version{}, err
	}
	response, err := b.mutation(request)
	if err != nil {
		return Version{}, err
	}
	if etag := normalizeETag(response.Header.Get("ETag")); temporary && size >= 0 && strongETag(etag) {
		b.probeConditional(ctx, name, etag)
		if b.Conditional() {
			return Version{Exists: true, Size: size, ETag: etag}, nil
		}
	}
	// DAV PUT commonly omits Last-Modified. Persist a full comparison baseline,
	// using the returned ETag to reject a concurrent version seen by this Stat.
	// Without a response ETag, metadata alone cannot eliminate that CAS window.
	version, err := b.Stat(ctx, name)
	if err != nil {
		return Version{}, err
	}
	if version.IsDir || (size >= 0 && version.Size != size) ||
		(normalizeETag(response.Header.Get("ETag")) != "" && normalizeETag(response.Header.Get("ETag")) != version.ETag) {
		return Version{}, ErrConflict
	}
	return version, nil
}
func (b *webDAV) Mkdir(ctx context.Context, name string) error {
	target, err := b.target(name, true)
	if err != nil {
		return err
	}
	request, err := b.request(ctx, "MKCOL", target, nil)
	if err != nil {
		return err
	}
	_, err = b.mutation(request)
	if errors.Is(err, ErrUnsupported) {
		// RFC 4918 uses 405 for an existing collection; only accept after Stat.
		if version, statErr := b.Stat(ctx, name); statErr == nil && version.IsDir {
			return nil
		}
	}
	return err
}
func (b *webDAV) Move(ctx context.Context, source, destination string, expected *Version) error {
	source, err := relativePath(source)
	if err != nil {
		return err
	}
	destination, err = relativePath(destination)
	if err != nil {
		return err
	}
	if source == "" || destination == "" {
		return ErrConflict
	}
	version, err := b.Stat(ctx, source)
	if err != nil {
		return err
	}
	target, err := b.target(source, version.IsDir)
	if err != nil {
		return err
	}
	dest, err := b.target(destination, version.IsDir)
	if err != nil {
		return err
	}
	request, err := b.request(ctx, "MOVE", target, nil)
	if err != nil {
		return err
	}
	request.Header.Set("Destination", dest.String())
	request.Header.Set("Overwrite", "F")
	if err := b.conditions(ctx, request, source, expected); err != nil {
		return err
	}
	_, err = b.mutation(request)
	return err
}
func (b *webDAV) Delete(ctx context.Context, name string, expected *Version) error {
	name, err := relativePath(name)
	if err != nil {
		return err
	}
	if name == "" {
		return ErrConflict
	}
	version, err := b.Stat(ctx, name)
	if err != nil {
		return err
	}
	// Standard DAV DELETE recursively removes collections. A preceding empty
	// listing cannot protect files arriving before DELETE, so no directory DELETE.
	if version.IsDir {
		return ErrUnsupported
	}
	target, err := b.target(name, false)
	if err != nil {
		return err
	}
	request, err := b.request(ctx, "DELETE", target, nil)
	if err != nil {
		return err
	}
	if err := b.conditions(ctx, request, name, expected); err != nil {
		return err
	}
	_, err = b.mutation(request)
	return err
}
func (b *webDAV) Conditional() bool { return b.conditional.Load() == 2 }
func (b *webDAV) Close() error {
	b.closed.Store(true)
	b.admission.close()
	b.transport.CloseIdleConnections()
	return nil
}
