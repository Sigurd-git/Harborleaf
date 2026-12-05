package remote

import (
	"bytes"
	"context"
	"encoding/xml"
	"errors"
	"io"
	"net/http"
	"net/url"
	"path"
	"sort"
	"strconv"
	"strings"
	"sync/atomic"
	"unicode"
)

const (
	davSyncMaxBytes      = 16 << 20
	davSyncMaxEntries    = 100000
	davSyncMaxEntryBytes = 64 << 10
	davSyncMaxToken      = 8 << 10
	davSyncMaxHref       = 16 << 10
	davSyncMaxDepth      = 32
)

// Capability evidence belongs to the exact collection, never the endpoint.
// Serialize discovery for one collection so unsupported servers see one REPORT,
// even when several refreshers arrive together. No OPTIONS/PROPFIND round trip
// is needed: REPORT itself establishes support. Failures other than explicit
// unsupported-report evidence are not permanently cached.
type davSyncCapability struct {
	gate        chan struct{}
	unsupported atomic.Bool // parent reports can publish child capability evidence
}

func (b *webDAV) syncCapability(dir string) *davSyncCapability {
	value, _ := b.syncCollections.LoadOrStore(dir, &davSyncCapability{gate: make(chan struct{}, 1)})
	return value.(*davSyncCapability)
}

var _ DirectorySyncer = (*webDAV)(nil)

func validDAVSyncToken(token string) bool {
	if token == "" || len(token) > davSyncMaxToken || strings.IndexFunc(token, unicode.IsSpace) >= 0 {
		return false
	}
	for _, r := range token {
		if unicode.IsControl(r) {
			return false
		}
	}
	parsed, err := url.Parse(token)
	if err != nil || parsed.Scheme == "" || strings.ContainsAny(token, "<>\"{}|\\^`") {
		return false
	}
	// net/url treats opaque URIs specially and does not validate their percent
	// escapes (e.g. urn:bad%). Check syntax without interpreting the token.
	_, err = url.PathUnescape(token)
	return err == nil
}

func (b *webDAV) SyncDirectory(ctx context.Context, dir, token string) (DirectoryDelta, error) {
	dir, err := relativePath(dir)
	if err != nil {
		return DirectoryDelta{}, err
	}
	if token != "" && !validDAVSyncToken(token) {
		return DirectoryDelta{}, ErrSyncTokenInvalid
	}
	capability := b.syncCapability(dir)
	select {
	case capability.gate <- struct{}{}:
	case <-ctx.Done():
		return DirectoryDelta{}, ctx.Err()
	}
	defer func() { <-capability.gate }()
	if capability.unsupported.Load() {
		return DirectoryDelta{}, ErrUnsupported
	}
	target, err := b.target(dir, true)
	if err != nil {
		return DirectoryDelta{}, err
	}
	var body bytes.Buffer
	body.WriteString(`<d:sync-collection xmlns:d="DAV:"><d:sync-token>`)
	if err := xml.EscapeText(&body, []byte(token)); err != nil {
		return DirectoryDelta{}, err
	}
	body.WriteString(`</d:sync-token><d:sync-level>1</d:sync-level><d:prop><d:resourcetype/><d:getcontentlength/><d:getlastmodified/><d:getetag/></d:prop></d:sync-collection>`)
	request, err := b.request(ctx, "REPORT", target, strings.NewReader(body.String()))
	if err != nil {
		return DirectoryDelta{}, err
	}
	request.Header.Set("Depth", "0")
	request.Header.Set("Content-Type", "application/xml; charset=utf-8")
	response, err := b.do(request, true)
	if err != nil {
		return DirectoryDelta{}, err
	}
	if response.StatusCode == http.StatusNotFound {
		// Some DAV routers return 404 for an unregistered REPORT method. Check
		// the collection itself before remembering to use ordinary listings.
		if err := consumeResponse(response); err != nil {
			return DirectoryDelta{}, err
		}
		collection, err := b.Stat(ctx, dir)
		if err != nil {
			return DirectoryDelta{}, err
		}
		if !collection.Exists || !collection.IsDir {
			return DirectoryDelta{}, ErrNotFound
		}
		capability.unsupported.Store(true)
		return DirectoryDelta{}, ErrUnsupported
	}
	if response.StatusCode == http.StatusMethodNotAllowed || response.StatusCode == http.StatusNotImplemented {
		_ = consumeResponse(response)
		capability.unsupported.Store(true)
		return DirectoryDelta{}, ErrUnsupported
	}
	defer response.Body.Close()
	// Bound even error documents; never search raw text for precondition names.
	data, err := io.ReadAll(io.LimitReader(response.Body, davSyncMaxBytes+1))
	if err != nil {
		return DirectoryDelta{}, remoteError("REPORT response", err)
	}
	if len(data) > davSyncMaxBytes {
		return DirectoryDelta{}, errors.New("WebDAV sync response exceeds byte limit")
	}
	if response.StatusCode != http.StatusMultiStatus {
		if response.StatusCode == http.StatusForbidden {
			if err := validateDAVSyncXML(data); err == nil {
				var failure davSyncError
				if xml.Unmarshal(data, &failure) == nil {
					if failure.InvalidToken != nil {
						return DirectoryDelta{}, ErrSyncTokenInvalid
					}
					if failure.Unsupported != nil {
						capability.unsupported.Store(true)
						return DirectoryDelta{}, ErrUnsupported
					}
				}
			}
		}
		return DirectoryDelta{}, statusError("REPORT", response.StatusCode)
	}
	delta, unsupportedChildren, err := b.decodeDirectoryDelta(data, dir, response.Request.URL, token == "")
	if err != nil {
		return DirectoryDelta{}, err
	}
	// Publish capability side effects only after validating the entire report.
	for _, child := range unsupportedChildren {
		// A child can simultaneously be refreshed independently. Avoid acquiring its
		// gate while holding the parent's (arbitrary nested collection lock order).
		b.syncCapability(child).unsupported.Store(true)
	}
	return delta, nil
}

type davSyncError struct {
	XMLName      xml.Name  `xml:"DAV: error"`
	InvalidToken *struct{} `xml:"DAV: valid-sync-token"`
	Unsupported  *struct{} `xml:"DAV: supported-report"`
	Traversal    *struct{} `xml:"DAV: sync-traversal-supported"`
}

type davSyncResourceType struct {
	Collections []struct{} `xml:"DAV: collection"`
	Other       []struct{} `xml:",any"`
}
type davSyncProp struct {
	Types    []davSyncResourceType `xml:"DAV: resourcetype"`
	Sizes    []string              `xml:"DAV: getcontentlength"`
	Modified []string              `xml:"DAV: getlastmodified"`
	ETags    []string              `xml:"DAV: getetag"`
}
type davSyncPropstat struct {
	Statuses     []string      `xml:"DAV: status"`
	Props        []davSyncProp `xml:"DAV: prop"`
	Descriptions []string      `xml:"DAV: responsedescription"`
	Other        []struct{}    `xml:",any"`
}
type davSyncResponse struct {
	Hrefs        []string          `xml:"DAV: href"`
	Statuses     []string          `xml:"DAV: status"`
	Props        []davSyncPropstat `xml:"DAV: propstat"`
	Errors       []davSyncError    `xml:"DAV: error"`
	Descriptions []string          `xml:"DAV: responsedescription"`
	Other        []struct{}        `xml:",any"`
}

// Validate the entire bounded document before decoding response slices. This
// caps allocations by response count, rejects DTDs/deep nesting, and rejects
// extra roots/trailing garbage that encoding/xml.Decode alone would ignore.
func validateDAVSyncXML(data []byte) error {
	decoder := xml.NewDecoder(bytes.NewReader(data))
	depth, roots, responses := 0, 0, 0
	var responseStart int64
	var stack []xml.Name
	for {
		offset := decoder.InputOffset()
		token, err := decoder.Token()
		if err == io.EOF {
			break
		}
		if err != nil {
			return errors.New("invalid WebDAV sync XML")
		}
		switch item := token.(type) {
		case xml.StartElement:
			if len(stack) > 0 {
				parent := stack[len(stack)-1]
				if parent.Space == "DAV:" {
					switch parent.Local {
					case "href", "sync-token", "status", "getcontentlength", "getlastmodified", "getetag":
						return errors.New("nested WebDAV sync scalar")
					}
				}
			}
			stack = append(stack, item.Name)
			depth++
			if depth == 1 {
				roots++
			}
			if depth == 2 && item.Name == (xml.Name{Space: "DAV:", Local: "response"}) {
				responses++
				responseStart = offset
			}
			if roots > 1 || depth > davSyncMaxDepth || responses > davSyncMaxEntries {
				return errors.New("WebDAV sync XML exceeds structural limits")
			}
		case xml.EndElement:
			if depth == 2 && item.Name == (xml.Name{Space: "DAV:", Local: "response"}) && decoder.InputOffset()-responseStart > davSyncMaxEntryBytes {
				return errors.New("WebDAV sync entry exceeds byte limit")
			}
			depth--
			stack = stack[:len(stack)-1]
		case xml.Directive:
			return errors.New("WebDAV sync XML directives are unsupported")
		case xml.ProcInst:
			if item.Target != "xml" || roots != 0 {
				return errors.New("invalid WebDAV sync XML instruction")
			}
		case xml.CharData:
			if depth == 0 && strings.TrimSpace(string(item)) != "" {
				return errors.New("invalid WebDAV sync XML suffix")
			}
		}
	}
	if depth != 0 || roots != 1 {
		return errors.New("incomplete WebDAV sync XML")
	}
	return nil
}

func syncDAVStatus(statuses []string) (int, error) {
	if len(statuses) != 1 {
		return 0, errors.New("invalid WebDAV sync status count")
	}
	fields := strings.Fields(statuses[0])
	if len(fields) < 2 {
		return 0, errors.New("invalid WebDAV sync status")
	}
	_, _, ok := http.ParseHTTPVersion(fields[0])
	status, err := strconv.Atoi(fields[1])
	if !ok || err != nil || len(fields[1]) != 3 || status < 100 || status > 599 {
		return 0, errors.New("invalid WebDAV sync status")
	}
	return status, nil
}

func syncDAVVersion(item davSyncResponse) (Version, error) {
	version := Version{Exists: true}
	var types, sizes, modified, etags int
	for _, propstat := range item.Props {
		status, err := syncDAVStatus(propstat.Statuses)
		if err != nil {
			return Version{}, err
		}
		if len(propstat.Props) != 1 || len(propstat.Other) != 0 {
			return Version{}, errors.New("invalid WebDAV sync property count")
		}
		// Unavailable optional properties may be reported separately as 404. Other
		// failures are incomplete results, not deletion of the entire resource.
		if status == 404 {
			continue
		}
		if status != http.StatusOK {
			return Version{}, errors.New("incomplete WebDAV sync properties")
		}
		prop := propstat.Props[0]
		types += len(prop.Types)
		sizes += len(prop.Sizes)
		modified += len(prop.Modified)
		etags += len(prop.ETags)
		if types > 1 || sizes > 1 || modified > 1 || etags > 1 {
			return Version{}, errors.New("duplicate WebDAV sync property")
		}
		if len(prop.Types) == 1 {
			if len(prop.Types[0].Collections) > 1 || len(prop.Types[0].Other) != 0 {
				return Version{}, errors.New("invalid WebDAV sync resource type")
			}
			version.IsDir = len(prop.Types[0].Collections) == 1
		}
		if len(prop.Sizes) == 1 {
			version.Size, err = strconv.ParseInt(strings.TrimSpace(prop.Sizes[0]), 10, 64)
			if err != nil || version.Size < 0 {
				return Version{}, errors.New("invalid WebDAV sync length")
			}
		}
		if len(prop.Modified) == 1 && strings.TrimSpace(prop.Modified[0]) != "" {
			date, err := http.ParseTime(strings.TrimSpace(prop.Modified[0]))
			if err != nil {
				return Version{}, errors.New("invalid WebDAV sync modified time")
			}
			version.ModTime = date.UnixNano()
		}
		if len(prop.ETags) == 1 {
			version.ETag = normalizeETag(strings.TrimSpace(prop.ETags[0]))
		}
	}
	if types != 1 || !version.IsDir && sizes != 1 {
		return Version{}, errors.New("missing WebDAV sync resource metadata")
	}
	return version, nil
}

func (b *webDAV) decodeDirectoryDelta(data []byte, dir string, target *url.URL, full bool) (DirectoryDelta, []string, error) {
	if err := validateDAVSyncXML(data); err != nil {
		return DirectoryDelta{}, nil, err
	}
	var document struct {
		XMLName      xml.Name          `xml:"DAV: multistatus"`
		Tokens       []string          `xml:"DAV: sync-token"`
		Responses    []davSyncResponse `xml:"DAV: response"`
		Descriptions []string          `xml:"DAV: responsedescription"`
		Other        []struct{}        `xml:",any"`
	}
	if err := xml.Unmarshal(data, &document); err != nil {
		return DirectoryDelta{}, nil, errors.New("invalid WebDAV sync document")
	}
	if len(document.Tokens) != 1 || !validDAVSyncToken(document.Tokens[0]) || len(document.Other) != 0 {
		return DirectoryDelta{}, nil, errors.New("invalid WebDAV sync token or result")
	}
	delta := DirectoryDelta{Token: document.Tokens[0], Full: full}
	seen := make(map[string]bool, len(document.Responses))
	var unsupported []string
	for _, item := range document.Responses {
		if len(item.Hrefs) != 1 || len(item.Hrefs[0]) > davSyncMaxHref || len(item.Other) != 0 {
			return DirectoryDelta{}, nil, errors.New("invalid WebDAV sync href count or size")
		}
		href := strings.TrimSpace(item.Hrefs[0])
		reference, err := url.Parse(href)
		if err != nil || reference.Opaque != "" || reference.ForceQuery || strings.Contains(href, "#") || strings.Contains(reference.Path, "\\") {
			return DirectoryDelta{}, nil, errors.New("invalid WebDAV sync href")
		}
		name, err := b.hrefPath(href, target)
		if err != nil {
			return DirectoryDelta{}, nil, err
		}
		parent := path.Dir(name)
		if parent == "." {
			parent = ""
		}
		if name != dir && parent != dir || seen[name] {
			return DirectoryDelta{}, nil, errors.New("unrelated or duplicate WebDAV sync href")
		}
		seen[name] = true
		if len(item.Statuses) != 0 {
			status, err := syncDAVStatus(item.Statuses)
			if err != nil || len(item.Props) != 0 || name == dir {
				return DirectoryDelta{}, nil, errors.New("partial WebDAV sync result")
			}
			switch {
			case status == 404 && len(item.Errors) == 0 && !full:
				if !reservedUpload(name) {
					delta.Deleted = append(delta.Deleted, name)
				}
			case status == 403 && len(item.Errors) == 1 && item.Errors[0].Unsupported != nil && item.Errors[0].InvalidToken == nil && item.Errors[0].Traversal == nil:
				// RFC 6578 section 3.3: an unsyncable child is still a collection.
				// Keep it in the snapshot and let its own refresh use ordinary List.
				if !reservedUpload(name) {
					delta.Entries = append(delta.Entries, Entry{Path: name, Version: Version{Exists: true, IsDir: true}})
				}
				unsupported = append(unsupported, name)
			default:
				return DirectoryDelta{}, nil, errors.New("partial WebDAV sync result")
			}
			continue
		}
		if len(item.Errors) != 0 {
			return DirectoryDelta{}, nil, errors.New("WebDAV sync entry error")
		}
		version, err := syncDAVVersion(item)
		if err != nil {
			return DirectoryDelta{}, nil, err
		}
		if name == dir {
			if !version.IsDir {
				return DirectoryDelta{}, nil, ErrConflict
			}
			continue // Some servers include the collection itself; still process children.
		}
		if !reservedUpload(name) {
			delta.Entries = append(delta.Entries, Entry{Path: name, Version: version})
		}
	}
	sort.Slice(delta.Entries, func(i, j int) bool { return delta.Entries[i].Path < delta.Entries[j].Path })
	sort.Strings(delta.Deleted)
	return delta, unsupported, nil
}
