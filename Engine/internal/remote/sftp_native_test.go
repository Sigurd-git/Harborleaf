package remote

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	sftpprotocol "github.com/pkg/sftp"
	"github.com/rclone/rclone/fs/config/obscure"
	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
)

// Exercise New + the actual fixed-version rclone backend across authenticated
// SSH, rather than replacing Features().Move with a local filesystem stub.
func nativeSFTPFixture(t *testing.T) (Config, string) {
	config, root, _ := nativeSFTPFixtureWithCounters(t)
	return config, root
}

type sftpFixtureCounters struct {
	auth, sessions, activeTransports, activeSessions atomic.Int64
	dropConnections                                  func()
	dropSessions                                     func()
	initializationStalled                            chan struct{}
	stallOnce                                        sync.Once
	readStalled                                      chan struct{}
	readStallOnce                                    sync.Once
}

func nativeSFTPFixtureWithCounters(t *testing.T, authorized ...ssh.PublicKey) (Config, string, *sftpFixtureCounters) {
	return nativeSFTPFixtureAtStage(t, "", authorized...)
}

func nativeSFTPFixtureAtStage(t *testing.T, stage string, authorized ...ssh.PublicKey) (Config, string, *sftpFixtureCounters) {
	t.Helper()
	counters := &sftpFixtureCounters{initializationStalled: make(chan struct{}), readStalled: make(chan struct{})}
	root := t.TempDir()
	_, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(private)
	if err != nil {
		t.Fatal(err)
	}
	settings := &ssh.ServerConfig{PasswordCallback: func(_ ssh.ConnMetadata, password []byte) (*ssh.Permissions, error) {
		if string(password) != "fixture-only" {
			return nil, errors.New("authentication rejected")
		}
		counters.auth.Add(1)
		return nil, nil
	}}
	settings.AddHostKey(signer)
	if len(authorized) > 0 {
		settings.PublicKeyCallback = func(_ ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
			for _, trusted := range authorized {
				if bytes.Equal(trusted.Marshal(), key.Marshal()) {
					counters.auth.Add(1)
					return nil, nil
				}
			}
			return nil, errors.New("authentication rejected")
		}
	}
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	var connections sync.Map
	var activeChannels sync.Map
	counters.dropConnections = func() { connections.Range(func(key, _ any) bool { _ = key.(net.Conn).Close(); return true }) }
	counters.dropSessions = func() { activeChannels.Range(func(key, _ any) bool { _ = key.(ssh.Channel).Close(); return true }) }
	var workers sync.WaitGroup
	workers.Go(func() {
		for {
			connection, err := listener.Accept()
			if err != nil {
				return
			}
			connections.Store(connection, true)
			counters.activeTransports.Add(1)
			workers.Go(func() {
				defer counters.activeTransports.Add(-1)
				defer connections.Delete(connection)
				defer connection.Close()
				server, channels, requests, err := ssh.NewServerConn(connection, settings)
				if err != nil {
					return
				}
				defer server.Close()
				go ssh.DiscardRequests(requests)
				for incoming := range channels {
					if incoming.ChannelType() != "session" {
						_ = incoming.Reject(ssh.UnknownChannelType, "session required")
						continue
					}
					channel, requests, err := incoming.Accept()
					if err != nil {
						continue
					}
					activeChannels.Store(channel, true)
					workers.Go(func() {
						defer activeChannels.Delete(channel)
						defer channel.Close()
						for request := range requests {
							var subsystem struct{ Name string }
							accepted := request.Type == "subsystem" && ssh.Unmarshal(request.Payload, &subsystem) == nil && subsystem.Name == "sftp"
							_ = request.Reply(accepted, nil)
							if !accepted {
								continue
							}
							counters.sessions.Add(1)
							counters.activeSessions.Add(1)
							defer counters.activeSessions.Add(-1)
							if stage != "" && stage != "read" {
								if stage == "root" || stage == "limits" {
									// Complete SFTP VERSION, then hold the first metadata
									// request so cancellation is exercised after setup.
									if !readFixtureSFTPPacket(channel) {
										return
									}
									version := []byte{0, 0, 0, 5, 2, 0, 0, 0, 3}
									if stage == "limits" {
										for _, value := range []string{"limits@openssh.com", "1"} {
											version = binary.BigEndian.AppendUint32(version, uint32(len(value)))
											version = append(version, value...)
										}
										binary.BigEndian.PutUint32(version[:4], uint32(len(version)-4))
									}
									if _, err := channel.Write(version); err != nil {
										return
									}
									if !readFixtureSFTPPacket(channel) {
										return
									}
								}
								counters.stallOnce.Do(func() { close(counters.initializationStalled) })
								_, _ = io.Copy(io.Discard, channel)
								return
							}
							var transport io.ReadWriteCloser = channel
							if stage == "read" {
								transport = newSFTPReadStallChannel(channel, counters)
							}
							protocol, err := sftpprotocol.NewServer(transport, sftpprotocol.WithServerWorkingDirectory(root))
							if err != nil {
								return
							}
							_ = protocol.Serve()
							_ = protocol.Close()
							return
						}
					})
				}
			})
		}
	})
	t.Cleanup(func() {
		_ = listener.Close()
		connections.Range(func(key, _ any) bool { _ = key.(net.Conn).Close(); return true })
		workers.Wait()
	})
	known := filepath.Join(t.TempDir(), "known-hosts")
	if err := os.WriteFile(known, []byte(knownhosts.Line([]string{listener.Addr().String()}, signer.PublicKey())+"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	host, port, _ := net.SplitHostPort(listener.Addr().String())
	password, err := obscure.Obscure("fixture-only")
	if err != nil {
		t.Fatal(err)
	}
	return Config{Kind: "sftp", Name: "native-staging-fixture", Root: root, Options: map[string]string{
		"host": host, "port": port, "user": "fixture", "pass": password, "known_hosts_file": known,
	}}, root, counters
}

func readFixtureSFTPPacket(reader io.Reader) bool {
	var header [4]byte
	if _, err := io.ReadFull(reader, header[:]); err != nil {
		return false
	}
	length := binary.BigEndian.Uint32(header[:])
	if length == 0 || length > 65536 {
		return false
	}
	_, err := io.CopyN(io.Discard, reader, int64(length))
	return err == nil
}

// SFTPReadFixtureForTest exposes the owned SSH fixture to remote_test so its
// Store regression can import store without creating an import cycle.
func SFTPReadFixtureForTest(t *testing.T, mode string, stalled bool) (Config, string, <-chan struct{}, func(), func(int64), func()) {
	t.Helper()
	stage := ""
	if stalled {
		stage = "read"
	}
	var config Config
	var root string
	var counters *sftpFixtureCounters
	checkMaster := func() {}
	transports := int64(0)
	if mode == "external-master" {
		config, root, counters, checkMaster = externalSFTPFixtureAtStage(t, stage)
		transports = 1
	} else {
		config, root, counters = nativeSFTPFixtureAtStage(t, stage)
	}
	return config, root, counters.readStalled, counters.dropConnections, func(sessions int64) {
			wantTransports := transports
			if mode == "native" {
				wantTransports = sessions
			}
			waitSFTPResources(t, counters, wantTransports, sessions)
			checkMaster()
		}, func() {
			if counters.sessions.Load() != 1 || counters.auth.Load() != 1 {
				t.Fatalf("healthy download was not reused: sessions=%d auth=%d", counters.sessions.Load(), counters.auth.Load())
			}
			checkMaster()
		}
}

// sftpReadStallChannel withholds responses to reads beyond the durable prefix.
// It keeps draining requests and leaves metadata, other sessions and SSH alive.
type sftpReadStallChannel struct {
	ssh.Channel
	counters *sftpFixtureCounters
	mu       sync.Mutex
	held     map[uint32]bool
	input    []byte
	output   []byte
}

func newSFTPReadStallChannel(channel ssh.Channel, counters *sftpFixtureCounters) *sftpReadStallChannel {
	return &sftpReadStallChannel{Channel: channel, counters: counters, held: make(map[uint32]bool)}
}

func (channel *sftpReadStallChannel) Read(buffer []byte) (int, error) {
	if len(channel.input) == 0 {
		var header [4]byte
		if _, err := io.ReadFull(channel.Channel, header[:]); err != nil {
			return 0, err
		}
		length := binary.BigEndian.Uint32(header[:])
		if length == 0 || length > 1<<20 {
			return 0, errors.New("invalid fixture packet size")
		}
		packet := make([]byte, int(length)+4)
		copy(packet, header[:])
		if _, err := io.ReadFull(channel.Channel, packet[4:]); err != nil {
			return 0, err
		}
		if packet[4] == 5 && len(packet) >= 13 { // SSH_FXP_READ
			handleLength := int(binary.BigEndian.Uint32(packet[9:13]))
			if len(packet) >= 13+handleLength+12 && binary.BigEndian.Uint64(packet[13+handleLength:]) >= 1<<20 {
				channel.mu.Lock()
				channel.held[binary.BigEndian.Uint32(packet[5:9])] = true
				channel.mu.Unlock()
				channel.counters.readStallOnce.Do(func() { close(channel.counters.readStalled) })
			}
		}
		channel.input = packet
	}
	n := copy(buffer, channel.input)
	channel.input = channel.input[n:]
	return n, nil
}

func (channel *sftpReadStallChannel) Write(buffer []byte) (int, error) {
	channel.output = append(channel.output, buffer...)
	for len(channel.output) >= 4 {
		length := int(binary.BigEndian.Uint32(channel.output[:4])) + 4
		if length < 5 || length > 1<<20 {
			return 0, errors.New("invalid fixture response size")
		}
		if len(channel.output) < length {
			break
		}
		packet := channel.output[:length]
		held := false
		if packet[4] != 2 && len(packet) >= 9 { // VERSION has no request ID
			id := binary.BigEndian.Uint32(packet[5:9])
			channel.mu.Lock()
			held = channel.held[id]
			delete(channel.held, id)
			channel.mu.Unlock()
		}
		if !held {
			if _, err := channel.Channel.Write(packet); err != nil {
				return 0, err
			}
		}
		channel.output = channel.output[length:]
	}
	return len(buffer), nil
}

func TestSFTPStatEntryWithoutParentEnumeration(t *testing.T) {
	config, root := nativeSFTPFixture(t)
	name := "folder 空 %"
	if err := os.Mkdir(filepath.Join(root, name), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, name, "entry.txt"), []byte("data"), 0600); err != nil {
		t.Fatal(err)
	}
	backend, err := New(context.Background(), config)
	if err != nil {
		t.Fatal(err)
	}
	defer backend.Close()
	// Searching a directory is allowed while enumerating it is not. The old
	// missing-file fallback tried ReadDir here and returned permission denied.
	if err := os.Chmod(filepath.Join(root, name), 0100); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(filepath.Join(root, name), 0700) })
	for _, p := range []string{"", name, name + "/entry.txt"} {
		v, err := backend.Stat(context.Background(), p)
		if err != nil || !v.Exists || v.IsDir != (p != name+"/entry.txt") {
			t.Fatalf("Stat(%q) = %+v, %v", p, v, err)
		}
		if !v.IsDir && v.Size != 4 {
			t.Fatalf("file size = %d", v.Size)
		}
	}
	if _, err := backend.Stat(context.Background(), name+"/missing"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing entry: %v", err)
	}
}

func TestNativeSFTPStagingThroughNew(t *testing.T) {
	for _, rootKind := range []string{"absolute", "relative", "empty"} {
		t.Run(rootKind, func(t *testing.T) {
			config, root := nativeSFTPFixture(t)
			if rootKind != "empty" {
				root = filepath.Join(root, "root 空 %")
				if err := os.Mkdir(root, 0700); err != nil {
					t.Fatal(err)
				}
				config.Root = root
				if rootKind == "relative" {
					config.Root = "root 空 %"
				}
			} else {
				config.Root = ""
			}
			exerciseNativeStaging(t, config, root)
		})
	}
}

func exerciseNativeStaging(t *testing.T, config Config, root string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	backend, err := New(ctx, config)
	if err != nil {
		t.Fatal(err)
	}
	defer backend.Close()
	name := "file 空 %.txt"
	version, err := backend.Put(WithOperationID(ctx, "create-1"), name, strings.NewReader("original"), 8, &Version{})
	if err != nil {
		t.Fatalf("native SFTP create via staged commit: %v", err)
	}
	if !version.Exists || version.Size != 8 {
		t.Fatalf("incomplete baseline: %+v", version)
	}
	_, err = backend.Put(WithOperationID(ctx, "partial-2"), name, io.MultiReader(strings.NewReader("partial"), failingUploadReader{}), 9, &version)
	if err == nil {
		t.Fatal("accepted failed reader")
	}
	data, err := os.ReadFile(filepath.Join(root, name))
	if err != nil || string(data) != "original" {
		t.Fatalf("failed upload lost original: %q %v", data, err)
	}
	updated, err := backend.Put(WithOperationID(ctx, "replace-3"), name, strings.NewReader("replacement"), 11, &version)
	if err != nil {
		t.Fatalf("native SFTP replacement: %v", err)
	}
	if updated.Size != 11 {
		t.Fatalf("wrong updated size: %+v", updated)
	}
	data, err = os.ReadFile(filepath.Join(root, name))
	if err != nil || string(data) != "replacement" {
		t.Fatalf("wrong committed data: %q %v", data, err)
	}
	entries, err := backend.List(ctx, "")
	if err != nil || len(entries) != 1 || entries[0].Path != name {
		t.Fatalf("temporary leaked: %+v %v", entries, err)
	}
}

func TestNativeSFTPCommitRejectsChangedHostKey(t *testing.T) {
	config, root := nativeSFTPFixture(t)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	backend, err := New(ctx, config)
	if err != nil {
		t.Fatal(err)
	}
	defer backend.Close()
	if err := os.WriteFile(filepath.Join(root, "original"), []byte("untouched"), 0600); err != nil {
		t.Fatal(err)
	}
	version, err := backend.Stat(ctx, "original")
	if err != nil {
		t.Fatal(err)
	}
	_, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(private)
	if err != nil {
		t.Fatal(err)
	}
	address := net.JoinHostPort(config.Options["host"], config.Options["port"])
	if err := os.WriteFile(config.Options["known_hosts_file"], []byte(knownhosts.Line([]string{address}, signer.PublicKey())+"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	// rclone's authenticated pool is still usable, but the separate commit
	// connection must enforce the current trust file and preserve the original.
	_, err = backend.Put(WithOperationID(ctx, "host-key-change"), "original", strings.NewReader("replacement"), 11, &version)
	if err == nil {
		t.Fatal("commit bypassed host key validation")
	}
	assertFixtureBytes(t, root, "original", []byte("untouched"))
	if strings.Contains(err.Error(), config.Options["pass"]) {
		t.Fatal("credential in error")
	}
}

func TestNativeSFTPCommitChecksExpectedAfterConnecting(t *testing.T) {
	config, root := nativeSFTPFixture(t)
	for name, data := range map[string]string{"source": "uploaded", "destination": "original"} {
		if err := os.WriteFile(filepath.Join(root, name), []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
	}
	options, err := rcloneOptions(config)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	called := false
	err = nativeSFTPPosixMove(ctx, options, root, "source", "destination", func(context.Context) error {
		called = true
		if err := os.WriteFile(filepath.Join(root, "destination"), []byte("external update"), 0600); err != nil {
			t.Fatal(err)
		}
		return ErrConflict
	})
	if !called || !errors.Is(err, ErrConflict) {
		t.Fatalf("commit preflight: %v, called=%v", err, called)
	}
	assertFixtureBytes(t, root, "destination", []byte("external update"))
	assertFixtureBytes(t, root, "source", []byte("uploaded"))
}
