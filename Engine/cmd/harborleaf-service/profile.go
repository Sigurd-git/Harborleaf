// A private profile lets a standalone client use the same engine as the macOS app.
package main

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	"github.com/rclone/rclone/fs/config/obscure"
	"golang.org/x/term"
)

type profile struct {
	VolumeID    string        `json:"volumeID"`
	Token       string        `json:"token"`
	NFSPort     int           `json:"nfsPort"`
	ControlPort int           `json:"controlPort"`
	ReadOnly    bool          `json:"readOnly"`
	Remote      remote.Config `json:"remote"`
}

const usage = "usage: harborleaf init [options] PROFILE ENDPOINT | {serve,status,pause,resume} PROFILE | {pin,unpin,sync} PROFILE RELATIVE_PATH"

func profileCommand(args []string) error {
	if args[0] == "help" {
		fmt.Fprintln(os.Stdout, usage)
		return nil
	}
	if args[0] == "init" {
		return initProfile(args[1:])
	}
	argCount := 2
	switch args[0] {
	case "serve", "status", "pause", "resume":
	case "pin", "unpin", "sync":
		argCount = 3
	default:
		return errors.New(usage)
	}
	if len(args) != argCount {
		return errors.New(usage)
	}
	f, err := os.Open(args[1])
	if err != nil {
		return err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0 {
		return errors.New("profile must be a private regular file (chmod 600)")
	}
	var p profile
	dec := json.NewDecoder(io.LimitReader(f, 1<<20))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&p); err != nil {
		return errors.New("invalid profile JSON")
	}
	id, err := hex.DecodeString(p.VolumeID)
	if err != nil || len(id) != 16 || len(p.Token) < 32 || p.NFSPort < 1 || p.NFSPort > 65535 || p.ControlPort < 1 || p.ControlPort > 65535 || p.NFSPort == p.ControlPort {
		return errors.New("invalid volume ID, token or ports in profile")
	}
	if args[0] != "serve" {
		return p.control(args)
	}
	dataHome := os.Getenv("XDG_DATA_HOME")
	if dataHome == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			return err
		}
		dataHome = filepath.Join(home, ".local", "share")
	}
	if !filepath.IsAbs(dataHome) {
		return errors.New("XDG_DATA_HOME must be an absolute path")
	}
	// A changed address, account, root or transport must pause replay to the new target.
	// Password rotation alone preserves the original identity.
	identityRemote := p.Remote
	identityRemote.Options = make(map[string]string)
	for k, v := range p.Remote.Options {
		if k != "pass" && k != "key_file_pass" {
			identityRemote.Options[k] = v
		}
	}
	identity, _ := json.Marshal(struct {
		Remote   remote.Config
		ReadOnly bool
	}{identityRemote, p.ReadOnly})
	c := configuration{Version: 2, VolumeID: p.VolumeID, Token: p.Token, ReadOnly: p.ReadOnly, Remote: p.Remote,
		StorePath: filepath.Join(dataHome, "harborleaf", p.VolumeID), Identity: fmt.Sprintf("%x", sha256.Sum256(identity)),
		CacheBytes: 8 << 30, DirectoryTTLSeconds: 60, Transfers: 4}
	input, err := json.Marshal(c)
	if err != nil {
		return err
	}
	return runEngine(bytes.NewReader(input), flag.NewFlagSet("serve", flag.ContinueOnError), []string{
		"--nfs-port", strconv.Itoa(p.NFSPort), "--control-port", strconv.Itoa(p.ControlPort)})
}

func initProfile(args []string) error {
	flags := flag.NewFlagSet("init", flag.ContinueOnError)
	kind := flags.String("type", "webdav", "webdav, ftp, ftps (explicit TLS), or sftp")
	user := flags.String("user", "", "remote username")
	port := flags.String("port", "", "FTP/SFTP server port")
	root := flags.String("root", "", "remote directory")
	password := flags.Bool("password", false, "prompt on a terminal for the remote password")
	readonly := flags.Bool("read-only", false, "read-only volume")
	nfs := flags.Int("nfs-port", 21349, "local NFS port")
	ctrl := flags.Int("control-port", 21350, "local control port")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 2 || *nfs == *ctrl || *nfs < 1 || *ctrl < 1 || *nfs > 65535 || *ctrl > 65535 {
		return errors.New(usage)
	}
	dest, endpoint := flags.Arg(0), flags.Arg(1)
	opts := map[string]string{"user": *user}
	proto := *kind
	switch proto {
	case "webdav":
		address, err := url.Parse(endpoint)
		if err != nil || address.Host == "" || address.User != nil || address.RawQuery != "" || address.Fragment != "" || (address.Scheme != "https" && address.Scheme != "http") || *port != "" {
			return errors.New("supply an http(s) WebDAV URL without embedded credentials, query or fragment")
		}
		opts["url"] = endpoint
	case "ftp", "ftps", "sftp":
		if endpoint == "" || strings.ContainsAny(endpoint, "/@ \t\n") {
			return errors.New("supply a hostname and use --port for the port")
		}
		opts["host"] = endpoint
		if *port != "" {
			n, err := strconv.Atoi(*port)
			if err != nil || n < 1 || n > 65535 {
				return errors.New("invalid remote port")
			}
			opts["port"] = *port
		}
		if proto == "ftps" {
			proto = "ftp"
			opts["explicit_tls"] = "true"
		}
	default:
		return errors.New("unknown remote type")
	}
	if *password {
		fmt.Fprint(os.Stderr, "Remote password: ")
		data, err := term.ReadPassword(int(os.Stdin.Fd()))
		fmt.Fprintln(os.Stderr)
		if err != nil {
			return errors.New("a terminal is required for the password prompt")
		}
		opts["pass"], err = obscure.Obscure(string(data))
		clear(data)
		if err != nil {
			return err
		}
	}
	var id [16]byte
	var token [32]byte
	rand.Read(id[:])
	rand.Read(token[:])
	p := profile{VolumeID: hex.EncodeToString(id[:]), Token: hex.EncodeToString(token[:]), NFSPort: *nfs, ControlPort: *ctrl, ReadOnly: *readonly,
		Remote: remote.Config{Name: "harborleaf", Kind: proto, Root: *root, Options: opts}}
	tmp, err := os.CreateTemp(filepath.Dir(dest), ".harborleaf-profile-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	enc := json.NewEncoder(tmp)
	enc.SetIndent("", "  ")
	err = enc.Encode(p)
	if err == nil {
		err = tmp.Sync()
	}
	closeErr := tmp.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Link(tmp.Name(), dest)
}

func (p profile) control(args []string) error {
	method, path := http.MethodGet, "status"
	var body io.Reader
	if args[0] != "status" {
		method, path = http.MethodPost, "action"
		a := action{Action: args[0]}
		if len(args) == 3 {
			a.Path = args[2]
		}
		data, _ := json.Marshal(a)
		body = bytes.NewReader(data)
	}
	req, err := http.NewRequest(method, fmt.Sprintf("http://127.0.0.1:%d/v1/%s", p.ControlPort, path), body)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+p.Token)
	req.Header.Set("Content-Type", "application/json")
	client := http.Client{Transport: &http.Transport{}, Timeout: 30 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	res, err := client.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return fmt.Errorf("control request failed: %s", res.Status)
	}
	_, err = io.Copy(os.Stdout, res.Body)
	return err
}
