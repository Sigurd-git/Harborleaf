package nfsserver

import (
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"os"
	"sort"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/go-git/go-billy/v5"
	"github.com/go-git/go-billy/v5/memfs"
	nfs "github.com/willscott/go-nfs"
	"github.com/willscott/go-nfs/file"
)

// Immutable entries model Store's exact directory path: SQL-sorted FileInfo
// values with persistent IDs and syscall metadata, without remote I/O.
type countedDirectoryEntry struct {
	name  string
	id    uint64
	calls *atomic.Uint64
}

func (e countedDirectoryEntry) Name() string             { return e.name }
func (e countedDirectoryEntry) PersistentNodeID() uint64 { return e.id }
func (e countedDirectoryEntry) Size() int64              { return 4096 }
func (e countedDirectoryEntry) Mode() os.FileMode        { return 0600 }
func (e countedDirectoryEntry) ModTime() time.Time       { return time.Unix(1, 0) }
func (e countedDirectoryEntry) IsDir() bool              { return false }
func (e countedDirectoryEntry) Sys() any {
	e.calls.Add(1)
	return &syscall.Stat_t{Ino: e.id, Uid: 501, Gid: 20, Nlink: 1}
}

type snapshotDirectoryFS struct {
	billy.Filesystem
	entries []os.FileInfo
}

type revisionDirectoryFS struct {
	*snapshotDirectoryFS
}

func (f *revisionDirectoryFS) CachedDirectoryRevision(string) (uint64, uint64, error) {
	return 1, 1, nil
}

func BenchmarkDirectory4096PreparedContinuation(b *testing.B) {
	_, fs, _ := directoryPerformanceFixture()
	versioned := &revisionDirectoryFS{fs}
	h := New(versioned, newIdentity(versioned), false)
	entries, err := h.fs.ReadDir("/")
	if err != nil {
		b.Fatal(err)
	}
	verifier := h.VerifierFor("/", entries)
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		entries := h.DataForVerifier("/", verifier)
		if len(entries) != 4096 {
			b.Fatal("prepared continuation missed")
		}
		for _, entry := range entries[:63] {
			_ = nfs.ToFileAttribute(entry, entry.Name())
		}
	}
}

type originalDirectoryInfo struct {
	os.FileInfo
	metadata file.FileInfo
}

func (e originalDirectoryInfo) Sys() any { return e.metadata }

func originalDirectoryVerifier(handler *Handler, entries []os.FileInfo) uint64 {
	digest := sha256.New()
	digest.Write(handler.volume[:])
	var encoded [8]byte
	binary.BigEndian.PutUint64(encoded[:], 1)
	digest.Write(encoded[:])
	for _, entry := range entries {
		binary.BigEndian.PutUint64(encoded[:], uint64(len(entry.Name())))
		digest.Write(encoded[:])
		digest.Write([]byte(entry.Name()))
		binary.BigEndian.PutUint64(encoded[:], file.GetInfo(entry).Fileid)
		digest.Write(encoded[:])
	}
	return binary.BigEndian.Uint64(digest.Sum(nil)[:8])
}

func (f *snapshotDirectoryFS) ReadDir(string) ([]os.FileInfo, error) {
	return append([]os.FileInfo(nil), f.entries...), nil
}

func directoryPerformanceFixture() (*Handler, *snapshotDirectoryFS, *atomic.Uint64) {
	calls := &atomic.Uint64{}
	fs := &snapshotDirectoryFS{Filesystem: memfs.New()}
	for i := 0; i < 4096; i++ {
		fs.entries = append(fs.entries, countedDirectoryEntry{fmt.Sprintf("音-%04d-é.txt", i), uint64(i + 2), calls})
	}
	return New(fs, newIdentity(fs), false), fs, calls
}

func TestDirectoryMetadataOnlyExtractedForEmittedPage(t *testing.T) {
	handler, _, calls := directoryPerformanceFixture()
	entries, err := handler.fs.ReadDir("/")
	if err != nil || len(entries) != 4096 {
		t.Fatalf("listing: entries=%d err=%v", len(entries), err)
	}
	if calls.Load() != 0 {
		t.Fatal("ReadDir extracted syscall metadata for entries outside this page")
	}
	verifier := handler.VerifierFor("/", entries)
	if verifier == 0 || calls.Load() != 0 {
		t.Fatal("verifier extracted syscall metadata instead of persistent IDs")
	}
	for _, entry := range entries[:63] {
		attrs := nfs.ToFileAttribute(entry, entry.Name())
		stable := entry.(interface{ PersistentNodeID() uint64 }).PersistentNodeID()
		if attrs.Fileid != stable || attrs.UID != 501 || attrs.GID != 20 || attrs.Nlink != 1 {
			t.Fatalf("page lost persistent identity/ownership: %+v", attrs)
		}
	}
	if got := calls.Load(); got != 126 { // file.GetInfo probes Sys twice for Stat_t.
		t.Fatalf("page did unexpected metadata work: calls=%d want=126", got)
	}
}

func BenchmarkDirectory4096PagePreparation(b *testing.B) {
	for _, original := range []bool{true, false} {
		b.Run(fmt.Sprintf("original=%v", original), func(b *testing.B) {
			handler, fs, _ := directoryPerformanceFixture()
			b.ReportAllocs()
			b.ResetTimer()
			for i := 0; i < b.N; i++ {
				var entries []os.FileInfo
				if original {
					input, _ := fs.ReadDir("/")
					entries = make([]os.FileInfo, len(input))
					for index, entry := range input {
						// Same work as the previous adapter: Join, extract Sys,
						// wrap every entry, then sort and hash the whole list.
						_ = handler.fs.Join("/", entry.Name())
						metadata := identityMetadata(entry, entry.(countedDirectoryEntry).id)
						entries[index] = originalDirectoryInfo{FileInfo: entry, metadata: metadata}
					}
					sort.Slice(entries, func(i, j int) bool { return entries[i].Name() < entries[j].Name() })
				} else {
					var err error
					entries, err = handler.fs.ReadDir("/")
					if err != nil {
						b.Fatal(err)
					}
				}
				// Upstream performs this sort even if the adapter already sorted.
				sort.Slice(entries, func(i, j int) bool { return entries[i].Name() < entries[j].Name() })
				var verifier uint64
				if original {
					verifier = originalDirectoryVerifier(handler, entries)
				} else {
					verifier = handler.VerifierFor("/", entries)
				}
				if verifier == 0 {
					b.Fatal("empty verifier")
				}
				for _, entry := range entries[:63] {
					_ = nfs.ToFileAttribute(entry, entry.Name())
				}
			}
		})
	}
}
