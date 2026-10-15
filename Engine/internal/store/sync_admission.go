package store

import "time"

const (
	// Limit admission only; existing workers and their durability are unchanged.
	foregroundUploadYieldEnabled = true

	foregroundQuietPeriod = 50 * time.Millisecond
	uploadFairnessPeriod  = 5 * time.Second
	uploadRetryBypass     = time.Second
)

// All admission state is protected by Store.mu. These times are advisory and
// deliberately not persisted: they never change the durability of local edits.
type uploadAdmission struct {
	lastForeground time.Time
	busySince      time.Time
	lastDispatch   time.Time
	bypassUntil    time.Time
}

// Call only after a successful foreground content/namespace commit, while mu
// is still held. Reads, failed writes and background commits do not count.
func (s *Store) noteForegroundCommit(now time.Time) {
	a := &s.uploadAdmission
	if a.lastForeground.IsZero() || now.Sub(a.lastForeground) >= foregroundQuietPeriod {
		a.busySince = now
	}
	a.lastForeground = now
}

func (s *Store) yieldNewUploads(now time.Time) bool {
	a := &s.uploadAdmission
	if now.Before(a.bypassUntil) || a.lastForeground.IsZero() || now.Sub(a.lastForeground) >= foregroundQuietPeriod {
		return false
	}
	fairnessStart := a.busySince
	if a.lastDispatch.After(fairnessStart) {
		fairnessStart = a.lastDispatch
	}
	return now.Sub(fairnessStart) < uploadFairnessPeriod
}
