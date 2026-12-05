package store

import (
	"io"
	"sync/atomic"
)

type downloadProgress struct {
	path  string
	total int64
	bytes atomic.Int64
}
type progressReader struct {
	reader      io.Reader
	store       *Store
	operationID string
	download    *downloadProgress
	bytes       int64
	upload      *atomic.Int64
}

func (p *progressReader) Read(data []byte) (int, error) {
	n, e := p.reader.Read(data)
	p.bytes += int64(n)
	p.store.transferred.Add(int64(n))
	if p.download != nil {
		// A transfer reports the whole file: committed ranges are the initial
		// value, and this reader contributes only its currently streamed bytes.
		p.download.bytes.Store(min(p.download.total, p.download.bytes.Load()+int64(n)))
	}
	if p.operationID != "" {
		if p.upload == nil {
			value, _ := p.store.uploads.LoadOrStore(p.operationID, &atomic.Int64{})
			p.upload = value.(*atomic.Int64)
		}
		// Stream progress is advisory. Recovery verifies the immutable snapshot
		// and remote result; persisting every first read and EOF would add two
		// FULL transactions for each small file without making it recoverable.
		p.upload.Store(p.bytes)
	}
	return n, e
}
