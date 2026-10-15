package nfsserver

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"reflect"
	"testing"
	"time"

	"github.com/go-git/go-billy/v5/memfs"
	"github.com/go-git/go-billy/v5/util"
	nfs "github.com/willscott/go-nfs"
	"github.com/willscott/go-nfs-client/nfs/xdr"
)

type rpcAuth struct {
	Flavor uint32
	Body   []byte
}

// rpcCall performs one actual TCP RPC with a deadline. It uses no portmapper,
// privileged port, kernel mount or OS volume.
func rpcCall(t *testing.T, conn net.Conn, program, procedure uint32, auth rpcAuth, arguments any) *bytes.Reader {
	t.Helper()
	if err := conn.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatal(err)
	}
	request := bytes.NewBuffer(nil)
	header := struct {
		XID, Type, RPCVersion, Program, Version, Procedure uint32
		Credential, Verifier                               rpcAuth
	}{1, 0, 2, program, 3, procedure, auth, rpcAuth{}}
	for _, value := range []any{header, arguments} {
		if err := xdr.Write(request, value); err != nil {
			t.Fatal(err)
		}
	}
	var marker [4]byte
	binary.BigEndian.PutUint32(marker[:], uint32(request.Len())|1<<31)
	if _, err := io.Copy(conn, bytes.NewReader(append(marker[:], request.Bytes()...))); err != nil {
		t.Fatal(err)
	}
	response := bytes.NewBuffer(nil)
	for {
		if _, err := io.ReadFull(conn, marker[:]); err != nil {
			t.Fatal(err)
		}
		length := binary.BigEndian.Uint32(marker[:])
		if length&0x7fffffff > 1<<20 {
			t.Fatal("oversized RPC test response")
		}
		if _, err := io.CopyN(response, conn, int64(length&0x7fffffff)); err != nil {
			t.Fatal(err)
		}
		if length>>31 == 1 {
			break
		}
	}
	reader := bytes.NewReader(response.Bytes())
	reply := struct {
		XID, Type, ReplyStatus uint32
		Verifier               rpcAuth
		AcceptStatus           uint32
	}{}
	if err := xdr.Read(reader, &reply); err != nil || reply.XID != 1 || reply.Type != 1 || reply.ReplyStatus != 0 || reply.AcceptStatus != 0 {
		t.Fatalf("RPC reply = %+v, %v", reply, err)
	}
	return reader
}

func rpcStatus(t *testing.T, response *bytes.Reader, expected nfs.NFSStatus) {
	t.Helper()
	status, err := xdr.ReadUint32(response)
	if err != nil || status != uint32(expected) {
		t.Fatalf("RPC NFS status = %d, %v; want %d", status, err, expected)
	}
}

func skipPostAttrs(t *testing.T, reader *bytes.Reader) {
	t.Helper()
	present, err := xdr.ReadUint32(reader)
	if err != nil {
		t.Fatal(err)
	}
	if present != 0 {
		var attr nfs.FileAttribute
		if err := xdr.Read(reader, &attr); err != nil {
			t.Fatal(err)
		}
	}
}

func startServer(t *testing.T, identity *fakeIdentity, readOnly bool, exportName ...string) net.Conn {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	finished := make(chan error, 1)
	go func() { finished <- Serve(listener, identity.fs, identity, readOnly, exportName...) }()
	conn, err := net.DialTimeout("tcp", listener.Addr().String(), 5*time.Second)
	if err != nil {
		listener.Close()
		t.Fatal(err)
	}
	t.Cleanup(func() {
		conn.Close()
		listener.Close()
		select {
		case err := <-finished:
			if !errors.Is(err, net.ErrClosed) {
				t.Errorf("Serve shutdown: %v", err)
			}
		case <-time.After(5 * time.Second):
			t.Error("Serve did not stop after listener close")
		}
	})
	return conn
}

func TestServeRPCAuthStaleReadOnlySyncAndDirectoryCookies(t *testing.T) {
	unixCredential := bytes.NewBuffer(nil)
	if err := xdr.Write(unixCredential, struct {
		Stamp    uint32
		Hostname string
		UID, GID uint32
		Groups   []uint32
	}{1, "Darwin-test", 501, 20, []uint32{20}}); err != nil {
		t.Fatal(err)
	}
	unixAuth := rpcAuth{uint32(nfs.AuthFlavorUnix), unixCredential.Bytes()}
	for _, readOnly := range []bool{false, true} {
		fs := memfs.New()
		writeFile(t, fs, "/file", "before")
		for _, name := range []string{"A.txt", "a.txt", "音.txt"} {
			writeFile(t, fs, "/dir/"+name, name)
		}
		identity := newIdentity(fs)
		conn := startServer(t, identity, readOnly)
		handler := New(fs, identity, readOnly)
		root := handler.ToHandle(fs, nil)
		for _, auth := range []rpcAuth{{}, unixAuth} {
			response := rpcCall(t, conn, 100005, uint32(nfs.MountProcMount), auth, "/")
			rpcStatus(t, response, nfs.NFSStatusOk)
			mounted, err := xdr.ReadOpaque(response)
			if err != nil || !bytes.Equal(root, mounted) {
				t.Fatalf("wire root handle: %x, %v", mounted, err)
			}
			flavors, err := xdr.ReadUint32List(response)
			if err != nil || !reflect.DeepEqual(flavors, []uint32{uint32(nfs.AuthFlavorUnix), uint32(nfs.AuthFlavorNull)}) {
				t.Fatalf("wire auth flavors: %v, %v", flavors, err)
			}
		}
		foreign := bytes.Clone(root)
		foreign[0] ^= 0xff
		for _, handle := range [][]byte{foreign, root[:23]} {
			response := rpcCall(t, conn, 100003, uint32(nfs.NFSProcedureGetAttr), unixAuth, handle)
			rpcStatus(t, response, nfs.NFSStatusStale)
		}
		fileHandle := handler.ToHandle(fs, []string{"file"})
		response := rpcCall(t, conn, 100003, uint32(nfs.NFSProcedureWrite), unixAuth, struct {
			Handle []byte
			Offset uint64
			Count  uint32
			How    uint32
			Data   []byte
		}{fileHandle, 0, 6, 0, []byte("after!")})
		if readOnly {
			rpcStatus(t, response, nfs.NFSStatusROFS)
		} else {
			rpcStatus(t, response, nfs.NFSStatusOk)
			present, err := xdr.ReadUint32(response)
			if err != nil || present != 1 {
				t.Fatalf("missing pre-write WCC: %d, %v", present, err)
			}
			var cache nfs.FileCacheAttribute
			if err := xdr.Read(response, &cache); err != nil {
				t.Fatal(err)
			}
			skipPostAttrs(t, response)
			count, err := xdr.ReadUint32(response)
			if err != nil || count != 6 {
				t.Fatalf("wire write count: %d, %v", count, err)
			}
			stability, err := xdr.ReadUint32(response)
			if err != nil || stability != 2 {
				t.Fatalf("upstream did not report FILE_SYNC: %d, %v", stability, err)
			}
		}
		expected := "after!"
		if readOnly {
			expected = "before"
		}
		contents, err := util.ReadFile(fs, "/file")
		if err != nil || string(contents) != expected {
			t.Fatalf("wire write content: %q, %v", contents, err)
		}

		// A small READDIR count forces multiple pages. Cookies must resume
		// without losing entries and each returned fileid must be a NodeID.
		directoryHandle := handler.ToHandle(fs, []string{"dir"})
		cookie, verifier := uint64(0), uint64(0)
		var names []string
		for page := 0; page < 6; page++ {
			response = rpcCall(t, conn, 100003, uint32(nfs.NFSProcedureReadDir), unixAuth, struct {
				Handle      []byte
				Cookie      uint64
				CookieVerif uint64
				Count       uint32
			}{directoryHandle, cookie, verifier, 1024})
			rpcStatus(t, response, nfs.NFSStatusOk)
			skipPostAttrs(t, response)
			err = xdr.Read(response, &verifier)
			if err != nil || verifier == 0 {
				t.Fatalf("wire cookie verifier: %d, %v", verifier, err)
			}
			next, err := xdr.ReadUint32(response)
			if err != nil {
				t.Fatal(err)
			}
			for next != 0 {
				entry := struct {
					ID     uint64
					Name   []byte
					Cookie uint64
					Next   bool
				}{}
				if err := xdr.Read(response, &entry); err != nil {
					t.Fatal(err)
				}
				name := string(entry.Name)
				if name != "." && name != ".." {
					id, err := identity.NodeID("/dir/" + name)
					if err != nil || entry.ID != id {
						t.Fatalf("wire READDIR fileid: %+v, %v", entry, err)
					}
					names = append(names, name)
				}
				cookie = entry.Cookie
				next = 0
				if entry.Next {
					next = 1
				}
			}
			eof, err := xdr.ReadUint32(response)
			if err != nil {
				t.Fatal(err)
			}
			if eof != 0 {
				break
			}
		}
		if !reflect.DeepEqual(names, []string{"A.txt", "a.txt", "音.txt"}) {
			t.Fatalf("wire pagination lost names/case/Unicode: %v", names)
		}
		writeFile(t, fs, "/dir/new.txt", "new")
		response = rpcCall(t, conn, 100003, uint32(nfs.NFSProcedureReadDir), unixAuth, struct {
			Handle      []byte
			Cookie      uint64
			CookieVerif uint64
			Count       uint32
		}{directoryHandle, cookie, verifier, 1024})
		rpcStatus(t, response, nfs.NFSStatusBadCookie)
		if err := fs.Remove("/file"); err != nil {
			t.Fatal(err)
		}
		identity.remove("/file")
		response = rpcCall(t, conn, 100003, uint32(nfs.NFSProcedureGetAttr), unixAuth, fileHandle)
		rpcStatus(t, response, nfs.NFSStatusStale)
	}
}
