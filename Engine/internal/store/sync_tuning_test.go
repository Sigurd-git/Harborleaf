package store

import (
	"testing"
	"time"
)

func TestSyncTuningBoundedGrowthBackoffAndRecovery(t *testing.T) {
	s := &Store{opts: Options{Transfers: 8}}
	if value := s.syncLimit(time.Now()); value != 8 {
		t.Fatal(value)
	}
	for i := 0; i < 4096; i++ {
		s.syncSucceeded(10 * time.Millisecond)
	}
	if value := s.syncLimit(time.Now()); value != 16 {
		t.Fatalf("unbounded or no growth: %d", value)
	}
	s.syncBackoff(time.Second)
	if value := s.syncLimit(time.Now()); value != 8 {
		t.Fatalf("backoff: %d", value)
	}
	for i := 0; i < 32; i++ {
		s.syncBackoff(time.Second)
		s.syncSucceeded(time.Millisecond)
	}
	if value := s.syncLimit(time.Now()); value != 8 {
		t.Fatalf("inflight failures multiplied backoff: %d", value)
	}
	s.syncTuning.cooldown = time.Time{}
	for i := 0; i < 16; i++ {
		s.syncSucceeded(10 * time.Millisecond)
	}
	if value := s.syncLimit(time.Now()); value != 9 {
		t.Fatalf("recovery: %d", value)
	}
	low := &Store{opts: Options{Transfers: 2}}
	for i := 0; i < 100; i++ {
		low.syncSucceeded(time.Millisecond)
	}
	if value := low.syncLimit(time.Now()); value != 2 {
		t.Fatal("low-memory budget exceeded", value)
	}
}

func TestSyncStageMetricsBoundedRecentWindow(t *testing.T) {
	s := &Store{}
	for i := 0; i < 1024; i++ {
		s.recordSyncStage("preflight", time.Now().Add(-time.Millisecond))
	}
	s.mu.Lock()
	metrics := s.syncMetricsLocked()
	s.mu.Unlock()
	if metrics["preflight"].Count != 1024 || metrics["preflight"].P95Milliseconds < 1 || len(s.syncTuning.stages) != 1 {
		t.Fatal(metrics)
	}
}
