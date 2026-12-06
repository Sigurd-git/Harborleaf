// A user-space NFSv3 client for the isolated pause contract fixture.
package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"strconv"

	"github.com/willscott/go-nfs-client/nfs"
	"github.com/willscott/go-nfs-client/nfs/rpc"
)

type result struct {
	Accepted bool   `json:"accepted"`
	Bytes    int    `json:"bytes"`
	NFSCode  uint32 `json:"nfsCode,omitempty"`
	Error    string `json:"error,omitempty"`
}

func report(n int, err error) result {
	out := result{Accepted: err == nil, Bytes: n}
	if err != nil {
		out.Error = err.Error()
		var remote *nfs.Error
		if errors.As(err, &remote) {
			out.NFSCode = remote.ErrorNum
		} else if errors.Is(err, os.ErrPermission) {
			out.NFSCode = nfs.NFS3ErrPerm
		}
	}
	return out
}

func read(volume *nfs.Target, path string) (string, error) {
	file, err := volume.Open(path)
	if err != nil {
		return "", err
	}
	data, err := io.ReadAll(io.LimitReader(file, 1024))
	return string(data), err
}

func write(volume *nfs.Target, path, text string) result {
	// Open performs LOOKUP only. Write sends an NFS WRITE with FILE_SYNC
	// to that existing handle, with neither CREATE nor rename as a fallback.
	file, err := volume.Open(path)
	if err != nil {
		return report(0, fmt.Errorf("look up existing file: %v", err))
	}
	n, err := file.Write([]byte(text))
	if err == nil {
		err = file.Close()
	}
	return report(n, err)
}

func run(port int) error {
	client, err := nfs.DialServiceAtPort("127.0.0.1", port)
	if err != nil {
		return err
	}
	defer client.Close()
	mount := nfs.Mount{Client: client}
	volume, err := mount.Mount("/", rpc.NewAuthUnix("harborleaf-pause-test", uint32(os.Getuid()), uint32(os.Getgid())).Auth())
	if err != nil {
		return err
	}

	before, err := read(volume, "cached.txt")
	if err != nil {
		return err
	}
	saved := write(volume, "cached.txt", "edit-v2\n")
	_, createErr := volume.Create("new.txt", 0600)
	created := report(0, createErr)
	var newWrite *result
	if createErr == nil {
		written := write(volume, "new.txt", "new-v1\n")
		newWrite = &written
	}
	after, err := read(volume, "cached.txt")
	if err != nil {
		return err
	}
	newText, err := read(volume, "new.txt")
	if err != nil && !os.IsNotExist(err) {
		return err
	}
	return json.NewEncoder(os.Stdout).Encode(map[string]any{
		"before": before, "after": after, "inPlace": saved, "create": created, "newWrite": newWrite,
		"newFileExists": err == nil, "newFileText": newText,
	})
}

func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, "usage: nfs-probe LOOPBACK_PORT")
		os.Exit(2)
	}
	port, err := strconv.Atoi(os.Args[1])
	if err != nil || port < 1024 || port > 65535 {
		fmt.Fprintln(os.Stderr, "invalid fixture port")
		os.Exit(2)
	}
	if err = run(port); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
