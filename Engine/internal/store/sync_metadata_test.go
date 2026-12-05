package store

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"strings"
	"testing"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

func syncMetadataDigest(contents string) string {
	sum := sha256.Sum256([]byte(contents))
	return hex.EncodeToString(sum[:])
}

func TestFinishMovePropagatesHashToDependentReplacementIdentity(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	source := insertMetadataTestNode(t, s, 1, "source", false)
	replacement := insertMetadataTestNode(t, s, 1, "target", false)
	base := remote.Version{Exists: true, Size: 17, ModTime: 1, Hash: syncMetadataDigest("original contents")}
	o := &Operation{ID: uuid(), Node: source, Kind: "move", Path: "source", Dest: "target", Base: base}
	dependent := uuid()
	for _, operation := range []*Operation{o, {ID: dependent, Node: replacement, Kind: "delete", Path: "target", Base: base}} {
		depends := "[]"
		if operation.ID == dependent {
			depends = encode([]string{o.ID})
		}
		if _, err := s.db.Exec(`INSERT INTO ops(id,node,kind,path,dest,base,generation,size,mtime,state,depends) VALUES(?,?,?,?,?,?,0,17,1,'queued',?)`, operation.ID, operation.Node, operation.Kind, operation.Path, operation.Dest, encode(operation.Base), depends); err != nil {
			s.mu.Unlock()
			t.Fatal(err)
		}
	}
	s.mu.Unlock()
	observed := remote.Version{Exists: true, Size: 17, ModTime: 2, ETag: "new-move-etag"}
	if err := s.finishMetadata(o, observed); err != nil {
		t.Fatal(err)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	queued, err := scanOp(s.db.QueryRow(`SELECT `+opCols+` FROM ops WHERE id=?`, dependent))
	if err != nil || queued.Base.Hash != base.Hash || queued.Base.ModTime != observed.ModTime {
		t.Fatalf("dependent identity lost move baseline: op=%+v err=%v", queued, err)
	}
	node, err := s.nodeByID(replacement)
	if err != nil || node.Base != queued.Base {
		t.Fatalf("replacement node baseline differs from operation: node=%+v op=%+v err=%v", node, queued, err)
	}
}

func TestFinishMoveRejectsInconsistentObservedHashAndSize(t *testing.T) {
	for _, scenario := range []string{"hash", "size", "directory"} {
		t.Run(scenario, func(t *testing.T) {
			s := newMetadataTestStore(t)
			s.mu.Lock()
			id := insertMetadataTestNode(t, s, 1, "source", false)
			original, err := s.nodeByID(id)
			s.mu.Unlock()
			if err != nil {
				t.Fatal(err)
			}
			base := remote.Version{Exists: true, Size: 17, Hash: syncMetadataDigest("original contents")}
			observed := base
			switch scenario {
			case "hash":
				observed.Hash = syncMetadataDigest("changed contents")
			case "size":
				observed.Size++
			case "directory":
				observed.IsDir = true
			}
			if err := s.finishMetadata(&Operation{ID: uuid(), Node: id, Kind: "move", Base: base}, observed); !errors.Is(err, remote.ErrConflict) {
				t.Fatalf("inconsistent move %s accepted: %v", scenario, err)
			}
			s.mu.Lock()
			current, err := s.nodeByID(id)
			s.mu.Unlock()
			if err != nil || *current != *original {
				t.Fatalf("rejected metadata changed local node: current=%+v original=%+v err=%v", current, original, err)
			}
		})
	}
}

type syncMetadataDownloadBackend struct {
	remote.Backend
	version remote.Version
	data    string
}

func (b *syncMetadataDownloadBackend) Stat(context.Context, string) (remote.Version, error) {
	return b.version, nil
}
func (b *syncMetadataDownloadBackend) Open(_ context.Context, _ string, offset, length int64) (io.ReadCloser, error) {
	if offset < 0 || offset > int64(len(b.data)) {
		return nil, io.EOF
	}
	end := int64(len(b.data))
	if length >= 0 {
		end = min(end, offset+length)
	}
	return io.NopCloser(strings.NewReader(b.data[offset:end])), nil
}
func (*syncMetadataDownloadBackend) Close() error { return nil }

func TestCompleteMoveRejectsChangedDestinationBytes(t *testing.T) {
	s := newMetadataTestStore(t)
	s.mu.Lock()
	id := insertMetadataTestNode(t, s, 1, "source", false)
	s.mu.Unlock()
	base := remote.Version{Exists: true, Size: 17, ModTime: 1, ETag: "source-etag", Hash: syncMetadataDigest("original contents")}
	destination := remote.Version{Exists: true, Size: 17, ModTime: 2, ETag: "external-etag"}
	b := &syncMetadataDownloadBackend{version: destination, data: "external contents"}
	operation := &Operation{ID: uuid(), Node: id, Kind: "move", Path: "source", Dest: "target", Base: base}
	if err := s.completeMove(context.Background(), b, operation, destination); !errors.Is(err, remote.ErrConflict) {
		t.Fatalf("source hash adopted under an unrelated destination ETag: %v", err)
	}
}

func TestSmallWeakDownloadsAcquireContentHashForPinAndRead(t *testing.T) {
	for _, pin := range []bool{false, true} {
		name := "read"
		if pin {
			name = "continuous-pin"
		}
		t.Run(name, func(t *testing.T) {
			s := newMetadataTestStore(t)
			data := strings.Repeat("x", 41)
			version := remote.Version{Exists: true, Size: int64(len(data)), ModTime: 1, ETag: "W/second", Hash: "untrusted-server-hash"}
			s.mu.Lock()
			id := insertMetadataTestNode(t, s, 1, "file", false)
			if _, err := s.db.Exec(`UPDATE nodes SET size=?,complete=0,base=? WHERE id=?`, len(data), encode(version), id); err != nil {
				s.mu.Unlock()
				t.Fatal(err)
			}
			if _, err := s.db.Exec(`INSERT INTO pins(node) VALUES(?)`, id); err != nil {
				s.mu.Unlock()
				t.Fatal(err)
			}
			s.backend = &syncMetadataDownloadBackend{version: version, data: data}
			s.online.Store(true)
			node, err := s.nodeByID(id)
			s.mu.Unlock()
			if err != nil {
				t.Fatal(err)
			}
			if pin {
				err = s.pinFile(node)
			} else {
				buf := make([]byte, len(data))
				_, err = s.readAt(id, buf, 0)
				if string(buf) != data {
					t.Fatalf("ordinary read returned %q", buf)
				}
			}
			if err != nil {
				t.Fatal(err)
			}
			s.mu.Lock()
			committed, err := s.nodeByID(id)
			s.mu.Unlock()
			if err != nil || !committed.Complete || committed.Base.Hash != syncMetadataDigest(data) {
				t.Fatalf("download did not acquire verified baseline hash: node=%+v err=%v", committed, err)
			}
		})
	}
}
