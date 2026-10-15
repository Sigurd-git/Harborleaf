package store

import (
	"io"
	"strings"
	"sync/atomic"
	"testing"
)

func TestUploadStreamProgressDoesNotCommitAdvisoryBytes(t *testing.T) {
	s := newMetadataTestStore(t)
	contents := "durable upload content"
	o := backgroundTestUpload(t, s, "upload", contents)
	var commits atomic.Int64
	backgroundTestCommitHook(t, s, func() int { commits.Add(1); return 0 })
	p := &progressReader{reader: strings.NewReader(contents), store: s, operationID: o.ID}
	if _, err := io.Copy(io.Discard, p); err != nil {
		t.Fatal(err)
	}
	status, err := s.Status()
	if err != nil || len(status.Transfers) != 1 || status.Transfers[0].Bytes != int64(len(contents)) {
		t.Fatalf("active progress missing: %+v %v", status, err)
	}
	var stored int64
	if err := s.db.QueryRow(`SELECT bytes FROM ops WHERE id=?`, o.ID).Scan(&stored); err != nil {
		t.Fatal(err)
	}
	if commits.Load() != 0 || stored != 0 {
		t.Fatalf("advisory progress caused durable writes: commits=%d stored=%d", commits.Load(), stored)
	}
	// Releasing an upload's ephemeral progress returns to the persisted state;
	// recovery uses verify/hash rather than treating these bytes as a resume offset.
	s.uploads.Delete(o.ID)
	status, err = s.Status()
	if err != nil || status.Transfers[0].Bytes != 0 {
		t.Fatalf("ephemeral upload progress survived release: %+v %v", status, err)
	}
}
