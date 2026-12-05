package store

import (
	"context"
	"database/sql"
	"errors"
	"os"
	"reflect"
	"testing"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

type directorySyncBackend struct {
	remote.Backend
	calls  []string
	sync   func(string) (remote.DirectoryDelta, error)
	listed []remote.Entry
	lists  int
}

func (b *directorySyncBackend) SyncDirectory(_ context.Context, _ string, token string) (remote.DirectoryDelta, error) {
	b.calls = append(b.calls, token)
	return b.sync(token)
}
func (b *directorySyncBackend) List(context.Context, string) ([]remote.Entry, error) {
	b.lists++
	return b.listed, nil
}
func (*directorySyncBackend) Close() error      { return nil }
func (*directorySyncBackend) Conditional() bool { return true }

func deltaEntry(p, etag string, size int64) remote.Entry {
	return remote.Entry{Path: p, Version: remote.Version{Exists: true, ETag: etag, Size: size, ModTime: 1}}
}
func savedDirectoryToken(t *testing.T, s *Store) string {
	t.Helper()
	s.mu.Lock()
	defer s.mu.Unlock()
	var token string
	err := s.db.QueryRow(`SELECT token FROM directory_sync WHERE node=1`).Scan(&token)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		t.Fatal(err)
	}
	return token
}

func TestDirectoryDeltaPersistsBaselineAndAppliesOnlyChangedChildren(t *testing.T) {
	opts := Options{Path: t.TempDir(), Volume: "00112233-4455-4677-8899-aabbccddeeff", Identity: "directory-sync", MinFreeBytes: 1}
	s, err := Open(opts)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		if s != nil {
			s.Close()
		}
	}()
	b := &directorySyncBackend{}
	s.backend = b
	s.online.Store(true)
	b.sync = func(token string) (remote.DirectoryDelta, error) {
		switch token {
		case "":
			return remote.DirectoryDelta{Full: true, Token: "t1", Entries: []remote.Entry{deltaEntry("a", "a1", 7), deltaEntry("keep", "k1", 8), deltaEntry("gone", "g1", 9)}}, nil
		case "t1":
			return remote.DirectoryDelta{Token: "t2", Entries: []remote.Entry{deltaEntry("a", "a2", 10), deltaEntry("added", "b1", 11)}, Deleted: []string{"gone"}}, nil
		case "t2":
			return remote.DirectoryDelta{Token: "t3"}, nil
		default:
			t.Fatalf("unexpected token %q", token)
			return remote.DirectoryDelta{}, nil
		}
	}
	if err := s.refreshDirectory(""); err != nil {
		t.Fatal(err)
	}
	s.mu.Lock()
	keep, err := s.lookup("keep")
	s.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	if err := s.refreshDirectory(""); err != nil {
		t.Fatal(err)
	}
	requireMetadataDirectory(t, s, "", "a", "added", "keep")
	s.mu.Lock()
	unchanged, err := s.lookup("keep")
	a, aerr := s.lookup("a")
	s.mu.Unlock()
	if err != nil || aerr != nil || unchanged.ID != keep.ID || a.Size != 10 || a.Base.ETag != "a2" {
		t.Fatalf("delta lost identity/metadata: keep=%+v a=%+v errors=%v/%v", unchanged, a, err, aerr)
	}
	if got := savedDirectoryToken(t, s); got != "t2" {
		t.Fatalf("token=%q", got)
	}
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}
	s = nil
	s, err = Open(opts)
	if err != nil {
		t.Fatal(err)
	}
	s.backend = b
	s.online.Store(true)
	if err := s.refreshDirectory(""); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(b.calls, []string{"", "t1", "t2"}) || savedDirectoryToken(t, s) != "t3" {
		t.Fatalf("restart discarded committed token: %q", b.calls)
	}
	requireMetadataDirectory(t, s, "", "a", "added", "keep")
}

func TestDirectoryDeltaRejectsPartialReplyAtomically(t *testing.T) {
	s := newMetadataTestStore(t)
	b := &directorySyncBackend{}
	s.backend = b
	s.online.Store(true)
	b.sync = func(string) (remote.DirectoryDelta, error) {
		return remote.DirectoryDelta{Full: true, Token: "base", Entries: []remote.Entry{deltaEntry("original", "one", 5)}}, nil
	}
	if err := s.refreshDirectory(""); err != nil {
		t.Fatal(err)
	}
	for _, bad := range []remote.DirectoryDelta{
		{Token: "bad", Entries: []remote.Entry{deltaEntry("./new", "n", 1)}},
		{Token: "bad", Deleted: []string{"./original"}},
		{Token: "bad", Entries: []remote.Entry{deltaEntry("new", "n", 1), deltaEntry("outside/child", "x", 1)}},
		{Token: "bad", Entries: []remote.Entry{deltaEntry("new", "n", 1), deltaEntry("new", "duplicate", 2)}},
		{Token: "bad", Entries: []remote.Entry{deltaEntry("new", "n", 1)}, Deleted: []string{"new"}},
		{Token: "bad", Deleted: []string{"../escape"}},
	} {
		b.sync = func(string) (remote.DirectoryDelta, error) { return bad, nil }
		if err := s.refreshDirectory(""); err == nil {
			t.Fatalf("malformed delta accepted: %+v", bad)
		}
		if token := savedDirectoryToken(t, s); token != "base" {
			t.Fatalf("advanced token past rollback: %q", token)
		}
		requireMetadataDirectory(t, s, "", "original")
	}
}

func TestDirectoryDeltaDoesNotConsumeProtectedLocalChanges(t *testing.T) {
	s := newMetadataTestStore(t)
	b := &directorySyncBackend{}
	s.backend = b
	s.online.Store(true)
	b.sync = func(string) (remote.DirectoryDelta, error) {
		return remote.DirectoryDelta{Full: true, Token: "base", Entries: []remote.Entry{deltaEntry("edit", "one", 0)}}, nil
	}
	if err := s.refreshDirectory(""); err != nil {
		t.Fatal(err)
	}
	f, err := s.OpenFile("edit", os.O_RDWR, 0600)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = f.Write([]byte("local")); err != nil {
		t.Fatal(err)
	}
	if err = f.Close(); err != nil {
		t.Fatal(err)
	}
	b.sync = func(token string) (remote.DirectoryDelta, error) {
		if token != "base" {
			t.Fatalf("token=%q", token)
		}
		return remote.DirectoryDelta{Token: "next", Entries: []remote.Entry{deltaEntry("edit", "remote-change", 20)}}, nil
	}
	if err := s.refreshDirectory(""); err != nil {
		t.Fatal(err)
	}
	if got := savedDirectoryToken(t, s); got != "" {
		t.Fatalf("consumed unmerged remote change: %q", got)
	}
	s.mu.Lock()
	n, err := s.lookup("edit")
	s.mu.Unlock()
	if err != nil || n.Size != 5 || n.Base.ETag != "one" {
		t.Fatalf("overwrote local edit: %+v %v", n, err)
	}
}

func TestDirectoryDeltaInvalidTokenResetsAndUnsupportedUsesList(t *testing.T) {
	s := newMetadataTestStore(t)
	b := &directorySyncBackend{}
	s.backend = b
	s.online.Store(true)
	b.sync = func(string) (remote.DirectoryDelta, error) {
		return remote.DirectoryDelta{Full: true, Token: "expired", Entries: []remote.Entry{deltaEntry("old", "one", 1)}}, nil
	}
	if err := s.refreshDirectory(""); err != nil {
		t.Fatal(err)
	}
	b.calls = nil
	b.sync = func(token string) (remote.DirectoryDelta, error) {
		if token == "expired" {
			return remote.DirectoryDelta{}, remote.ErrSyncTokenInvalid
		}
		return remote.DirectoryDelta{Full: true, Token: "fresh", Entries: []remote.Entry{deltaEntry("replacement", "two", 2)}}, nil
	}
	if err := s.refreshDirectory(""); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(b.calls, []string{"expired", ""}) {
		t.Fatalf("reset calls=%q", b.calls)
	}
	requireMetadataDirectory(t, s, "", "replacement")
	b.listed = []remote.Entry{deltaEntry("fallback", "three", 3)}
	b.sync = func(string) (remote.DirectoryDelta, error) { return remote.DirectoryDelta{}, remote.ErrUnsupported }
	if err := s.refreshDirectory(""); err != nil {
		t.Fatal(err)
	}
	if b.lists != 1 || savedDirectoryToken(t, s) != "" {
		t.Fatal("fallback retained unsupported token")
	}
	requireMetadataDirectory(t, s, "", "fallback")
}
