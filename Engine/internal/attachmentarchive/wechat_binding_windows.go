package attachmentarchive

import (
	"errors"
	"os"

	"golang.org/x/sys/windows"
)

func lockWeChatBinding(file *os.File) error {
	var lock windows.Overlapped
	err := windows.LockFileEx(windows.Handle(file.Fd()), windows.LOCKFILE_EXCLUSIVE_LOCK|windows.LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &lock)
	if errors.Is(err, windows.ERROR_LOCK_VIOLATION) {
		return errWeChatBusy
	}
	if err != nil {
		return errors.Join(errWeChatBinding, err)
	}
	return nil
}
