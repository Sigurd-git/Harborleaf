//go:build !plan9

package sftp

import (
	"context"
	"sync"
)

// watchInitialization closes only resources owned by an in-progress constructor.
// Stopping is repeatable, joins an already-running callback, and detaches the
// successful connection from its caller's context. It never returns early from
// a still-running constructor goroutine.
func watchInitialization(ctx context.Context, closeOwned func()) func() {
	done := make(chan struct{})
	stop := context.AfterFunc(ctx, func() {
		defer close(done)
		closeOwned()
	})
	var once sync.Once
	return func() {
		once.Do(func() {
			if !stop() {
				<-done
			}
		})
	}
}
