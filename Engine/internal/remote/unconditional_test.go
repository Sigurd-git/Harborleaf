package remote

import (
	"context"
	"errors"
	"io"
	"strings"
	"testing"
)

func TestWebDAVAllowUnconditionalWrites(t *testing.T) {
	for _, preflight := range []bool{false, true} {
		name := "probe-in-put"
		if preflight {
			name = "probe-in-preflight"
		}
		t.Run(name, func(t *testing.T) {
			ctx := context.Background()
			f, b := newDAVFixtureWithOptions(t, map[string]string{"allow_unconditional_writes": "true"})
			f.ignoreConditions = true
			f.add("file", "old", `"v1"`, false)
			expected := Version{Exists: true, Size: 3, ETag: `"v1"`}
			if preflight {
				var err error
				expected, err = b.Stat(ctx, "file")
				if err != nil {
					t.Fatal(err)
				}
			}
			if _, err := b.Put(ctx, "file", strings.NewReader("new"), 3, &expected); err != nil {
				t.Fatal(err)
			}
			if _, err := b.Put(ctx, "created", strings.NewReader("keep"), 4, &Version{}); err != nil {
				t.Fatal(err)
			}
			updated, err := b.Stat(ctx, "file")
			if err != nil {
				t.Fatal(err)
			}
			if err := b.Move(ctx, "file", "moved 空 %", &updated); err != nil {
				t.Fatal(err)
			}
			if err := b.Delete(ctx, "moved 空 %", &updated); err != nil {
				t.Fatal(err)
			}
			if b.Conditional() {
				t.Fatal("ordinary commits upgraded an ignoring server to conditional")
			}
			calls, files := f.snapshot()
			if files[f.root+"/created"].data != "keep" {
				t.Fatal("creation did not commit")
			}
			for _, path := range []string{"file", "moved 空 %"} {
				if _, exists := files[f.root+"/"+path]; exists {
					t.Fatalf("deleted file remains at %s", path)
				}
			}
			mutations := 0
			for _, call := range calls {
				if call.method != "PUT" && call.method != "MOVE" && call.method != "DELETE" {
					continue
				}
				mutations++
				if call.match != "" || call.none != "" {
					t.Fatalf("ordinary commit retained a misleading condition: %+v", call)
				}
				if call.method == "MOVE" && call.overwrite != "F" {
					t.Fatal("MOVE lost destination protection")
				}
			}
			if mutations != 4 {
				t.Fatalf("unexpected or replayed mutations: %d", mutations)
			}
		})
	}
}

func TestWebDAVUnconditionalOptInPreservesConflicts(t *testing.T) {
	ctx := context.Background()
	f, b := newDAVFixtureWithOptions(t, map[string]string{"allow_unconditional_writes": "true"})
	f.add("file", "old", `"v1"`, false)
	f.add("occupied", "keep", `"destination"`, false)
	version, err := b.Stat(ctx, "file")
	if err != nil {
		t.Fatal(err)
	}
	if !b.Conditional() {
		t.Fatal("opt-in disabled verified conditions on a compliant server")
	}
	stale := version
	stale.ETag = `"stale"`
	if _, err := b.Put(ctx, "file", strings.NewReader("bad"), 3, &stale); !errors.Is(err, ErrConflict) {
		t.Fatalf("stale PUT: %v", err)
	}
	if _, err := b.Put(ctx, "file", strings.NewReader("bad"), 3, &Version{}); !errors.Is(err, ErrConflict) {
		t.Fatalf("creation over existing file: %v", err)
	}
	if err := b.Delete(ctx, "file", &stale); !errors.Is(err, ErrConflict) {
		t.Fatalf("stale DELETE: %v", err)
	}
	if err := b.Move(ctx, "file", "occupied", &version); !errors.Is(err, ErrConflict) {
		t.Fatalf("occupied destination: %v", err)
	}
	calls, files := f.snapshot()
	if files[f.root+"/file"].data != "old" || files[f.root+"/occupied"].data != "keep" {
		t.Fatal("conflicting request committed an overwrite")
	}
	mutations := 0
	for _, call := range calls {
		if call.method == "PUT" || call.method == "MOVE" || call.method == "DELETE" {
			mutations++
			if call.match == "" && call.none != "*" {
				t.Fatalf("failed conditional mutation retried without its condition: %+v", call)
			}
		}
	}
	if mutations != 4 {
		t.Fatalf("failed mutations were replayed: %d", mutations)
	}
}

func TestWebDAVUnconditionalPutLostResponse(t *testing.T) {
	ctx := context.Background()
	f, b := newDAVFixtureWithOptions(t, map[string]string{"allow_unconditional_writes": "true"})
	f.ignoreConditions, f.losePUT = true, true
	f.add("file", "old", `"v1"`, false)
	expected, err := b.Stat(ctx, "file")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := b.Put(ctx, "file", strings.NewReader("new"), 3, &expected); !errors.Is(err, ErrOffline) || !errors.Is(err, io.EOF) {
		t.Fatalf("ambiguous commit did not preserve EOF for verification: %v", err)
	}
	calls, files := f.snapshot()
	puts := 0
	for _, call := range calls {
		if call.method == "PUT" {
			puts++
		}
	}
	if puts != 1 || files[f.root+"/file"].data != "new" || b.Conditional() {
		t.Fatalf("lost-response commit: PUTs %d files %+v conditional %v", puts, files, b.Conditional())
	}
}

func TestWebDAVAllowUnconditionalWritesOptionValidation(t *testing.T) {
	const invalidValue = "secret-invalid-option"
	b, err := New(context.Background(), Config{Kind: "webdav", Name: "fixture", Options: map[string]string{
		"url": "http://127.0.0.1", "allow_unconditional_writes": invalidValue,
	}})
	if b != nil || err == nil || strings.Contains(err.Error(), invalidValue) {
		t.Fatalf("invalid opt-in was accepted or leaked: %v", err)
	}
}

func TestWebDAVUnconditionalDirectoryDeleteRecovery(t *testing.T) {
	for _, scenario := range []string{"empty", "protected-addition", "original-recreated", "lost-move", "lost-delete", "lost-restore"} {
		t.Run(scenario, func(t *testing.T) {
			ctx := context.Background()
			options := map[string]string{"allow_unconditional_writes": "true"}
			f, b := newDAVFixtureWithOptions(t, options)
			f.ignoreConditions = true
			f.add("parent 空", "", "", true)
			source := "parent 空/empty %"
			f.add(source, "", `"dir-v1"`, true)
			expected, err := b.Stat(ctx, source)
			if err != nil {
				t.Fatal(err)
			}
			const operationID = "stable-op-ignored"
			guard, _ := protectedDirectory(source, operationID)
			switch scenario {
			case "protected-addition", "lost-restore":
				f.afterMove = func(_, destination string, files map[string]davFile) {
					if destination == f.root+"/"+guard {
						files[destination+"/arrived"] = davFile{data: "preserve", etag: `"child"`}
					}
				}
				if scenario == "lost-restore" {
					f.loseMoveFrom = f.root + "/" + guard
				}
			case "original-recreated":
				f.afterMove = func(original, destination string, files map[string]davFile) {
					if destination == f.root+"/"+guard {
						files[original] = davFile{directory: true, etag: `"recreated"`}
						files[original+"/arrived"] = davFile{data: "preserve", etag: `"child"`}
					}
				}
			case "lost-move":
				f.loseMoveFrom = f.root + "/" + source
			case "lost-delete":
				f.loseDelete = true
			}
			wantConflict := scenario == "protected-addition" || scenario == "original-recreated" || scenario == "lost-restore"
			err = directoryDeleter(t, b).DeleteDirectory(ctx, source, &expected, operationID)
			if wantConflict {
				if !errors.Is(err, ErrConflict) {
					t.Fatalf("expected conflict: %v", err)
				}
				if scenario == "lost-restore" && !errors.Is(err, io.EOF) {
					t.Fatalf("restoration EOF was not retained: %v", err)
				}
			} else if scenario == "lost-move" || scenario == "lost-delete" {
				if !errors.Is(err, ErrOffline) || !errors.Is(err, io.EOF) {
					t.Fatalf("expected ambiguous response: %v", err)
				}
			} else if err != nil {
				t.Fatal(err)
			}
			// A restarted adapter must recover using the persisted baseline and ID,
			// while retaining the explicit policy for this ignoring server.
			b = connectDAVFixture(t, f, options)
			for repeat := 0; repeat < 2; repeat++ {
				err = directoryDeleter(t, b).DeleteDirectory(ctx, source, &expected, operationID)
				if wantConflict && !errors.Is(err, ErrConflict) || !wantConflict && err != nil {
					t.Fatalf("recovery %d: %v", repeat, err)
				}
			}
			if b.Conditional() {
				t.Fatal("directory recovery claimed conditional support")
			}
			calls := mutationCalls(f)
			wantMutations := 2
			if scenario == "original-recreated" {
				wantMutations = 1
			}
			if len(calls) != wantMutations {
				t.Fatalf("unexpected or replayed mutations: %+v", calls)
			}
			for _, call := range calls {
				if call.match != "" || call.none != "" || call.method == "MOVE" && call.overwrite != "F" {
					t.Fatalf("unexpected fallback headers: %+v", call)
				}
			}
			_, files := f.snapshot()
			_, originalExists := files[f.root+"/"+source]
			_, guardExists := files[f.root+"/"+guard]
			if originalExists != wantConflict || guardExists != (scenario == "original-recreated") {
				t.Fatalf("recovery path states: original %v guard %v", originalExists, guardExists)
			}
			if wantConflict {
				assertNoDirectoryDELETE(t, f)
				if files[f.root+"/"+source+"/arrived"].data != "preserve" {
					t.Fatal("concurrent content was lost")
				}
			}
		})
	}
}
