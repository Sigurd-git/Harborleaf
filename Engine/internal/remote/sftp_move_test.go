package remote

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestSFTPFileMovePreservesOccupiedDestination(t *testing.T) {
	for _, mode := range []string{"native", "external-master"} {
		t.Run(mode, func(t *testing.T) {
			var config Config
			var root string
			checkMaster := func() {}
			if mode == "native" {
				config, root = nativeSFTPFixture(t)
			} else {
				config, root, _, checkMaster = externalSFTPFixture(t)
			}
			for name, contents := range map[string]string{"source 空 %": "local source", "occupied 空 %": "other client"} {
				if err := os.WriteFile(filepath.Join(root, name), []byte(contents), 0600); err != nil {
					t.Fatal(err)
				}
			}
			backend, err := New(context.Background(), config)
			if err != nil {
				t.Fatal(err)
			}
			defer backend.Close()
			baseline, err := backend.Stat(context.Background(), "source 空 %")
			if err != nil {
				t.Fatal(err)
			}
			if err := backend.Move(context.Background(), "source 空 %", "occupied 空 %", &baseline); !errors.Is(err, ErrConflict) {
				t.Fatalf("occupied destination: %v", err)
			}
			assertFixtureBytes(t, root, "source 空 %", []byte("local source"))
			assertFixtureBytes(t, root, "occupied 空 %", []byte("other client"))
			if err := backend.Move(context.Background(), "source 空 %", "new 空 %", &baseline); err != nil {
				t.Fatal(err)
			}
			assertFixtureBytes(t, root, "new 空 %", []byte("local source"))
			assertFixtureBytes(t, root, "occupied 空 %", []byte("other client"))
			if _, err := os.Stat(filepath.Join(root, "source 空 %")); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("source remained after successful rename: %v", err)
			}
			if err := backend.Close(); err != nil {
				t.Fatal(err)
			}
			checkMaster()
		})
	}
}
