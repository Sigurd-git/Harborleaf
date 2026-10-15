package nfsserver

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"os"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/go-git/go-billy/v5"
	"github.com/go-git/go-billy/v5/memfs"
	"github.com/go-git/go-billy/v5/util"
	nfs "github.com/willscott/go-nfs"
)

// fakeIdentity deliberately keeps identities outside the handler. Reopening
// it copies that state, simulating persistent store metadata without a store
// dependency or any OS filesystem access.
type fakeIdentity struct {
	mu       sync.Mutex
	fs       billy.Filesystem
	volume   [16]byte
	paths    map[uint64]string
	ids      map[string]uint64
	next     uint64
	usageErr error
}

func newIdentity(fs billy.Filesystem) *fakeIdentity {
	return &fakeIdentity{fs: fs, volume: [16]byte{1, 3, 5}, paths: map[uint64]string{1: "/"}, ids: map[string]uint64{"/": 1}, next: 2}
}

func (i *fakeIdentity) NodeID(name string) (uint64, error) {
	i.mu.Lock()
	defer i.mu.Unlock()
	if _, err := i.fs.Lstat(name); err != nil {
		return 0, err
	}
	if id, ok := i.ids[name]; ok {
		return id, nil
	}
	id := i.next
	i.next++
	i.ids[name], i.paths[id] = id, name
	return id, nil
}

func (i *fakeIdentity) PathForID(id uint64) (string, error) {
	i.mu.Lock()
	defer i.mu.Unlock()
	name, ok := i.paths[id]
	if !ok {
		return "", os.ErrNotExist
	}
	if _, err := i.fs.Lstat(name); err != nil {
		return "", err
	}
	return name, nil
}

func (i *fakeIdentity) VolumeID() [16]byte { return i.volume }
func (i *fakeIdentity) Usage() (uint64, uint64, error) {
	return 1000, 400, i.usageErr
}

func (i *fakeIdentity) rename(oldName, newName string) {
	i.mu.Lock()
	defer i.mu.Unlock()
	for id, name := range i.paths {
		if name == oldName || strings.HasPrefix(name, oldName+"/") {
			delete(i.ids, name)
			name = newName + strings.TrimPrefix(name, oldName)
			i.paths[id], i.ids[name] = name, id
		}
	}
}

func (i *fakeIdentity) remove(name string) {
	i.mu.Lock()
	defer i.mu.Unlock()
	delete(i.paths, i.ids[name])
	delete(i.ids, name)
}

func (i *fakeIdentity) reopen() *fakeIdentity {
	i.mu.Lock()
	defer i.mu.Unlock()
	copy := newIdentity(i.fs)
	copy.volume, copy.next = i.volume, i.next
	for id, name := range i.paths {
		copy.paths[id], copy.ids[name] = name, id
	}
	return copy
}

func writeFile(t *testing.T, fs billy.Filesystem, name, contents string) {
	t.Helper()
	if err := util.WriteFile(fs, name, []byte(contents), 0644); err != nil {
		t.Fatal(err)
	}
}

func requireStale(t *testing.T, handler *Handler, handle []byte) {
	t.Helper()
	fs, components, err := handler.FromHandle(handle)
	var status *nfs.NFSStatusError
	if !errors.As(err, &status) || status.NFSStatus != nfs.NFSStatusStale || fs != nil || components != nil {
		t.Fatalf("FromHandle = (%v, %v, %v), want ESTALE and no filesystem/path", fs, components, err)
	}
}

func TestHandleSurvivesWriteRenameAndRestart(t *testing.T) {
	fs := memfs.New()
	writeFile(t, fs, "/目录/MiXeD音.txt", "first")
	identity := newIdentity(fs)
	handler := New(fs, identity, false)
	handle := handler.ToHandle(fs, []string{"目录", "MiXeD音.txt"})
	id, err := identity.NodeID("/目录/MiXeD音.txt")
	if err != nil || len(handle) != handleSize || !bytes.Equal(handle[:16], identity.volume[:]) || binary.BigEndian.Uint64(handle[16:]) != id {
		t.Fatalf("incorrect persistent handle: %x, id %d, err %v", handle, id, err)
	}
	writeFile(t, fs, "/目录/MiXeD音.txt", "second, different length")
	if next := handler.ToHandle(fs, []string{"目录", "MiXeD音.txt"}); !bytes.Equal(handle, next) {
		t.Fatalf("content write changed handle: %x -> %x", handle, next)
	}
	if err := fs.Rename("/目录", "/新目录"); err != nil {
		t.Fatal(err)
	}
	identity.rename("/目录", "/新目录")
	if err := handler.InvalidateHandle(fs, handle); err != nil {
		t.Fatal(err)
	}
	if err := fs.Rename("/新目录/MiXeD音.txt", "/新目录/Case音.txt"); err != nil {
		t.Fatal(err)
	}
	identity.rename("/新目录/MiXeD音.txt", "/新目录/Case音.txt")
	restarted := New(fs, identity.reopen(), false)
	for _, current := range []*Handler{handler, restarted} {
		resolved, components, err := current.FromHandle(handle)
		if err != nil || !reflect.DeepEqual(components, []string{"新目录", "Case音.txt"}) {
			t.Fatalf("resolve after rename/restart: %v, %v", components, err)
		}
		if next := current.ToHandle(resolved, components); !bytes.Equal(handle, next) {
			t.Fatalf("rename/restart changed handle: %x -> %x", handle, next)
		}
	}
}

func TestDeletedHandleNeverAliasesRecreatedNode(t *testing.T) {
	fs := memfs.New()
	writeFile(t, fs, "/same", "old")
	identity := newIdentity(fs)
	handler := New(fs, identity, false)
	old := handler.ToHandle(fs, []string{"same"})
	if err := fs.Remove("/same"); err != nil {
		t.Fatal(err)
	}
	identity.remove("/same")
	if err := handler.InvalidateHandle(fs, old); err != nil {
		t.Fatalf("remove callback must succeed for a deleted ID: %v", err)
	}
	requireStale(t, handler, old)
	if _, _, err := handler.FromHandle(old); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("ESTALE lost not-exist cause: %v", err)
	}
	writeFile(t, fs, "/same", "new")
	newHandle := handler.ToHandle(fs, []string{"same"})
	if bytes.Equal(old, newHandle) {
		t.Fatal("recreated node reused a deleted ID")
	}
	restarted := New(fs, identity.reopen(), false)
	requireStale(t, restarted, old)
	if _, _, err := restarted.FromHandle(newHandle); err != nil {
		t.Fatalf("new handle failed: %v", err)
	}
}

func TestHandleVolumeLengthAndTraversalValidation(t *testing.T) {
	fs := memfs.New()
	identity := newIdentity(fs)
	handler := New(fs, identity, false)
	root := handler.ToHandle(fs, nil)
	foreign := bytes.Clone(root)
	foreign[0] ^= 0xff
	unknown := bytes.Clone(root)
	binary.BigEndian.PutUint64(unknown[16:], 999)
	for _, handle := range [][]byte{nil, root[:15], root[:23], append(bytes.Clone(root), 0), foreign, unknown} {
		requireStale(t, handler, handle)
	}
	for _, handle := range [][]byte{foreign, root[:23], append(bytes.Clone(root), 0)} {
		var status *nfs.NFSStatusError
		if err := handler.InvalidateHandle(fs, handle); !errors.As(err, &status) || status.NFSStatus != nfs.NFSStatusStale {
			t.Fatalf("InvalidateHandle did not validate: %v", err)
		}
	}
	for _, components := range [][]string{{"..", "escape"}, {"dir", "..", "..", "escape"}, {"a\x00b"}} {
		if handle := handler.ToHandle(fs, components); len(handle) != 0 {
			t.Fatalf("unsafe path got handle: %q", components)
		}
	}
	guarded, components, err := handler.FromHandle(root)
	if err != nil || len(components) != 0 || guarded.Join() != "/" {
		t.Fatalf("root resolution failed: %v, %v", components, err)
	}
	if _, err := guarded.Create(guarded.Join("dir", "..", "..", "escape")); err == nil {
		t.Fatal("Join erased traversal before operation could reject it")
	}
	identity.paths[999] = "/../../"
	requireStale(t, handler, unknown)
}

// memfs exposes Chmod only; this adds the remaining Change methods for the
// handler contract test without making the production server depend on store.
type changeFS struct {
	billy.Filesystem
	changed string
}

func (f *changeFS) Chmod(name string, _ os.FileMode) error { f.changed = name; return nil }
func (f *changeFS) Chown(name string, _, _ int) error      { f.changed = name; return nil }
func (f *changeFS) Lchown(name string, _, _ int) error     { f.changed = name; return nil }
func (f *changeFS) Chtimes(name string, _, _ time.Time) error {
	f.changed = name
	return nil
}

func TestMountUsageChangeAndReadOnlyGuards(t *testing.T) {
	fs := &changeFS{Filesystem: memfs.New()}
	writeFile(t, fs, "/file", "keep")
	identity := newIdentity(fs)
	writable := New(fs, identity, false)
	status, guarded, auth := writable.Mount(context.Background(), nil, nfs.MountRequest{Dirpath: []byte("/")})
	if status != nfs.MountStatusOk || !reflect.DeepEqual(auth, []nfs.AuthFlavor{nfs.AuthFlavorUnix, nfs.AuthFlavorNull}) {
		t.Fatalf("mount/auth: %v, %v", status, auth)
	}
	for _, name := range []string{"", "//", "/sub", "/../", "/sub/..", "/Volumes/real"} {
		status, mounted, _ := writable.Mount(context.Background(), nil, nfs.MountRequest{Dirpath: []byte(name)})
		if status == nfs.MountStatusOk || mounted != nil {
			t.Fatalf("mounted a path other than '/': %q", name)
		}
	}
	stat := nfs.FSStat{}
	if err := writable.FSStat(context.Background(), guarded, &stat); err != nil || stat.TotalSize != 1000 || stat.FreeSize != 400 || stat.AvailableSize != 400 {
		t.Fatalf("FSStat = %+v, %v", stat, err)
	}
	identity.usageErr = errors.New("disk unavailable")
	if err := writable.FSStat(context.Background(), guarded, &stat); !errors.Is(err, identity.usageErr) {
		t.Fatalf("Usage error lost: %v", err)
	}
	changer := writable.Change(guarded)
	if changer == nil {
		t.Fatal("billy.Change missing")
	}
	if err := changer.Chmod("file", 0600); err != nil || fs.changed != "/file" {
		t.Fatalf("Change not forwarded: %q, %v", fs.changed, err)
	}
	if err := changer.Chmod("../file", 0600); err == nil {
		t.Fatal("Change accepted traversal")
	}
	if New(memfs.New(), identity, false).Change(guarded) != nil {
		t.Fatal("advertised Change on filesystem without Change")
	}
	readOnly := New(fs, identity, true)
	_, guarded, _ = readOnly.Mount(context.Background(), nil, nfs.MountRequest{Dirpath: []byte("/")})
	if billy.Capabilities(guarded)&(billy.WriteCapability|billy.ReadAndWriteCapability|billy.TruncateCapability) != 0 || readOnly.Change(guarded) != nil {
		t.Fatal("read-only handler advertises mutation capabilities")
	}
	operations := []func() error{
		func() error { _, err := guarded.Create("/new"); return err },
		func() error { _, err := guarded.TempFile("/", "temp"); return err },
		func() error { _, err := guarded.OpenFile("/file", os.O_RDWR, 0); return err },
		func() error { _, err := guarded.OpenFile("/file", os.O_RDONLY|os.O_TRUNC, 0); return err },
		func() error { return guarded.Rename("/file", "/new") },
		func() error { return guarded.Remove("/file") },
		func() error { return guarded.MkdirAll("/dir", 0755) },
		func() error { return guarded.Symlink("file", "/link") },
	}
	for index, operation := range operations {
		if err := operation(); !errors.Is(err, billy.ErrReadOnly) {
			t.Fatalf("mutation %d was not rejected: %v", index, err)
		}
	}
	opened, err := guarded.Open("/file")
	if err != nil {
		t.Fatal(err)
	}
	defer opened.Close()
	if _, err := opened.Write([]byte("oops")); !errors.Is(err, billy.ErrReadOnly) {
		t.Fatalf("read-only file allowed Write: %v", err)
	}
	if err := opened.Truncate(0); !errors.Is(err, billy.ErrReadOnly) {
		t.Fatalf("read-only file allowed Truncate: %v", err)
	}
	contents, err := util.ReadFile(guarded, "/file")
	if err != nil || string(contents) != "keep" {
		t.Fatalf("read-only content changed: %q, %v", contents, err)
	}
}

func TestPersistentFileIDsAndDirectoryVerifier(t *testing.T) {
	fs := memfs.New()
	writeFile(t, fs, "/目录/β.txt", "beta")
	writeFile(t, fs, "/目录/AbC音.txt", "alpha")
	identity := newIdentity(fs)
	handler := New(fs, identity, false)
	_, guarded, _ := handler.Mount(context.Background(), nil, nfs.MountRequest{Dirpath: []byte("/")})
	entries, err := guarded.ReadDir("/目录")
	if err != nil || len(entries) != 2 || entries[0].Name() != "AbC音.txt" || entries[1].Name() != "β.txt" {
		t.Fatalf("Unicode/case/sort changed: %v, %v", entries, err)
	}
	for _, entry := range entries {
		name := guarded.Join("/目录", entry.Name())
		id, err := identity.NodeID(name)
		if err != nil || nfs.ToFileAttribute(entry, name).Fileid != id {
			t.Fatalf("ReadDir fileid differs from node ID: %q", name)
		}
		for _, stat := range []func(string) (os.FileInfo, error){guarded.Stat, guarded.Lstat} {
			info, err := stat(name)
			if err != nil || nfs.ToFileAttribute(info, name).Fileid != id {
				t.Fatalf("stat fileid differs from node ID: %q, %v", name, err)
			}
		}
	}
	verifier := handler.VerifierFor("/目录", entries)
	if verifier == 0 || handler.HandleLimit() < 6 || handler.DataForVerifier("/目录", verifier) != nil {
		t.Fatal("invalid verifier, page limit or unexpected listing cache")
	}
	if err := fs.Rename("/目录", "/另一目录"); err != nil {
		t.Fatal(err)
	}
	identity.rename("/目录", "/另一目录")
	entries, err = guarded.ReadDir("/另一目录")
	if err != nil || handler.VerifierFor("/另一目录", entries) != verifier {
		t.Fatalf("directory rename changed identity-based verifier: %v", err)
	}
	name := "/另一目录/AbC音.txt"
	if err := fs.Remove(name); err != nil {
		t.Fatal(err)
	}
	identity.remove(name)
	writeFile(t, fs, name, "replacement")
	entries, err = guarded.ReadDir("/另一目录")
	if err != nil || handler.VerifierFor("/另一目录", entries) == verifier {
		t.Fatalf("same-name replacement did not invalidate cookie verifier: %v", err)
	}
}
