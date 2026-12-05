package nfsserver

import (
	"bytes"
	"context"
	"testing"

	"github.com/go-git/go-billy/v5/memfs"
	nfs "github.com/willscott/go-nfs"
	"github.com/willscott/go-nfs-client/nfs/xdr"
)

func TestNamedExportIsExactAliasWithStableHandles(t *testing.T) {
	fs := memfs.New()
	writeFile(t, fs, "/file.txt", "same volume")
	identity := newIdentity(fs)
	h := New(fs, identity, false, "Demo")
	status, root, _ := h.Mount(context.Background(), nil, nfs.MountRequest{Dirpath: []byte("/")})
	if status != nfs.MountStatusOk {
		t.Fatal(status)
	}
	status, alias, _ := h.Mount(context.Background(), nil, nfs.MountRequest{Dirpath: []byte("/Demo")})
	if status != nfs.MountStatusOk || root != alias {
		t.Fatal("alias does not share root")
	}
	rootHandle := h.ToHandle(root, nil)
	if !bytes.Equal(rootHandle, h.ToHandle(alias, nil)) {
		t.Fatal("alias changed root handle")
	}
	legacy := New(fs, identity, false)
	if !bytes.Equal(rootHandle, legacy.ToHandle(fs, nil)) {
		t.Fatal("alias changed legacy root handle")
	}
	fileHandle := legacy.ToHandle(fs, []string{"file.txt"})
	restarted := New(fs, identity.reopen(), false, "Demo")
	if !bytes.Equal(fileHandle, restarted.ToHandle(fs, []string{"file.txt"})) {
		t.Fatal("alias/restart changed file handle")
	}
	for _, path := range []string{"", "/Other", "/Demo/", "/Demo/file.txt", "/Demo/../", "/Demo\x00"} {
		status, got, _ := h.Mount(context.Background(), nil, nfs.MountRequest{Dirpath: []byte(path)})
		if status == nfs.MountStatusOk || got != nil {
			t.Errorf("accepted %q", path)
		}
	}
	status, _, _ = legacy.Mount(context.Background(), nil, nfs.MountRequest{Dirpath: []byte("/Demo")})
	if status == nfs.MountStatusOk {
		t.Fatal("unnamed handler accepted alias")
	}
	invalid := New(fs, identity, false, "../Demo")
	status, _, _ = invalid.Mount(context.Background(), nil, nfs.MountRequest{Dirpath: []byte("/../Demo")})
	if status == nfs.MountStatusOk {
		t.Fatal("invalid alias enabled")
	}
}

func TestNamedExportMountRPC(t *testing.T) {
	fs := memfs.New()
	conn := startServer(t, newIdentity(fs), false, "Demo")
	var handles [][]byte
	for _, path := range []string{"/", "/Demo", "/Other", "/Demo/child"} {
		response := rpcCall(t, conn, 100005, 1, rpcAuth{}, path)
		status, err := xdr.ReadUint32(response)
		if err != nil {
			t.Fatal(err)
		}
		if path != "/" && path != "/Demo" {
			if status == 0 {
				t.Errorf("RPC accepted %q", path)
			}
			continue
		}
		if status != 0 {
			t.Fatalf("RPC mount %q: %d", path, status)
		}
		var handle []byte
		if err := xdr.Read(response, &handle); err != nil {
			t.Fatal(err)
		}
		handles = append(handles, handle)
	}
	if len(handles) != 2 || !bytes.Equal(handles[0], handles[1]) {
		t.Fatal("RPC root and alias file handles differ")
	}
}
