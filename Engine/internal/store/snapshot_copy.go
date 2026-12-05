package store

import (
	"errors"
	"io"
	"os"
)

func copySnapshot(source, destination string) (*os.File, error) {
	target, err := os.OpenFile(destination, os.O_CREATE|os.O_EXCL|os.O_RDWR, 0600)
	if err != nil {
		return nil, err
	}
	base, err := os.Open(source)
	if errors.Is(err, os.ErrNotExist) {
		return target, nil
	}
	if err == nil {
		_, err = io.CopyBuffer(target, base, make([]byte, 256<<10))
		base.Close()
	}
	if err != nil {
		target.Close()
		return nil, err
	}
	return target, nil
}
