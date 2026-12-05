package remote

import (
	"context"
	"errors"
	"io"
	"strings"
	"testing"
)

func TestNormalizeETag(t *testing.T) {
	for _, test := range []struct{ input, want string }{
		{"", ""}, {" token ", `"token"`}, {`"token"`, `"token"`},
		{`\"token\"`, `"token"`}, {`W/"token"`, `W/"token"`},
		{`W/\"token\"`, `W/"token"`}, {"W/token", `W/"token"`},
		{`"opaque\value"`, `"opaque\value"`}, {"invalid tag", "invalid tag"},
		{`"unterminated`, `"unterminated`},
	} {
		if got := normalizeETag(test.input); got != test.want || normalizeETag(got) != got {
			t.Errorf("normalize %q: got %q want %q", test.input, got, test.want)
		}
	}
}

func TestWebDAVNonstandardETagsProduceStablePutBaseline(t *testing.T) {
	ctx := context.Background()
	f, b := newDAVFixture(t)
	f.headerETagBackslashQuoted, f.xmlETagUnquoted, f.omitPutModified = true, true, true
	version, err := b.Put(ctx, "file", strings.NewReader("old"), 3, &Version{})
	if err != nil {
		t.Fatal(err)
	}
	if version.ETag != `"new-version"` || version.ModTime == 0 || !b.Conditional() {
		t.Fatalf("incomplete or noncanonical PUT baseline: %+v conditional %v", version, b.Conditional())
	}
	stat, err := b.Stat(ctx, "file")
	if err != nil || version != stat {
		t.Fatalf("unchanged remote produced different versions: PUT %+v Stat %+v error %v", version, stat, err)
	}
	reader, err := versionedReader(t, b).OpenVersioned(ctx, "file", 0, -1, &version)
	if err != nil {
		t.Fatal(err)
	}
	data, err := io.ReadAll(reader)
	_ = reader.Close()
	if err != nil || string(data) != "old" {
		t.Fatalf("versioned GET: %q %v", data, err)
	}
	// A persisted legacy header syntax is also normalized before If-Match.
	version.ETag = `\"new-version\"`
	if _, err := b.Put(ctx, "file", strings.NewReader("new"), 3, &version); err != nil {
		t.Fatalf("unchanged file falsely conflicted: %v", err)
	}
	calls, _ := f.snapshot()
	for _, call := range calls {
		if call.method == "PUT" && call.none == "*" {
			continue
		}
		if (call.method == "PUT" || call.method == "GET") && call.match != `"new-version"` {
			t.Fatalf("noncanonical condition sent: %+v", call)
		}
	}
}

func TestWebDAVDirectoryDeleteProtectsHiddenUpload(t *testing.T) {
	f, b, source, expected := newDirectoryFixture(t)
	temporary, _ := uploadTemporaryPath(WithOperationID(context.Background(), "pending"), source+"/file")
	f.add(temporary, "new upload", `"pending"`, false)
	if entries, err := b.List(context.Background(), source); err != nil || len(entries) != 0 {
		t.Fatalf("reserved upload exposed to pin: %+v %v", entries, err)
	}
	if err := directoryDeleter(t, b).DeleteDirectory(context.Background(), source, &expected, "delete-pending"); !errors.Is(err, ErrConflict) {
		t.Fatalf("directory deletion ignored a hidden upload: %v", err)
	}
	assertNoDirectoryDELETE(t, f)
	_, files := f.snapshot()
	if files[f.root+"/"+temporary].data != "new upload" {
		t.Fatal("unfinished upload removed")
	}
}

func TestWebDAVPutDoesNotAdoptConcurrentPostStatVersion(t *testing.T) {
	f, b := newDAVFixture(t)
	f.afterPut = func(name string, files map[string]davFile) {
		files[name] = davFile{data: "ext", etag: `"external-version"`}
	}
	if _, err := b.Put(context.Background(), "file", strings.NewReader("our"), 3, &Version{}); !errors.Is(err, ErrConflict) {
		t.Fatalf("adopted a third party's version as the PUT baseline: %v", err)
	}
}
