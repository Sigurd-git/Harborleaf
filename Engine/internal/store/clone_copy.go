//go:build linux || windows

package store

import (
	"errors"
	"os"
)

func baseSnapshot(source, destination string) (*os.File, error) {
	if err := os.Remove(destination); err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	return copySnapshot(source, destination)
}
