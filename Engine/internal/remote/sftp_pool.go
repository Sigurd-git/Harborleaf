package remote

import (
	"context"
	"errors"
	"path"
	"sync"
	"time"

	sftpprotocol "github.com/pkg/sftp"
	"github.com/rclone/rclone/lib/encoder"
)

const sftpCommitPoolSize = 8

// Each exclusive lease owns a persistent, authenticated SFTP client. A caller
// deadline may close only that lease's transport; no rclone pool/master is used.
type sftpCommitSession struct {
	client         *sftpprotocol.Client
	root           string
	encoding       encoder.MultiEncoder
	closeResources func()
	closeOnce      sync.Once
}

func (s *sftpCommitSession) close() { s.closeOnce.Do(s.closeResources) }

func (s *sftpCommitSession) initialize(root string, encoding encoder.MultiEncoder) error {
	if _, supported := s.client.HasExtension("posix-rename@openssh.com"); !supported {
		return ErrUnsupported
	}
	if !path.IsAbs(root) {
		working, err := s.client.Getwd()
		if err != nil {
			return remoteError("resolve SFTP root", err)
		}
		root = path.Join(encoding.ToStandardPath(working), root)
	}
	s.root, s.encoding = root, encoding
	return nil
}

func (s *sftpCommitSession) checkExpected(name string, expected *Version) error {
	if expected == nil {
		return nil
	}
	info, err := s.client.Stat(s.encoding.FromStandardPath(path.Join(s.root, name)))
	err = remoteError("check SFTP commit version", err)
	if errors.Is(err, ErrNotFound) {
		if !expected.Exists {
			return nil
		}
		return ErrConflict
	}
	if err != nil {
		return err
	}
	if !expected.Exists || expected.IsDir != info.IsDir() || expected.Size != info.Size() || (expected.ModTime != 0 && expected.ModTime != info.ModTime().UnixNano()) {
		return ErrConflict
	}
	return nil
}

type sftpCommitPool struct {
	mu     sync.Mutex
	idle   []*sftpCommitSession
	all    map[*sftpCommitSession]struct{}
	closed bool
	ctx    context.Context
	cancel context.CancelFunc
	slots  chan struct{}
	dial   func(context.Context) (*sftpCommitSession, error)
}

func newSFTPCommitPool(dial func(context.Context) (*sftpCommitSession, error)) *sftpCommitPool {
	ctx, cancel := context.WithCancel(context.Background())
	return &sftpCommitPool{ctx: ctx, cancel: cancel, slots: make(chan struct{}, sftpCommitPoolSize), all: make(map[*sftpCommitSession]struct{}), dial: dial}
}

func (p *sftpCommitPool) acquire(ctx context.Context) (*sftpCommitSession, error) {
	select {
	case p.slots <- struct{}{}:
	case <-ctx.Done():
		return nil, remoteError("wait for SFTP commit", ctx.Err())
	case <-p.ctx.Done():
		return nil, ErrOffline
	}
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		<-p.slots
		return nil, ErrOffline
	}
	if count := len(p.idle); count > 0 {
		session := p.idle[count-1]
		p.idle = p.idle[:count-1]
		p.mu.Unlock()
		return session, nil
	}
	p.mu.Unlock()
	connecting, cancel := context.WithCancel(ctx)
	stop := context.AfterFunc(p.ctx, cancel)
	session, err := p.dial(connecting)
	stop()
	cancel()
	if err != nil {
		<-p.slots
		return nil, err
	}
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		session.close()
		<-p.slots
		return nil, ErrOffline
	}
	p.all[session] = struct{}{}
	p.mu.Unlock()
	return session, nil
}

func (p *sftpCommitPool) release(session *sftpCommitSession, keep bool) {
	p.mu.Lock()
	keep = keep && !p.closed
	if keep {
		p.idle = append(p.idle, session)
	} else {
		delete(p.all, session)
	}
	p.mu.Unlock()
	if !keep {
		session.close()
	}
	<-p.slots
}

func (p *sftpCommitPool) run(ctx context.Context, commit func(context.Context, *sftpCommitSession) error) error {
	ctx, cancel := context.WithTimeout(ctx, time.Minute)
	defer cancel()
	session, err := p.acquire(ctx)
	if err != nil {
		return err
	}
	stop := context.AfterFunc(ctx, session.close)
	err = commit(ctx, session)
	stop()
	if ctx.Err() != nil {
		err = remoteError("SFTP commit", ctx.Err())
	}
	// Logical conflicts leave a healthy session reusable. Unknown/network errors
	// discard it. Never replay a rename whose response may have been lost.
	keep := ctx.Err() == nil && (err == nil || errors.Is(err, ErrConflict) || errors.Is(err, ErrNotFound) || errors.Is(err, ErrUnsupported))
	p.release(session, keep)
	return err
}

func (p *sftpCommitPool) close() {
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return
	}
	p.closed = true
	p.cancel()
	sessions := make([]*sftpCommitSession, 0, len(p.all))
	for session := range p.all {
		sessions = append(sessions, session)
	}
	p.idle = nil
	p.all = nil
	p.mu.Unlock()
	for _, session := range sessions {
		session.close()
	}
}
