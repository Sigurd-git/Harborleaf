package store

import (
	"sort"
	"sync"
	"time"
)

type stageSample struct {
	Count             uint64  `json:"count"`
	TotalMilliseconds float64 `json:"totalMilliseconds"`
	P95Milliseconds   float64 `json:"p95Milliseconds"`
	values            [64]time.Duration
	next              int
}

// Tuning is advisory and never changes queue state, dependency ordering or
// durability. The user's transfer mode remains the memory/concurrency budget.
type syncTuning struct {
	metricsMu     sync.Mutex
	limit         int
	healthy       int
	cooldown      time.Time
	stages        map[string]*stageSample
	latency       time.Duration
	throttleEpoch uint64
}

func (s *Store) syncLimit(now time.Time) int {
	maximum := s.opts.Transfers
	if maximum >= 4 {
		maximum = min(32, maximum*2)
	}
	if s.syncTuning.limit == 0 {
		s.syncTuning.limit = s.opts.Transfers
	}
	return min(maximum, s.syncTuning.limit)
}

func (s *Store) syncSucceeded(duration time.Duration) {
	s.mu.Lock()
	defer s.mu.Unlock()
	a := &s.syncTuning
	limit := s.syncLimit(time.Now())
	if time.Now().Before(a.cooldown) {
		return
	}
	if a.latency > 0 && duration > 3*a.latency && duration > 250*time.Millisecond {
		a.limit = max(1, limit-1)
		a.healthy = 0
		a.cooldown = time.Now().Add(time.Second)
	} else {
		a.healthy++
	}
	if a.latency == 0 {
		a.latency = duration
	} else {
		a.latency = (7*a.latency + duration) / 8
	}
	if a.healthy >= max(8, limit*2) {
		maximum := s.opts.Transfers
		if maximum >= 4 {
			maximum = min(32, maximum*2)
		}
		a.limit = min(maximum, limit+1)
		a.healthy = 0
	}
}

func (s *Store) syncBackoff(delay time.Duration) {
	if delay <= 0 {
		delay = time.Second
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.syncBackoffLocked(delay)
}

func (s *Store) syncBackoffLocked(delay time.Duration) {
	a := &s.syncTuning
	now := time.Now()
	if !now.Before(a.cooldown) {
		a.limit = max(1, s.syncLimit(now)/2)
	}
	a.healthy = 0
	if until := now.Add(delay); until.After(a.cooldown) {
		a.cooldown = until
	}
}

func (s *Store) recordSyncStage(stage string, started time.Time) {
	// Measurements do not compete with acknowledged foreground writes for the
	// namespace/SQLite mutex. Only this small, bounded sample window is shared.
	s.syncTuning.metricsMu.Lock()
	defer s.syncTuning.metricsMu.Unlock()
	if s.syncTuning.stages == nil {
		s.syncTuning.stages = map[string]*stageSample{}
	}
	sample := s.syncTuning.stages[stage]
	if sample == nil {
		sample = &stageSample{}
		s.syncTuning.stages[stage] = sample
	}
	duration := time.Since(started)
	sample.Count++
	sample.TotalMilliseconds += float64(duration) / float64(time.Millisecond)
	sample.values[sample.next%len(sample.values)] = duration
	sample.next = (sample.next + 1) % len(sample.values)
}

func (s *Store) syncMetricsLocked() map[string]stageSample {
	s.syncTuning.metricsMu.Lock()
	defer s.syncTuning.metricsMu.Unlock()
	result := map[string]stageSample{}
	for name, sample := range s.syncTuning.stages {
		copy := *sample
		values := append([]time.Duration(nil), sample.values[:min(int(sample.Count), len(sample.values))]...)
		sort.Slice(values, func(i, j int) bool { return values[i] < values[j] })
		if len(values) > 0 {
			copy.P95Milliseconds = float64(values[(len(values)*95+99)/100-1]) / float64(time.Millisecond)
		}
		result[name] = copy
	}
	return result
}
