package store

import (
	"fmt"
	"testing"
	"time"
)

func admissionTestUpload(t *testing.T, s *Store, name string) *Operation {
	t.Helper()
	o := backgroundTestUpload(t, s, name, "acknowledged "+name)
	s.mu.Lock()
	_, err := s.db.Exec(`UPDATE ops SET state='queued',available=0 WHERE id=?`, o.ID)
	s.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	return o
}

// Deterministic times exercise both thresholds without a five-second sleep or
// depending on the host's SQLite/fsync latency during performance experiments.
func TestUploadAdmissionContinuousForegroundIsBounded(t *testing.T) {
	s := &Store{}
	start := time.Now()
	if s.yieldNewUploads(start) {
		t.Fatal("a store with no foreground commit deferred uploads")
	}
	s.noteForegroundCommit(start)
	if !s.yieldNewUploads(start.Add(foregroundQuietPeriod - time.Nanosecond)) {
		t.Fatal("recent foreground commit did not defer new uploads")
	}
	if s.yieldNewUploads(start.Add(foregroundQuietPeriod)) {
		t.Fatal("quiet period did not release admission")
	}
	for elapsed := time.Duration(0); elapsed <= 2*uploadFairnessPeriod; elapsed += 25 * time.Millisecond {
		now := start.Add(elapsed)
		s.noteForegroundCommit(now)
		if elapsed < uploadFairnessPeriod && !s.yieldNewUploads(now) {
			t.Fatalf("continuous activity released before its fairness deadline: %s", elapsed)
		}
		if elapsed >= uploadFairnessPeriod && s.yieldNewUploads(now) {
			t.Fatalf("continuous activity starved an upload after %s", elapsed)
		}
	}
	// A durably dispatched batch receives a fresh bounded turn for foreground
	// work; merely asking whether admission is open did not advance that turn.
	now := start.Add(2 * uploadFairnessPeriod)
	s.uploadAdmission.lastDispatch = now
	if !s.yieldNewUploads(now) {
		t.Fatal("dispatch did not give active foreground work its next turn")
	}
	s.noteForegroundCommit(now.Add(time.Second))
	if s.uploadAdmission.busySince != now.Add(time.Second) {
		t.Fatal("a new burst after a quiet interval kept an old fairness deadline")
	}
}

func TestUploadAdmissionFiltersBeforeLimitAndKeepsExistingWorkers(t *testing.T) {
	s, b := newDispatchTestStore(t, 3)
	s.mu.Lock()
	existing := insertDispatchOperation(t, s, "delete", "already-running", "", "queued", "[]")
	s.mu.Unlock()
	s.dispatchWithAdmission(true)
	dispatchEntered(t, b, 1)
	s.mu.Lock()
	for i := 0; i < 257; i++ {
		insertDispatchOperation(t, s, "upload", fmt.Sprintf("deferred-%03d", i), "", "queued", "[]")
	}
	blocked := insertDispatchOperation(t, s, "mkdir", "blocked", "", "conflict", "[]")
	insertDispatchOperation(t, s, "delete", "blocked/child", "", "queued", encode([]string{blocked}))
	verify := insertDispatchOperation(t, s, "upload", "verify-recovery", "", "verify", "[]")
	other := insertDispatchOperation(t, s, "delete", "metadata-recovery", "", "queued", "[]")
	s.noteForegroundCommit(time.Now())
	s.mu.Unlock()
	s.dispatchWithAdmission(true)
	paths := dispatchEntered(t, b, 2)
	s.mu.Lock()
	defer s.mu.Unlock()
	var deferred int
	if err := s.db.QueryRow(`SELECT count(*) FROM ops WHERE path LIKE 'deferred-%' AND state='queued' AND tries=0`).Scan(&deferred); err != nil {
		t.Fatal(err)
	}
	if deferred != 257 || len(s.active) != 3 || !s.active[existing] || !s.active[verify] || !s.active[other] || !paths["verify-recovery"] || !paths["metadata-recovery"] {
		t.Fatalf("admission hid recovery, altered existing work or admitted uploads: deferred=%d active=%v paths=%v", deferred, s.active, paths)
	}
	if !s.uploadAdmission.lastDispatch.IsZero() {
		t.Fatal("verification/metadata work consumed new-upload fairness")
	}
}

func TestUploadAdmissionFairnessAdvancesOnlyAfterDurableDispatch(t *testing.T) {
	for _, outcome := range []string{"empty", "no-slot", "dependency", "overlap", "failed-commit", "success"} {
		t.Run(outcome, func(t *testing.T) {
			s, b := newDispatchTestStore(t, 1)
			if outcome != "empty" {
				admissionTestUpload(t, s, "candidate")
			}
			s.mu.Lock()
			now := time.Now()
			anchor := now.Add(-2 * uploadFairnessPeriod)
			s.uploadAdmission = uploadAdmission{lastForeground: now, busySince: now.Add(-uploadFairnessPeriod), lastDispatch: anchor}
			switch outcome {
			case "no-slot":
				s.opts.Transfers = 0
			case "dependency":
				parent := insertDispatchOperation(t, s, "mkdir", "parent", "", "conflict", "[]")
				if _, err := s.db.Exec(`UPDATE ops SET depends=? WHERE kind='upload'`, encode([]string{parent})); err != nil {
					s.mu.Unlock()
					t.Fatal(err)
				}
			case "overlap":
				id := insertDispatchOperation(t, s, "delete", "candidate/child", "", "uploading", "[]")
				s.active[id] = true
				s.opts.Transfers = 2
			}
			s.mu.Unlock()
			if outcome == "failed-commit" {
				backgroundTestCommitHook(t, s, func() int { return 1 })
				defer backgroundTestCommitHook(t, s, nil)
			}
			s.dispatchWithAdmission(true)
			if outcome == "success" {
				if paths := dispatchEntered(t, b, 1); !paths["candidate"] {
					t.Fatalf("fairness batch did not dispatch candidate: %v", paths)
				}
			}
			s.mu.Lock()
			dispatched := s.uploadAdmission.lastDispatch
			if outcome == "success" {
				s.noteForegroundCommit(dispatched)
				if !dispatched.After(anchor) || !s.yieldNewUploads(dispatched) {
					t.Errorf("successful batch did not advance fairness: before=%v after=%v", anchor, dispatched)
				}
			} else if dispatched != anchor {
				t.Errorf("%s advanced fairness without a durably selected upload", outcome)
			}
			s.mu.Unlock()
			if outcome != "success" {
				select {
				case p := <-b.entered:
					t.Fatalf("unexpected remote work for %s: %q", outcome, p)
				default:
				}
			}
		})
	}
}

func TestUploadAdmissionRetryAndSyncBypassExpires(t *testing.T) {
	for _, action := range []string{"retry", "sync"} {
		t.Run(action, func(t *testing.T) {
			s, b := newDispatchTestStore(t, 1)
			admissionTestUpload(t, s, "explicit")
			s.mu.Lock()
			s.noteForegroundCommit(time.Now())
			s.mu.Unlock()
			s.dispatchWithAdmission(true)
			s.mu.Lock()
			if len(s.active) != 0 {
				s.mu.Unlock()
				t.Fatal("upload did not initially yield to foreground work")
			}
			s.mu.Unlock()
			var err error
			before := time.Now()
			if action == "sync" {
				// Sync's admission request also works offline, without a probe.
				s.online.Store(false)
				err = s.Sync("explicit")
				s.online.Store(true)
			} else {
				err = s.Retry()
			}
			if err != nil {
				t.Fatal(err)
			}
			s.mu.Lock()
			expires := s.uploadAdmission.bypassUntil
			s.noteForegroundCommit(time.Now())
			yieldsNow := s.yieldNewUploads(time.Now())
			s.noteForegroundCommit(expires)
			yieldsAfterExpiry := s.yieldNewUploads(expires)
			if expires.Before(before.Add(uploadRetryBypass)) || expires.After(time.Now().Add(uploadRetryBypass)) || yieldsNow || !yieldsAfterExpiry {
				s.mu.Unlock()
				t.Fatalf("unbounded/missing bypass: expires=%v yields=%v after-expiry=%v", expires, yieldsNow, yieldsAfterExpiry)
			}
			// Restore real time for the actual admitted batch below.
			s.uploadAdmission.lastForeground = time.Now()
			s.mu.Unlock()
			s.dispatchWithAdmission(true)
			if paths := dispatchEntered(t, b, 1); !paths["explicit"] {
				t.Fatalf("explicit %s did not bypass admission: %v", action, paths)
			}
		})
	}
}

func TestUploadAdmissionFailedRetryDoesNotGrantBypass(t *testing.T) {
	s := newMetadataTestStore(t)
	admissionTestUpload(t, s, "queued")
	backgroundTestCommitHook(t, s, func() int { return 1 })
	defer backgroundTestCommitHook(t, s, nil)
	if err := s.Retry(); err == nil {
		t.Fatal("injected retry commit failure succeeded")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.uploadAdmission.bypassUntil.IsZero() {
		t.Fatal("failed retry granted upload bypass")
	}
}

func TestUploadAdmissionDefaultSwitch(t *testing.T) {
	s, b := newDispatchTestStore(t, 1)
	admissionTestUpload(t, s, "default")
	s.mu.Lock()
	s.noteForegroundCommit(time.Now())
	s.mu.Unlock()
	s.dispatch()
	if foregroundUploadYieldEnabled {
		s.mu.Lock()
		defer s.mu.Unlock()
		if len(s.active) != 0 || !s.uploadAdmission.lastDispatch.IsZero() {
			t.Fatal("enabled admission did not defer uploads in the production dispatcher")
		}
		return
	}
	if paths := dispatchEntered(t, b, 1); !paths["default"] {
		t.Fatalf("disabled admission changed the default dispatcher: %v", paths)
	}
}

func TestForegroundAdmissionRecordsOnlySuccessfulMutationCommits(t *testing.T) {
	for _, mutation := range []string{"create", "mkdir", "delete", "rename", "write", "truncate", "mtime"} {
		t.Run(mutation, func(t *testing.T) {
			s := newMetadataTestStore(t)
			o := backgroundTestUpload(t, s, "original", "local bytes")
			apply := func() error {
				switch mutation {
				case "create":
					f, err := s.Create("new")
					if err == nil {
						err = f.Close()
					}
					return err
				case "mkdir":
					return s.MkdirAll("directory", 0700)
				case "delete":
					return s.Remove("original")
				case "rename":
					return s.Rename("original", "renamed")
				case "write":
					_, err := s.writeAt(o.Node, []byte("edit"), 0)
					return err
				case "truncate":
					return s.truncate(o.Node, 2)
				default:
					return s.Chtimes("original", time.Time{}, time.Now())
				}
			}
			s.mu.Lock()
			previous := time.Now().Add(-time.Minute)
			s.uploadAdmission.lastForeground = previous
			s.mu.Unlock()
			backgroundTestCommitHook(t, s, func() int { return 1 })
			if err := apply(); err == nil {
				backgroundTestCommitHook(t, s, nil)
				t.Fatal("injected foreground commit failure succeeded")
			}
			backgroundTestCommitHook(t, s, nil)
			s.mu.Lock()
			failedTime := s.uploadAdmission.lastForeground
			s.mu.Unlock()
			if failedTime != previous {
				t.Fatal("failed foreground commit changed the admission clock")
			}
			before := time.Now()
			if err := apply(); err != nil {
				t.Fatal(err)
			}
			s.mu.Lock()
			committedTime := s.uploadAdmission.lastForeground
			s.mu.Unlock()
			if committedTime.Before(before) {
				t.Fatal("successful foreground FULL commit did not record activity")
			}
		})
	}
}

func TestForegroundAdmissionIgnoresBackgroundReadsAndNoops(t *testing.T) {
	s := newMetadataTestStore(t)
	o := backgroundTestUpload(t, s, "cached", "local bytes")
	s.mu.Lock()
	previous := s.uploadAdmission.lastForeground
	s.mu.Unlock()
	if err := s.prepareSnapshot(o); err != nil {
		t.Fatal(err)
	}
	if err := s.finishUpload(o, o.Base); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Stat("cached"); err != nil {
		t.Fatal(err)
	}
	if _, err := s.ReadDir(""); err != nil {
		t.Fatal(err)
	}
	if _, err := s.readAt(o.Node, make([]byte, 3), 0); err != nil {
		t.Fatal(err)
	}
	if _, err := s.writeAt(o.Node, nil, 0); err != nil {
		t.Fatal(err)
	}
	if err := s.truncate(o.Node, o.Size); err != nil {
		t.Fatal(err)
	}
	if err := s.Rename("cached", "cached"); err != nil {
		t.Fatal(err)
	}
	if err := s.MkdirAll("", 0700); err != nil {
		t.Fatal(err)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.uploadAdmission.lastForeground != previous {
		t.Fatal("background commits, reads or no-op edits recorded foreground activity")
	}
}
