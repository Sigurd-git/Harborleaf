//go:build darwin || linux

package attachmentarchive

import (
	"errors"
	"os"
	"syscall"
)

func lockWeChatBinding(file *os.File) error {
	err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
	if errors.Is(err, syscall.EWOULDBLOCK) {
		return errWeChatBusy
	}
	if err != nil {
		return errors.Join(errWeChatBinding, err)
	}
	return nil
}
