package store

import (
	"errors"
	"os"
	"testing"
)

func TestExplicitEvictionReleasesOnlyEligibleCachedFiles(t *testing.T) {
	s := newMetadataTestStore(t)
	files := map[string]*Operation{}
	for _, name := range []string{"clean", "pinned", "open", "conflict", "unsynced"} {
		files[name] = trimTestCleanFile(t, s, name)
	}
	if err := s.Pin("pinned"); err != nil {
		t.Fatal(err)
	}
	s.inuse[files["open"].Node]++
	if _, err := s.db.Exec(`UPDATE ops SET state='conflict' WHERE id=?`, files["conflict"].ID); err != nil {
		t.Fatal(err)
	}
	if _, err := s.db.Exec(`UPDATE ops SET state='retry' WHERE id=?`, files["unsynced"].ID); err != nil {
		t.Fatal(err)
	}
	result, err := s.EvictWithResult("")
	if err != nil || result.Released != 1 || result.ReleasedBytes <= 0 || result.Pinned != 1 ||
		result.Pending != 1 || result.Conflicts != 1 || result.InUse != 1 {
		t.Fatalf("mixed selection: %+v %v", result, err)
	}
	if _, err := os.Stat(s.content(files["clean"].Node)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("clean copy still present: %v", err)
	}
	for name, want := range map[string]error{"pinned": ErrEvictPinned, "open": ErrEvictInUse, "conflict": ErrEvictConflict, "unsynced": ErrEvictPending} {
		result, err := s.EvictWithResult(name)
		if !errors.Is(err, want) || result.Released != 0 {
			t.Fatalf("%s: %+v %v", name, result, err)
		}
		if data, err := os.ReadFile(s.content(files[name].Node)); err != nil || string(data) != name+" cached bytes" {
			t.Fatalf("lost protected contents for %s: %v", name, err)
		}
	}
	if result, err := s.EvictWithResult(""); !errors.Is(err, ErrEvictMixed) || result.Released != 0 {
		t.Fatalf("retry: %+v %v", result, err)
	}
}
