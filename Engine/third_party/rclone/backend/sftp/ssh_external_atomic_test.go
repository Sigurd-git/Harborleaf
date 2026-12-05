//go:build !plan9

package sftp

import (
	"errors"
	"os"
	"os/exec"
	"runtime"
	"sync"
	"testing"
	"time"

	"github.com/rclone/rclone/fs"
)

// A test-binary child avoids platform-specific shell commands. Only the owned
// helper process is terminated in the cancellation case.
func TestSSHExternalAtomicExitHelper(t *testing.T) {
	switch os.Getenv("RCLONE_TEST_ATOMIC_EXIT") {
	case "success":
		os.Exit(0)
	case "failure":
		os.Exit(7)
	case "cancel":
		time.Sleep(time.Minute)
	}
}

func TestSSHExternalAtomicExitPublication(t *testing.T) {
	for _, mode := range []string{"success", "failure", "cancel"} {
		t.Run(mode, func(t *testing.T) {
			f := &Fs{opt: Options{SSH: fs.SpaceSepList{os.Args[0], "-test.run=^TestSSHExternalAtomicExitHelper$"}}}
			session := f.newSSHSessionExternal()
			defer session.Close()
			session.cmd.Env = append(os.Environ(), "RCLONE_TEST_ATOMIC_EXIT="+mode, "GORACE=atexit_sleep_ms=0")
			if session.exited() {
				t.Fatal("unstarted process reported exited")
			}
			if err := session.Start("owned-helper"); err != nil {
				t.Fatal(err)
			}
			stopReaders := make(chan struct{})
			var readers sync.WaitGroup
			for i := 0; i < 8; i++ {
				readers.Add(1)
				go func() {
					defer readers.Done()
					for {
						select {
						case <-stopReaders:
							return
						default:
							_ = session.exited()
							runtime.Gosched()
						}
					}
				}()
			}
			waited := make(chan error, 1)
			go func() { waited <- session.Wait() }()
			if mode == "cancel" {
				_ = session.Close()
			}
			var err error
			select {
			case err = <-waited:
			case <-time.After(3 * time.Second):
				_ = session.Close()
				err = <-waited
				t.Error("owned helper did not exit promptly")
			}
			close(stopReaders)
			readers.Wait()
			if !session.exited() {
				t.Fatal("Wait completion was not published")
			}
			if mode == "success" && err != nil {
				t.Fatal(err)
			}
			if mode == "failure" {
				var exit *exec.ExitError
				if !errors.As(err, &exit) || exit.ExitCode() != 7 {
					t.Fatalf("exit status changed: %v", err)
				}
			}
			if mode == "cancel" && err == nil {
				t.Fatal("killed helper reported success")
			}
			if again := session.Wait(); again != err {
				t.Fatal("Wait did not preserve its result")
			}
		})
	}
}
