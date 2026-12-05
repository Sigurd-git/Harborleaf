package nfsserver

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"os"
	"reflect"
	"sort"
	"sync/atomic"
	"testing"

	"github.com/go-git/go-billy/v5"
	"github.com/go-git/go-billy/v5/memfs"
	nfs "github.com/willscott/go-nfs"
	"github.com/willscott/go-nfs-client/nfs/xdr"
)

// Reverse alternating listings to ensure continuation depends on upstream's
// sorting and the identity-based verifier, not on the backend's return order.
type alternatingDirectoryFS struct {
	billy.Filesystem
	reads atomic.Uint64
}

func (fs *alternatingDirectoryFS) ReadDir(name string) ([]os.FileInfo, error) {
	entries, err := fs.Filesystem.ReadDir(name)
	if fs.reads.Add(1)%2 != 0 {
		for left, right := 0, len(entries)-1; left < right; left, right = left+1, right-1 {
			entries[left], entries[right] = entries[right], entries[left]
		}
	}
	return entries, err
}

type directoryPageEntry struct {
	ID     uint64
	Name   []byte
	Cookie uint64
}

func readDirectoryPage(t *testing.T, response *bytes.Reader, plus bool) (uint64, []directoryPageEntry, bool) {
	t.Helper()
	rpcStatus(t, response, nfs.NFSStatusOk)
	skipPostAttrs(t, response)
	var verifier uint64
	if err := xdr.Read(response, &verifier); err != nil || verifier == 0 {
		t.Fatalf("invalid directory verifier: %d, %v", verifier, err)
	}
	next, err := xdr.ReadUint32(response)
	if err != nil {
		t.Fatal(err)
	}
	var entries []directoryPageEntry
	for next != 0 {
		entry := struct {
			ID     uint64
			Name   []byte
			Cookie uint64
			Next   bool
		}{}
		if plus {
			withAttrs := struct {
				ID         uint64
				Name       []byte
				Cookie     uint64
				Attributes *nfs.FileAttribute `xdr:"optional"`
				Handle     *[]byte            `xdr:"optional"`
				Next       bool
			}{}
			if err := xdr.Read(response, &withAttrs); err != nil {
				t.Fatal(err)
			}
			entry.ID, entry.Name, entry.Cookie, entry.Next = withAttrs.ID, withAttrs.Name, withAttrs.Cookie, withAttrs.Next
			if string(withAttrs.Name) != "." && string(withAttrs.Name) != ".." {
				if withAttrs.Attributes == nil || withAttrs.Attributes.Fileid != withAttrs.ID {
					t.Fatalf("READDIRPLUS attributes disagree with fileid for %q", withAttrs.Name)
				}
				if withAttrs.Handle == nil || len(*withAttrs.Handle) != handleSize {
					t.Fatalf("missing persistent READDIRPLUS handle for %q", withAttrs.Name)
				}
				if binary.BigEndian.Uint64((*withAttrs.Handle)[16:]) != withAttrs.ID {
					t.Fatalf("READDIRPLUS handle disagrees with fileid for %q", withAttrs.Name)
				}
			}
		} else if err := xdr.Read(response, &entry); err != nil {
			t.Fatal(err)
		}
		entries = append(entries, directoryPageEntry{entry.ID, entry.Name, entry.Cookie})
		next = 0
		if entry.Next {
			next = 1
		}
	}
	eof, err := xdr.ReadUint32(response)
	if err != nil || response.Len() != 0 {
		t.Fatalf("invalid directory EOF/trailing bytes: %d, %v, %d bytes", eof, err, response.Len())
	}
	return verifier, entries, eof != 0
}

func TestStable4096DirectoryPagination(t *testing.T) {
	test4096DirectoryPagination(t, false)
}

func TestPrepared4096DirectoryPagination(t *testing.T) {
	test4096DirectoryPagination(t, true)
}

type immutableRevisionFS struct {
	billy.Filesystem
	identity *fakeIdentity
}

func (f *immutableRevisionFS) CachedDirectoryRevision(name string) (uint64, uint64, error) {
	id, err := f.identity.NodeID(name)
	return id, 1, err
}

func test4096DirectoryPagination(t *testing.T, prepared bool) {
	fs := &alternatingDirectoryFS{Filesystem: memfs.New()}
	const count = 4096
	names := make([]string, count)
	for index := range names {
		prefix := []string{"A", "a", "音"}[index%3]
		names[index] = fmt.Sprintf("%s-%04d-é.txt", prefix, index)
		writeFile(t, fs, "/dir/"+names[index], "stable")
	}
	sort.Strings(names)
	identity := newIdentity(fs)
	if prepared {
		identity.fs = &immutableRevisionFS{Filesystem: fs, identity: newIdentity(fs)}
	}
	handler := New(fs, identity, false)
	directoryHandle := handler.ToHandle(fs, []string{"dir"})
	ids := make(map[string]uint64, count)
	for _, name := range names {
		id, err := identity.NodeID("/dir/" + name)
		if err != nil {
			t.Fatal(err)
		}
		ids[name] = id
	}
	for _, test := range []struct {
		name    string
		plus    bool
		budget  uint32
		restart bool
	}{
		{"READDIR-8192", false, 8192, false},
		{"READDIR-32768", false, 32768, false},
		{"READDIRPLUS-8192-restart", true, 8192, true},
		{"READDIRPLUS-32768", true, 32768, false},
	} {
		t.Run(test.name, func(t *testing.T) {
			conn := startServer(t, identity, false)
			cookie, verifier := uint64(0), uint64(0)
			seen := make([]string, 0, count)
			calls := uint64(0)
			readsBefore := fs.reads.Load()
			restarted := false
			pageCall := func(cookie, verifier uint64) (uint64, []directoryPageEntry, bool) {
				calls++
				procedure := nfs.NFSProcedureReadDir
				var arguments any = struct {
					Handle      []byte
					Cookie      uint64
					CookieVerif uint64
					Count       uint32
				}{directoryHandle, cookie, verifier, test.budget}
				if test.plus {
					procedure = nfs.NFSProcedureReadDirPlus
					arguments = struct {
						Handle      []byte
						Cookie      uint64
						CookieVerif uint64
						DirCount    uint32
						MaxCount    uint32
					}{directoryHandle, cookie, verifier, 4096, test.budget}
				}
				response := rpcCall(t, conn, 100003, uint32(procedure), rpcAuth{}, arguments)
				return readDirectoryPage(t, response, test.plus)
			}
			for page := 0; ; page++ {
				if page > count {
					t.Fatal("directory traversal never reached EOF")
				}
				nextVerifier, entries, eof := pageCall(cookie, verifier)
				if verifier != 0 && nextVerifier != verifier {
					t.Fatal("stable namespace changed cookie verifier")
				}
				// A retransmitted continuation must reproduce exactly the same page.
				if page == 3 {
					v, repeated, repeatedEOF := pageCall(cookie, verifier)
					if v != nextVerifier || repeatedEOF != eof || !reflect.DeepEqual(repeated, entries) {
						t.Fatal("retrying the same cookie lost or duplicated entries")
					}
				}
				verifier = nextVerifier
				before := len(seen)
				for _, entry := range entries {
					name := string(entry.Name)
					if name == "." || name == ".." {
						if page != 0 {
							t.Fatal("continuation repeated dot entries")
						}
						continue
					}
					if len(seen) >= count || name != names[len(seen)] || entry.ID != ids[name] || entry.Cookie != uint64(len(seen)+2) {
						t.Fatalf("page %d index %d: missing/duplicate/name/inode/cookie mismatch: %+v", page, len(seen), entry)
					}
					seen = append(seen, name)
					cookie = entry.Cookie
				}
				if eof {
					if !reflect.DeepEqual(seen, names) {
						t.Fatalf("premature EOF: returned %d of %d entries", len(seen), count)
					}
					break
				}
				if len(seen) == before {
					t.Fatal("non-EOF page did not advance its cookie")
				}
				if test.restart && !restarted && len(seen) >= count/2 {
					conn.Close()
					conn = startServer(t, identity.reopen(), false)
					restarted = true
				}
			}
			// Continuing from the last cookie is an empty EOF page, not a restart.
			v, entries, eof := pageCall(cookie, verifier)
			if v != verifier || !eof || len(entries) != 0 {
				t.Fatal("terminal cookie did not remain at EOF")
			}
			reads := fs.reads.Load() - readsBefore
			if !prepared && reads != calls {
				t.Fatalf("expected fresh listing per RPC: %d reads for %d calls", reads, calls)
			}
			wantReads := uint64(1)
			if test.restart {
				wantReads = 2
			}
			if prepared && reads != wantReads {
				t.Fatalf("prepared pagination reloaded directory: reads=%d want=%d RPCs=%d", reads, wantReads, calls)
			}
			t.Logf("returned all %d names exactly once across %d RPCs; backend reads: %d; prepared: %v; restart: %v", count, calls, reads, prepared, restarted)
		})
	}
}
