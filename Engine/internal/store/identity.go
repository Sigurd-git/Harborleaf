package store

import (
	"context"
	"database/sql"
	"time"

	"github.com/Sigurd-git/cloudmount/engine/internal/remote"
)

// Explicit resume reconstructs against the original factory identity. Network
// and Close calls run outside mu; the epoch prevents a later failure from being
// erased by an older successful probe. Ordinary reconnect never clears a block.
func (s *Store) resumeOriginalIdentity() error {
	s.identityResume.Lock()
	defer s.identityResume.Unlock()
	s.mu.Lock()
	if !s.runtimeIdentityBlocked {
		s.mu.Unlock()
		return nil
	}
	var original string
	err := s.db.QueryRow(`SELECT value FROM meta WHERE key='identity'`).Scan(&original)
	if err != nil || original != s.opts.Identity || s.factory == nil {
		s.mu.Unlock()
		if err != nil {
			return err
		}
		return ErrIdentity
	}
	factory, epoch := s.factory, s.identityEpoch
	var baseline string
	if err := s.db.QueryRow(`SELECT value FROM meta WHERE key='ssh_identity'`).Scan(&baseline); err != nil && err != sql.ErrNoRows {
		s.mu.Unlock()
		return err
	}
	s.mu.Unlock()
	ctx, cancel := context.WithTimeout(s.ctx, 10*time.Second)
	defer cancel()
	b, err := factory(ctx)
	if err == nil && baseline != "" {
		identity, ok := b.(interface{ IdentityFingerprint() string })
		if !ok || identity.IdentityFingerprint() != baseline {
			err = remote.ErrIdentityChanged
		}
	}
	if err == nil {
		var root remote.Version
		root, err = b.Stat(ctx, "")
		if err == nil && (!root.Exists || !root.IsDir) {
			err = remote.ErrNotFound
		}
	}
	if err != nil {
		if b != nil {
			_ = b.Close()
		}
		s.remoteFailure(err)
		return err
	}
	s.mu.Lock()
	if s.identityEpoch != epoch || s.ctx.Err() != nil {
		s.mu.Unlock()
		_ = b.Close()
		return ErrIdentity
	}
	_, err = s.db.Exec(`INSERT INTO meta(key,value) VALUES('identity_blocked','0'),('paused','0') ON CONFLICT(key) DO UPDATE SET value=excluded.value`)
	if err != nil {
		s.mu.Unlock()
		_ = b.Close()
		return err
	}
	old := s.backend
	s.backend = b
	s.identityEpoch++
	s.runtimeIdentityBlocked = false
	s.blocked.Store(false)
	s.paused.Store(false)
	s.online.Store(true)
	s.lastError = ""
	s.mu.Unlock()
	if old != nil {
		_ = old.Close()
	}
	s.signal()
	return nil
}
