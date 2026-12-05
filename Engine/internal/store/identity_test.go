package store

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

type identityProbeBackend struct {
	remote.Backend
	entered, release chan struct{}
	closed           atomic.Int64
	fingerprint      string
}

func (b *identityProbeBackend) Stat(ctx context.Context, p string) (remote.Version, error) {
	if b.entered != nil {
		close(b.entered)
		select {
		case <-b.release:
		case <-ctx.Done():
			return remote.Version{}, ctx.Err()
		}
	}
	return remote.Version{Exists: true, IsDir: p == ""}, nil
}
func (b *identityProbeBackend) Close() error                { b.closed.Add(1); return nil }
func (b *identityProbeBackend) Conditional() bool           { return false }
func (b *identityProbeBackend) IdentityFingerprint() string { return b.fingerprint }

func assertIdentityBlocked(t *testing.T, s *Store) {
	t.Helper()
	status, err := s.Status()
	if err != nil {
		t.Fatal(err)
	}
	if !status.IdentityBlocked || !status.Paused || status.Online || !strings.Contains(status.LastError, "远端目标已改变") {
		t.Fatalf("identity failure not visible/sticky: %+v", status)
	}
	var blocked, paused string
	if err := s.db.QueryRow(`SELECT value FROM meta WHERE key='identity_blocked'`).Scan(&blocked); err != nil {
		t.Fatal(err)
	}
	if err := s.db.QueryRow(`SELECT value FROM meta WHERE key='paused'`).Scan(&paused); err != nil {
		t.Fatal(err)
	}
	if blocked != "1" || paused != "1" {
		t.Fatalf("non-durable barriers: blocked=%q paused=%q", blocked, paused)
	}
}

func TestRuntimeSSHIdentityBlockSurvivesRestartWithJournal(t *testing.T) {
	s := newMetadataTestStore(t)
	id := insertDispatchOperation(t, s, "mkdir", "preserved", "", "queued", "")
	s.online.Store(true)
	s.remoteFailure(fmt.Errorf("wrapped: %w", remote.ErrIdentityChanged))
	s.remoteFailure(errors.New("later unrelated network error"))
	assertIdentityBlocked(t, s)
	opts := s.opts
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}
	reopened, err := Open(opts)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()
	assertIdentityBlocked(t, reopened)
	var factoryCalls atomic.Int64
	if err := reopened.Start(func(context.Context) (remote.Backend, error) {
		factoryCalls.Add(1)
		return nil, errors.New("must not reconnect")
	}); err != nil {
		t.Fatal(err)
	}
	if factoryCalls.Load() != 0 {
		t.Fatal("restart reconnected despite durable block")
	}
	var state, operationID string
	if err := reopened.db.QueryRow(`SELECT id,state FROM ops WHERE id=?`, id).Scan(&operationID, &state); err != nil {
		t.Fatal(err)
	}
	if operationID != id || state != "queued" {
		t.Fatalf("identity failure changed journal: %s %s", operationID, state)
	}
}

func TestRuntimeSSHIdentityResumeRequiresOriginalVerifiedTarget(t *testing.T) {
	s := newMetadataTestStore(t)
	s.remoteFailure(remote.ErrIdentityChanged)
	s.factory = func(context.Context) (remote.Backend, error) { return nil, remote.ErrIdentityChanged }
	if err := s.Pause(false); !errors.Is(err, remote.ErrIdentityChanged) {
		t.Fatalf("changed target resumed: %v", err)
	}
	assertIdentityBlocked(t, s)
	candidate := &identityProbeBackend{}
	s.factory = func(context.Context) (remote.Backend, error) { return candidate, nil }
	if err := s.Pause(false); err != nil {
		t.Fatal(err)
	}
	status, err := s.Status()
	if err != nil || status.IdentityBlocked || status.Paused || !status.Online || status.LastError != "" {
		t.Fatalf("verified original target did not resume: %+v %v", status, err)
	}
	var blocked, paused string
	if err := s.db.QueryRow(`SELECT value FROM meta WHERE key='identity_blocked'`).Scan(&blocked); err != nil {
		t.Fatal(err)
	}
	if err := s.db.QueryRow(`SELECT value FROM meta WHERE key='paused'`).Scan(&paused); err != nil {
		t.Fatal(err)
	}
	if blocked != "0" || paused != "0" {
		t.Fatalf("resume was not durable: %q %q", blocked, paused)
	}
}

func TestStartupIdentityMismatchResumeReturnsErrorWithoutClearingPause(t *testing.T) {
	s := newMetadataTestStore(t)
	if err := s.Pause(true); err != nil {
		t.Fatal(err)
	}
	opts := s.opts
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}
	opts.Identity = "different-target"
	reopened, err := Open(opts)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()
	if err := reopened.Pause(false); !errors.Is(err, ErrIdentity) {
		t.Fatalf("resume falsely reported success for a changed startup target: %v", err)
	}
	status, err := reopened.Status()
	if err != nil || !status.IdentityBlocked || !status.Paused || status.Online {
		t.Fatalf("failed resume changed barriers: %+v %v", status, err)
	}
}

func TestRuntimeSSHIdentityResumeChecksDurableFingerprint(t *testing.T) {
	s := newMetadataTestStore(t)
	s.backend = &identityProbeBackend{fingerprint: "original"}
	s.remoteFailure(remote.ErrIdentityChanged)
	changed := &identityProbeBackend{fingerprint: "changed"}
	s.factory = func(context.Context) (remote.Backend, error) { return changed, nil }
	if err := s.Pause(false); !errors.Is(err, remote.ErrIdentityChanged) {
		t.Fatalf("legacy factory resnapshot redirected replay: %v", err)
	}
	assertIdentityBlocked(t, s)
	if changed.closed.Load() != 1 {
		t.Fatal("changed candidate not closed")
	}
	s.factory = func(context.Context) (remote.Backend, error) {
		return &identityProbeBackend{fingerprint: "original"}, nil
	}
	if err := s.Pause(false); err != nil {
		t.Fatal(err)
	}
}

func TestRuntimeSSHIdentityResumeCannotEraseNewerBlockOrPause(t *testing.T) {
	for _, action := range []string{"identity-change", "pause"} {
		t.Run(action, func(t *testing.T) {
			s := newMetadataTestStore(t)
			s.remoteFailure(remote.ErrIdentityChanged)
			candidate := &identityProbeBackend{entered: make(chan struct{}), release: make(chan struct{})}
			s.factory = func(context.Context) (remote.Backend, error) { return candidate, nil }
			done := make(chan error, 1)
			go func() { done <- s.Pause(false) }()
			select {
			case <-candidate.entered:
			case <-time.After(time.Second):
				t.Fatal("resume probe did not start outside store lock")
			}
			if action == "identity-change" {
				s.remoteFailure(remote.ErrIdentityChanged)
			} else if err := s.Pause(true); err != nil {
				t.Fatal(err)
			}
			close(candidate.release)
			select {
			case err := <-done:
				if !errors.Is(err, ErrIdentity) {
					t.Fatalf("stale resume accepted: %v", err)
				}
			case <-time.After(time.Second):
				t.Fatal("resume deadlocked with failure/pause")
			}
			assertIdentityBlocked(t, s)
			if candidate.closed.Load() != 1 {
				t.Fatalf("discarded resume candidate leaked: %d", candidate.closed.Load())
			}
		})
	}
}

// keepBoth/keepRemote only record a decision and stay available while an
// identity block pauses replay; keepLocal would queue an upload and stays blocked.
func TestResolveRecordsLocalDecisionsWhileIdentityBlocked(t *testing.T) {
	s := newMetadataTestStore(t)
	s.runtimeIdentityBlocked = true
	s.blocked.Store(true)
	s.paused.Store(true)
	local := insertDispatchOperation(t, s, "upload", "local.png", "", "conflict", "")
	if err := s.Resolve(local, "keepLocal"); !errors.Is(err, ErrIdentity) {
		t.Fatalf("keepLocal while blocked: %v", err)
	}
	for _, choice := range []string{"keepBoth", "keepRemote"} {
		id := insertDispatchOperation(t, s, "upload", choice+".png", "", "conflict", "")
		if err := s.Resolve(id, choice); err != nil {
			t.Fatalf("%s while blocked: %v", choice, err)
		}
		var state string
		if err := s.db.QueryRow(`SELECT state FROM ops WHERE id=?`, id).Scan(&state); err != nil || state != "resolved" {
			t.Fatalf("%s state=%q %v", choice, state, err)
		}
	}
	var state string
	if err := s.db.QueryRow(`SELECT state FROM ops WHERE id=?`, local).Scan(&state); err != nil || state != "conflict" {
		t.Fatalf("rejected keepLocal changed state=%q %v", state, err)
	}
	if !s.blocked.Load() || !s.paused.Load() {
		t.Fatal("resolving a conflict cleared the identity block")
	}
}
