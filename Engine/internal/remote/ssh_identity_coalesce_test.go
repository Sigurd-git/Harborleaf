package remote

import (
	"context"
	"errors"
	"sync/atomic"
	"testing"
	"testing/synctest"

	"github.com/rclone/rclone/fs"
)

func TestSSHIdentitySharesOnlyOverlappingProbes(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		baseline := map[string]string{"hostname": "127.0.0.1", "user": "fixture", "port": "22"}
		guard := &sshIdentityGuard{expected: baseline}
		var calls atomic.Int64
		release := make(chan struct{})
		resolve := func(context.Context, fs.SpaceSepList) (map[string]string, error) {
			calls.Add(1)
			<-release
			return baseline, nil
		}
		results := make(chan error, 16)
		for range 16 {
			go func() { results <- guard.checkWithResolver(context.Background(), resolve) }()
		}
		synctest.Wait()
		if calls.Load() != 1 {
			t.Fatalf("overlapping checks started %d probes, want one", calls.Load())
		}
		close(release)
		synctest.Wait()
		for range 16 {
			if err := <-results; err != nil {
				t.Fatal(err)
			}
		}
		// No completed result may hide a subsequent configuration change.
		err := guard.checkWithResolver(context.Background(), func(context.Context, fs.SpaceSepList) (map[string]string, error) {
			calls.Add(1)
			return map[string]string{"hostname": "127.0.0.2", "user": "fixture", "port": "22"}, nil
		})
		if !errors.Is(err, ErrIdentityChanged) || calls.Load() != 2 {
			t.Fatalf("fresh changed target: error=%v probes=%d", err, calls.Load())
		}
		if err := guard.checkWithResolver(context.Background(), resolve); !errors.Is(err, ErrIdentityChanged) || calls.Load() != 2 {
			t.Fatalf("changed backend resumed or probed again: error=%v probes=%d", err, calls.Load())
		}
	})
}

func TestSSHIdentityCanceledWaiterDoesNotCancelAnotherMutation(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		baseline := map[string]string{"hostname": "127.0.0.1", "user": "fixture", "port": "22"}
		guard := &sshIdentityGuard{expected: baseline}
		release := make(chan struct{})
		var calls atomic.Int64
		resolve := func(context.Context, fs.SpaceSepList) (map[string]string, error) {
			calls.Add(1)
			<-release
			return baseline, nil
		}
		first := make(chan error, 1)
		go func() { first <- guard.checkWithResolver(context.Background(), resolve) }()
		synctest.Wait()
		ctx, cancel := context.WithCancel(context.Background())
		second := make(chan error, 1)
		go func() { second <- guard.checkWithResolver(ctx, resolve) }()
		synctest.Wait()
		cancel()
		synctest.Wait()
		if err := <-second; !errors.Is(err, context.Canceled) || calls.Load() != 1 {
			t.Fatalf("canceled waiter: error=%v probes=%d", err, calls.Load())
		}
		close(release)
		synctest.Wait()
		if err := <-first; err != nil || guard.changed.Load() {
			t.Fatalf("healthy mutation affected by other waiter: error=%v", err)
		}
		if err := guard.checkWithResolver(ctx, resolve); !errors.Is(err, context.Canceled) || calls.Load() != 1 {
			t.Fatalf("pre-canceled caller started a probe: error=%v probes=%d", err, calls.Load())
		}
	})
}
