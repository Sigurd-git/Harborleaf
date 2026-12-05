package remote_test

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"sort"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	"github.com/Sigurd-git/harborleaf/engine/internal/store"
	sftpprotocol "github.com/pkg/sftp"
	rclonesftp "github.com/rclone/rclone/backend/sftp"
	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/config/configmap"
	"github.com/rclone/rclone/fs/config/obscure"
	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
)

const readCancelPrefix = 1 << 20

func seedReadCancelFixture(t *testing.T, root string) []byte {
	t.Helper()
	file, err := os.Create(filepath.Join(root, "stalled-large"))
	if err != nil {
		t.Fatal(err)
	}
	// A sparse file reaches the Store's real weak-version read-ahead path.
	err = file.Truncate(32 << 20)
	closeErr := file.Close()
	if err != nil || closeErr != nil {
		t.Fatalf("seed large file: %v / %v", err, closeErr)
	}
	healthy := bytes.Repeat([]byte("healthy download\n"), 8192)
	if err := os.WriteFile(filepath.Join(root, "healthy"), healthy, 0600); err != nil {
		t.Fatal(err)
	}
	return healthy
}

// Failed regressions release fixture sockets and join the operation before
// failing, rather than leaving the original hung reader in the test process.
func awaitSFTPReadOperation(t *testing.T, description string, drop func(), done <-chan error) error {
	t.Helper()
	select {
	case err := <-done:
		return err
	case <-time.After(2 * time.Second):
		drop()
		select {
		case <-done:
		case <-time.After(2 * time.Second):
			t.Fatal(description + " remained blocked after fixture transport teardown")
		}
		t.Fatal(description + " ignored cancellation/close while SSH remained connected")
		return nil
	}
}

func readSFTPFixturePrefix(t *testing.T, reader io.Reader, stalled <-chan struct{}, drop func()) {
	t.Helper()
	done := make(chan error, 1)
	go func() { _, err := io.CopyN(io.Discard, reader, readCancelPrefix); done <- err }()
	if err := awaitSFTPReadOperation(t, "read durable prefix", drop, done); err != nil {
		t.Fatal(err)
	}
	select {
	case <-stalled:
	case <-time.After(2 * time.Second):
		drop()
		t.Fatal("fixture did not hold a read response beyond 1 MiB")
	}
}

func TestSFTPReadCancellationAfterDurablePrefix(t *testing.T) {
	for _, mode := range []string{"native", "external-master"} {
		for _, reason := range []string{"cancel", "deadline"} {
			for _, length := range []int64{-1, 8 << 20} {
				t.Run(mode+"/"+reason+"/"+fmt.Sprint(length), func(t *testing.T) {
					config, root, stalled, drop, waitResources, _ := remote.SFTPReadFixtureForTest(t, mode, true)
					healthy := seedReadCancelFixture(t, root)
					backend, err := remote.New(context.Background(), config)
					if err != nil {
						t.Fatal(err)
					}
					t.Cleanup(func() { drop(); _ = backend.Close() })
					ctx, cancel := context.WithCancel(context.Background())
					defer cancel()
					want := context.Canceled
					if reason == "deadline" {
						// A generous setup window keeps the deadline out of authentication.
						ctx, cancel = context.WithTimeout(context.Background(), 3*time.Second)
						defer cancel()
						want = context.DeadlineExceeded
					}
					reader, err := backend.Open(ctx, "stalled-large", 0, length)
					if err != nil {
						t.Fatal(err)
					}
					t.Cleanup(func() { drop(); _ = reader.Close() })
					readSFTPFixturePrefix(t, reader, stalled, drop)
					verifier, ok := reader.(remote.ReadVerifier)
					if !ok {
						t.Fatal("SFTP reader does not expose pathname verification")
					}
					if version, err := verifier.CurrentVersion(); err != nil || version.Size != 32<<20 {
						t.Fatalf("verification while READ is stalled: %+v %v", version, err)
					}
					// This reader must own a different lease and survive the first one's
					// cancellation even when both subsystem children reuse one master.
					other, err := backend.Open(context.Background(), "healthy", 0, -1)
					if err != nil {
						t.Fatal(err)
					}
					t.Cleanup(func() { drop(); _ = other.Close() })
					done := make(chan error, 1)
					go func() { _, err := io.Copy(io.Discard, reader); done <- err }()
					if reason == "cancel" {
						cancel()
					} else {
						<-ctx.Done()
					}
					started := time.Now()
					if err := awaitSFTPReadOperation(t, "blocked Read", drop, done); !errors.Is(err, want) {
						t.Fatalf("Read returned %v, expected %v", err, want)
					}
					if _, err := verifier.CurrentVersion(); !errors.Is(err, want) {
						t.Fatalf("verification ignored reader cancellation: %v, expected %v", err, want)
					}
					go func() { done <- reader.Close() }()
					closeErr := awaitSFTPReadOperation(t, "canceled reader Close", drop, done)
					if !errors.Is(closeErr, want) {
						t.Fatalf("Close returned %v, expected %v", closeErr, want)
					}
					if err := reader.Close(); !errors.Is(err, want) {
						t.Fatalf("repeated Close changed result: %v", err)
					}
					waitResources(1)
					go func() {
						data, err := io.ReadAll(other)
						if err == nil && !bytes.Equal(data, healthy) {
							err = errors.New("other reader data changed")
						}
						done <- errors.Join(err, other.Close())
					}()
					if err := awaitSFTPReadOperation(t, "independent reader", drop, done); err != nil {
						t.Fatal(err)
					}
					if err := backend.Close(); err != nil {
						t.Fatal(err)
					}
					waitResources(0)
					t.Logf("%s returned Read and Close in %s; independent reader and existing master survived", reason, time.Since(started))
				})
			}
		}
	}
}

func TestSFTPReadCloseInterruptsStalledTransport(t *testing.T) {
	for _, mode := range []string{"native", "external-master"} {
		for _, length := range []int64{-1, 8 << 20} {
			t.Run(mode+"/"+fmt.Sprint(length), func(t *testing.T) {
				config, root, stalled, drop, waitResources, _ := remote.SFTPReadFixtureForTest(t, mode, true)
				seedReadCancelFixture(t, root)
				backend, err := remote.New(context.Background(), config)
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { drop(); _ = backend.Close() })
				reader, err := backend.Open(context.Background(), "stalled-large", 0, length)
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { drop(); _ = reader.Close() })
				readSFTPFixturePrefix(t, reader, stalled, drop)
				done := make(chan error, 1)
				go func() {
					var workers sync.WaitGroup
					workers.Add(8)
					for range 8 {
						go func() { defer workers.Done(); _ = reader.Close() }()
					}
					workers.Wait()
					done <- nil
				}()
				awaitSFTPReadOperation(t, "concurrent early Close", drop, done)
				waitResources(0)
				// A discarded lease must not prevent subsequent healthy downloads.
				go func() {
					reader, err := backend.Open(context.Background(), "healthy", 0, -1)
					if err == nil {
						_, err = io.Copy(io.Discard, reader)
						err = errors.Join(err, reader.Close())
					}
					done <- err
				}()
				if err := awaitSFTPReadOperation(t, "download after early Close", drop, done); err != nil {
					t.Fatal(err)
				}
				if err := backend.Close(); err != nil {
					t.Fatal(err)
				}
				waitResources(0)
			})
		}
	}
}

func TestSFTPReadRangeReusesConnection(t *testing.T) {
	for _, mode := range []string{"native", "external-master"} {
		t.Run(mode, func(t *testing.T) {
			config, root, _, drop, waitResources, checkReuse := remote.SFTPReadFixtureForTest(t, mode, true)
			seedReadCancelFixture(t, root)
			backend, err := remote.New(context.Background(), config)
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { drop(); _ = backend.Close() })
			done := make(chan error, 1)
			go func() {
				for round := 0; round < 8; round++ {
					ctx, cancel := context.WithCancel(context.Background())
					reader, err := backend.Open(ctx, "stalled-large", int64(round*4096), 65536)
					if err != nil {
						cancel()
						done <- err
						return
					}
					data, err := io.ReadAll(reader)
					closeErr := reader.Close()
					cancel()
					if err == nil && len(data) != 65536 {
						err = errors.New("range length changed")
					}
					if err = errors.Join(err, closeErr, reader.Close()); err != nil {
						done <- err
						return
					}
				}
				done <- nil
			}()
			if err := awaitSFTPReadOperation(t, "eight bounded range downloads", drop, done); err != nil {
				t.Fatal(err)
			}
			waitResources(1)
			checkReuse()
			if err := backend.Close(); err != nil {
				t.Fatal(err)
			}
			waitResources(0)
		})
	}
}

func TestSFTPReadSuccessDetachesAndReusesConnection(t *testing.T) {
	for _, mode := range []string{"native", "external-master"} {
		t.Run(mode, func(t *testing.T) {
			config, root, _, drop, waitResources, checkReuse := remote.SFTPReadFixtureForTest(t, mode, false)
			healthy := seedReadCancelFixture(t, root)
			backend, err := remote.New(context.Background(), config)
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { drop(); _ = backend.Close() })
			for round := 0; round < 8; round++ {
				ctx, cancel := context.WithCancel(context.Background())
				length := int64(-1)
				if round%2 == 1 {
					length = int64(len(healthy))
				}
				reader, err := backend.Open(ctx, "healthy", 0, length)
				if err != nil {
					cancel()
					t.Fatal(err)
				}
				data, readErr := io.ReadAll(reader)
				closeErr := reader.Close()
				cancel() // Detached callbacks cannot close the pooled connection.
				if readErr != nil || closeErr != nil || !bytes.Equal(data, healthy) {
					t.Fatalf("successful read: %v / %v", readErr, closeErr)
				}
				if err := reader.Close(); err != nil {
					t.Fatal(err)
				}
			}
			waitResources(1)
			checkReuse()
			if err := backend.Close(); err != nil {
				t.Fatal(err)
			}
			waitResources(0)
		})
	}
}

func TestSFTPStoreCloseCancelsReadAhead(t *testing.T) {
	for _, mode := range []string{"native", "external-master"} {
		t.Run(mode, func(t *testing.T) {
			config, root, stalled, drop, waitResources, _ := remote.SFTPReadFixtureForTest(t, mode, true)
			seedReadCancelFixture(t, root)
			options := store.Options{Path: t.TempDir(), Volume: "9ae425be-11b8-4f7c-a198-a717962677e3", Identity: "owned-read-cancel-fixture", MinFreeBytes: 1, ReadAheadBytes: 64 << 20, Transfers: 1}
			cache, err := store.Open(options)
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { drop(); _ = cache.Close() })
			if err := cache.Start(func(ctx context.Context) (remote.Backend, error) { return remote.New(ctx, config) }); err != nil {
				t.Fatal(err)
			}
			file, err := cache.Open("stalled-large")
			if err != nil {
				t.Fatal(err)
			}
			done := make(chan error, 1)
			go func() {
				buffer := make([]byte, 4096)
				_, err := io.ReadFull(file, buffer)
				done <- err
			}()
			if err := awaitSFTPReadOperation(t, "Store durable prefix read", drop, done); err != nil {
				t.Fatal(err)
			}
			select {
			case <-stalled:
			case <-time.After(2 * time.Second):
				drop()
				t.Fatal("read-ahead did not reach blocked SFTP response")
			}
			_ = file.Close()
			go func() { done <- cache.Close() }()
			if err := awaitSFTPReadOperation(t, "Store.Close with blocked SFTP read-ahead", drop, done); err != nil {
				t.Fatal(err)
			}
			waitResources(0)
			// Reopen without a backend: the first 1 MiB is durable but the tail
			// must remain unavailable, never a false complete cached file.
			cache, err = store.Open(options)
			if err != nil {
				t.Fatal(err)
			}
			file, err = cache.Open("stalled-large")
			if err != nil {
				t.Fatal(err)
			}
			defer file.Close()
			buffer := make([]byte, readCancelPrefix)
			if n, err := file.ReadAt(buffer, 0); err != nil || n != len(buffer) || !bytes.Equal(buffer, make([]byte, len(buffer))) {
				t.Fatalf("offline durable prefix lost: n=%d err=%v", n, err)
			}
			if _, err := file.ReadAt(make([]byte, 1), readCancelPrefix); !errors.Is(err, store.ErrNeedsNetwork) {
				t.Fatalf("unreceived tail became readable offline: %v", err)
			}
		})
	}
}

func TestSFTPReadLeaseTokenBalance(t *testing.T) {
	config, root, stalled, drop, _, _ := remote.SFTPReadFixtureForTest(t, "native", true)
	seedReadCancelFixture(t, root)
	filesystem := newSFTPReadFilesystem(t, config, drop, 1)
	done := make(chan error, 1)
	go func() {
		for round := 0; round < 6; round++ {
			ctx, cancel := context.WithCancel(context.Background())
			name := "healthy"
			if round%2 == 0 {
				name = "stalled-large"
			}
			object, err := filesystem.NewObject(ctx, name)
			if err != nil {
				cancel()
				done <- err
				return
			}
			var openOptions []fs.OpenOption
			if round%2 == 0 {
				openOptions = append(openOptions, &fs.RangeOption{Start: 0, End: 8<<20 - 1})
			}
			reader, err := object.Open(ctx, openOptions...)
			if err != nil {
				cancel()
				done <- err
				return
			}
			if round%2 == 0 {
				_, err = io.CopyN(io.Discard, reader, readCancelPrefix)
				if err == nil {
					<-stalled
				}
				cancel()
				_ = reader.Close()
			} else {
				_, err = io.Copy(io.Discard, reader)
				err = errors.Join(err, reader.Close())
				cancel()
			}
			_ = reader.Close()
			if err != nil {
				done <- err
				return
			}
		}
		done <- nil
	}()
	if err := awaitSFTPReadOperation(t, "six downloads with one connection token", drop, done); err != nil {
		t.Fatal(err)
	}
}

func newSFTPReadFilesystem(t *testing.T, config remote.Config, drop func(), connections int) fs.Fs {
	t.Helper()
	registration, err := fs.Find("sftp")
	if err != nil {
		t.Fatal(err)
	}
	options := configmap.Simple{}
	for _, option := range registration.Options {
		option.Value = nil
		options[option.Name] = option.String()
	}
	for key, value := range config.Options {
		options[key] = value
	}
	options["connections"], options["disable_hashcheck"], options["shell_type"] = fmt.Sprint(connections), "true", "none"
	filesystem, err := rclonesftp.NewFs(context.Background(), config.Name, config.Root, options)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { drop(); _ = filesystem.Features().Shutdown(context.Background()) })
	return filesystem
}

func TestSFTPReadFullRangeClosesAfterRemoteGrowth(t *testing.T) {
	for _, mode := range []string{"native", "external-master"} {
		t.Run(mode, func(t *testing.T) {
			config, root, _, drop, waitResources, checkReuse := remote.SFTPReadFixtureForTest(t, mode, false)
			healthy := seedReadCancelFixture(t, root)
			filesystem := newSFTPReadFilesystem(t, config, drop, 1)
			done := make(chan error, 1)
			go func() {
				for round := 0; round < 6; round++ {
					ctx, cancel := context.WithCancel(context.Background())
					object, err := filesystem.NewObject(ctx, "healthy")
					if err != nil {
						cancel()
						done <- err
						return
					}
					// Stat belongs to the old Object, while the actual server file grows
					// before Open/WriteTo can observe it. Only the old range is requested.
					oldSize := object.Size()
					file, err := os.OpenFile(filepath.Join(root, "healthy"), os.O_WRONLY|os.O_APPEND, 0600)
					if err != nil {
						cancel()
						done <- err
						return
					}
					_, err = file.Write(healthy)
					err = errors.Join(err, file.Close())
					if err != nil {
						cancel()
						done <- err
						return
					}
					reader, err := object.Open(ctx, &fs.RangeOption{Start: 0, End: oldSize - 1})
					if err != nil {
						cancel()
						done <- err
						return
					}
					data, err := io.ReadAll(reader)
					err = errors.Join(err, reader.Close(), reader.Close())
					cancel()
					if err == nil && !bytes.Equal(data, bytes.Repeat(healthy, round+1)) {
						err = errors.New("old-size range included grown tail or lost bytes")
					}
					if err != nil {
						done <- err
						return
					}
				}
				done <- nil
			}()
			if err := awaitSFTPReadOperation(t, "old-size range Close after remote growth", drop, done); err != nil {
				t.Fatal(err)
			}
			waitResources(1)
			checkReuse()
			if err := filesystem.Features().Shutdown(context.Background()); err != nil {
				t.Fatal(err)
			}
			waitResources(0)
		})
	}
}

type sftpRangeRequest struct {
	offset uint64
	length uint32
}

// sftpRangeAuditChannel observes real decrypted READ packets, before the SFTP
// server handles them. Returned byte counts alone cannot detect over-reading.
type sftpRangeAuditChannel struct {
	ssh.Channel
	input       []byte
	record      func(sftpRangeRequest)
	holdRequest func([]byte) bool
}

func (channel *sftpRangeAuditChannel) Read(buffer []byte) (int, error) {
	for len(channel.input) == 0 {
		var header [4]byte
		if _, err := io.ReadFull(channel.Channel, header[:]); err != nil {
			return 0, err
		}
		length := binary.BigEndian.Uint32(header[:])
		if length == 0 || length > 1<<20 {
			return 0, errors.New("invalid range audit packet size")
		}
		packet := make([]byte, int(length)+4)
		copy(packet, header[:])
		if _, err := io.ReadFull(channel.Channel, packet[4:]); err != nil {
			return 0, err
		}
		if packet[4] == 5 && len(packet) >= 13 { // SSH_FXP_READ
			handleLength := int(binary.BigEndian.Uint32(packet[9:13]))
			if len(packet) != 13+handleLength+12 {
				return 0, errors.New("invalid range audit READ packet")
			}
			channel.record(sftpRangeRequest{
				offset: binary.BigEndian.Uint64(packet[13+handleLength:]),
				length: binary.BigEndian.Uint32(packet[21+handleLength:]),
			})
		}
		if channel.holdRequest != nil && channel.holdRequest(packet) {
			continue
		}
		channel.input = packet
	}
	n := copy(buffer, channel.input)
	channel.input = channel.input[n:]
	return n, nil
}

func newSFTPRangeAuditFixture(t *testing.T, holdRequests ...func([]byte) bool) (remote.Config, string, func(), func() []sftpRangeRequest) {
	t.Helper()
	var holdRequest func([]byte) bool
	if len(holdRequests) != 0 {
		holdRequest = holdRequests[0]
	}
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
		if string(password) != "range-audit-fixture" {
			return nil, errors.New("authentication rejected")
		}
		return nil, nil
	}}
	settings.AddHostKey(signer)
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	var connections sync.Map
	var workers sync.WaitGroup
	var readMu sync.Mutex
	var reads []sftpRangeRequest
	record := func(request sftpRangeRequest) {
		readMu.Lock()
		reads = append(reads, request)
		readMu.Unlock()
	}
	takeReads := func() []sftpRangeRequest {
		readMu.Lock()
		defer readMu.Unlock()
		result := reads
		reads = nil
		return result
	}
	drop := func() {
		connections.Range(func(key, _ any) bool { _ = key.(net.Conn).Close(); return true })
	}
	accepted := make(chan struct{})
	workers.Go(func() {
		defer close(accepted)
		for {
			connection, err := listener.Accept()
			if err != nil {
				return
			}
			connections.Store(connection, true)
			workers.Go(func() {
				defer connections.Delete(connection)
				defer connection.Close()
				server, channels, requests, err := ssh.NewServerConn(connection, settings)
				if err != nil {
					return
				}
				defer server.Close()
				workers.Go(func() { ssh.DiscardRequests(requests) })
				for incoming := range channels {
					if incoming.ChannelType() != "session" {
						_ = incoming.Reject(ssh.UnknownChannelType, "session required")
						continue
					}
					channel, requests, err := incoming.Accept()
					if err != nil {
						continue
					}
					workers.Go(func() {
						defer channel.Close()
						for request := range requests {
							var subsystem struct{ Name string }
							accepted := request.Type == "subsystem" && ssh.Unmarshal(request.Payload, &subsystem) == nil && subsystem.Name == "sftp"
							_ = request.Reply(accepted, nil)
							if !accepted {
								continue
							}
							protocol, err := sftpprotocol.NewServer(&sftpRangeAuditChannel{Channel: channel, record: record, holdRequest: holdRequest}, sftpprotocol.WithServerWorkingDirectory(root))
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
		<-accepted
		drop()
		workers.Wait()
	})
	known := filepath.Join(t.TempDir(), "known-hosts")
	if err := os.WriteFile(known, []byte(knownhosts.Line([]string{listener.Addr().String()}, signer.PublicKey())+"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	password, err := obscure.Obscure("range-audit-fixture")
	if err != nil {
		t.Fatal(err)
	}
	host, port, err := net.SplitHostPort(listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	return remote.Config{Kind: "sftp", Name: "owned-range-audit", Root: root, Options: map[string]string{
		"host": host, "port": port, "user": "fixture", "pass": password, "known_hosts_file": known,
		"chunk_size": "32Ki", "concurrency": "3",
	}}, root, drop, takeReads
}

func TestSFTPReadPipelineUnalignedRangeBoundaries(t *testing.T) {
	config, root, drop, takeReads := newSFTPRangeAuditFixture(t)
	// A non-repeating block pattern exposes misplaced, duplicated and stale
	// ring slots, unlike an all-zero sparse file or a short repeated string.
	data := make([]byte, 512<<10)
	for index := range data {
		data[index] = byte(index*31 + index/251 + index/65521)
	}
	if err := os.WriteFile(filepath.Join(root, "pattern"), data, 0600); err != nil {
		t.Fatal(err)
	}
	filesystem := newSFTPReadFilesystem(t, config, drop, 1)
	object, err := filesystem.NewObject(context.Background(), "pattern")
	if err != nil {
		t.Fatal(err)
	}
	for _, test := range []struct {
		name           string
		offset, length int64
	}{
		{"single-byte", 17, 1},
		{"cross-packet", 32767, 32771},
		{"ring-wrap", 12345, 7*32768 + 113},
		{"unaligned-file-tail", int64(len(data)) - 65539, 65539},
	} {
		t.Run(test.name, func(t *testing.T) {
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			done := make(chan error, 1)
			go func() {
				reader, err := object.Open(ctx, &fs.RangeOption{Start: test.offset, End: test.offset + test.length - 1})
				if err == nil {
					got, readErr := io.ReadAll(reader)
					err = errors.Join(readErr, reader.Close(), reader.Close())
					if err == nil && !bytes.Equal(got, data[test.offset:test.offset+test.length]) {
						err = errors.New("non-aligned range returned incorrect bytes")
					}
				}
				done <- err
			}()
			if err := awaitSFTPReadOperation(t, "non-aligned bounded range", drop, done); err != nil {
				t.Fatal(err)
			}
			cancel()
			requests := takeReads()
			sort.Slice(requests, func(i, j int) bool { return requests[i].offset < requests[j].offset })
			next := uint64(test.offset)
			end := uint64(test.offset + test.length)
			for _, request := range requests {
				if request.length == 0 || request.length > 32768 || request.offset != next || request.offset+uint64(request.length) > end {
					t.Fatalf("READ exceeds packet/range bounds or repeats bytes: %+v; next=%d end=%d", request, next, end)
				}
				next += uint64(request.length)
			}
			if next != end {
				t.Fatalf("READ coverage ended at %d, expected %d; requests=%+v", next, end, requests)
			}
		})
	}
}

func TestSFTPReadPipelineEarlyEOFReleasesAndRestarts(t *testing.T) {
	for _, mode := range []string{"native", "external-master"} {
		t.Run(mode, func(t *testing.T) {
			config, root, stalled, drop, waitResources, _ := remote.SFTPReadFixtureForTest(t, mode, true)
			healthy := seedReadCancelFixture(t, root)
			config.Options["concurrency"] = "64"
			filesystem := newSFTPReadFilesystem(t, config, drop, 1)
			object, err := filesystem.NewObject(context.Background(), "stalled-large")
			if err != nil {
				t.Fatal(err)
			}
			const available = 2*32768 + 37
			// Keep the old Object size, but shorten the server file. The fixture
			// also holds requests beyond 1 MiB, so EOF cleanup must wake and join
			// the other outstanding reads instead of merely closing this handle.
			if err := os.Truncate(filepath.Join(root, "stalled-large"), available); err != nil {
				t.Fatal(err)
			}
			reader, err := object.Open(context.Background(), &fs.RangeOption{Start: 0, End: 8<<20 - 1})
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { drop(); _ = reader.Close() })
			select {
			case <-stalled:
			case <-time.After(2 * time.Second):
				drop()
				t.Fatal("pipeline did not leave a later READ outstanding before early EOF")
			}
			done := make(chan error, 1)
			go func() {
				got, readErr := io.ReadAll(reader)
				closeErr, repeatErr := reader.Close(), reader.Close()
				if !errors.Is(readErr, io.ErrUnexpectedEOF) {
					done <- fmt.Errorf("short finite read returned %v, expected unexpected EOF; received=%d", readErr, len(got))
					return
				}
				if len(got) != available || !bytes.Equal(got, make([]byte, available)) {
					done <- fmt.Errorf("early EOF prefix changed: received=%d expected=%d", len(got), available)
					return
				}
				if fmt.Sprint(closeErr) != fmt.Sprint(repeatErr) {
					done <- fmt.Errorf("repeated Close changed result: %v / %v", closeErr, repeatErr)
					return
				}
				done <- nil
			}()
			if err := awaitSFTPReadOperation(t, "early EOF with other READs outstanding", drop, done); err != nil {
				t.Fatal(err)
			}
			waitResources(0)
			go func() {
				object, err := filesystem.NewObject(context.Background(), "healthy")
				if err == nil {
					reader, openErr := object.Open(context.Background(), &fs.RangeOption{Start: 0, End: int64(len(healthy)) - 1})
					err = openErr
					if err == nil {
						got, readErr := io.ReadAll(reader)
						err = errors.Join(readErr, reader.Close())
						if err == nil && !bytes.Equal(got, healthy) {
							err = errors.New("healthy restart changed bytes")
						}
					}
				}
				done <- err
			}()
			if err := awaitSFTPReadOperation(t, "healthy finite read after early EOF", drop, done); err != nil {
				t.Fatal(err)
			}
			waitResources(1)
			if err := filesystem.Features().Shutdown(context.Background()); err != nil {
				t.Fatal(err)
			}
			waitResources(0)
		})
	}
}

func TestSFTPReadVerifierTracksPathAndReusesSession(t *testing.T) {
	for _, mode := range []string{"native", "external-master"} {
		t.Run(mode, func(t *testing.T) {
			config, root, _, drop, waitResources, checkReuse := remote.SFTPReadFixtureForTest(t, mode, false)
			original := seedReadCancelFixture(t, root)
			backend, err := remote.New(context.Background(), config)
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { drop(); _ = backend.Close() })
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			reader, err := backend.Open(ctx, "healthy", 0, int64(len(original)))
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { drop(); _ = reader.Close() })
			verifier, ok := reader.(remote.ReadVerifier)
			if !ok {
				t.Fatal("SFTP reader does not expose ReadVerifier")
			}
			version, err := verifier.CurrentVersion()
			if err != nil || !version.Exists || version.IsDir || version.Size != int64(len(original)) {
				t.Fatalf("original pathname version: %+v %v", version, err)
			}
			checkReuse()
			replacement := []byte("new pathname generation")
			replacementPath := filepath.Join(root, "replacement")
			if err := os.WriteFile(replacementPath, replacement, 0600); err != nil {
				t.Fatal(err)
			}
			modified := time.Unix(1700001234, 0)
			if err := os.Chtimes(replacementPath, modified, modified); err != nil {
				t.Fatal(err)
			}
			if err := os.Rename(replacementPath, filepath.Join(root, "healthy")); err != nil {
				t.Fatal(err)
			}
			version, err = verifier.CurrentVersion()
			if err != nil || !version.Exists || version.Size != int64(len(replacement)) || version.ModTime != modified.UnixNano() {
				t.Fatalf("verification retained old handle metadata after pathname replacement: %+v %v", version, err)
			}
			checkReuse()
			if err := os.Remove(filepath.Join(root, "healthy")); err != nil {
				t.Fatal(err)
			}
			if _, err := verifier.CurrentVersion(); !errors.Is(err, remote.ErrNotFound) {
				t.Fatalf("deleted pathname still verified: %v", err)
			}
			checkReuse()
			done := make(chan error, 1)
			go func() {
				got, err := io.ReadAll(reader)
				if err == nil && !bytes.Equal(got, original) {
					err = errors.New("open handle stopped returning the original generation")
				}
				done <- err
			}()
			if err := awaitSFTPReadOperation(t, "read original handle after pathname deletion", drop, done); err != nil {
				t.Fatal(err)
			}
			// Verification and Close contend on the lease without allowing a
			// verifier to use a connection which has already returned to the pool.
			go func() {
				results := make(chan error, 9)
				for range 8 {
					go func() {
						_, err := verifier.CurrentVersion()
						if errors.Is(err, remote.ErrNotFound) || errors.Is(err, os.ErrClosed) {
							err = nil
						} else {
							err = fmt.Errorf("deleted pathname verification concurrent with Close returned %v", err)
						}
						results <- err
					}()
				}
				go func() { results <- reader.Close() }()
				var err error
				for range 9 {
					err = errors.Join(err, <-results)
				}
				done <- err
			}()
			if err := awaitSFTPReadOperation(t, "verification concurrent with Close", drop, done); err != nil {
				t.Fatal(err)
			}
			if _, err := verifier.CurrentVersion(); !errors.Is(err, os.ErrClosed) {
				t.Fatalf("verification after Close returned %v, expected closed", err)
			}
			cancel()
			waitResources(1)
			checkReuse()
			if err := backend.Close(); err != nil {
				t.Fatal(err)
			}
			waitResources(0)
		})
	}
}

func TestSFTPReadVerifierCancellationUnblocksReadAndStat(t *testing.T) {
	var holdStat atomic.Bool
	var readOnce, statOnce sync.Once
	readHeld, statHeld := make(chan struct{}), make(chan struct{})
	config, root, drop, _ := newSFTPRangeAuditFixture(t, func(packet []byte) bool {
		if packet[4] == 17 && holdStat.Load() { // SSH_FXP_STAT
			statOnce.Do(func() { close(statHeld) })
			return true
		}
		if packet[4] == 5 && len(packet) >= 13 {
			handleLength := int(binary.BigEndian.Uint32(packet[9:13]))
			if len(packet) == 13+handleLength+12 && binary.BigEndian.Uint64(packet[13+handleLength:]) >= readCancelPrefix {
				readOnce.Do(func() { close(readHeld) })
				return true
			}
		}
		return false
	})
	seedReadCancelFixture(t, root)
	backend, err := remote.New(context.Background(), config)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { drop(); _ = backend.Close() })
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	reader, err := backend.Open(ctx, "stalled-large", 0, 8<<20)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { drop(); _ = reader.Close() })
	verifier, ok := reader.(remote.ReadVerifier)
	if !ok {
		t.Fatal("SFTP reader does not expose ReadVerifier")
	}
	readSFTPFixturePrefix(t, reader, readHeld, drop)
	holdStat.Store(true)
	verified, read, closed := make(chan error, 1), make(chan error, 1), make(chan error, 1)
	go func() { _, err := verifier.CurrentVersion(); verified <- err }()
	select {
	case <-statHeld:
	case <-time.After(2 * time.Second):
		drop()
		awaitSFTPReadOperation(t, "verification cleanup", drop, verified)
		t.Fatal("verification did not reach held pathname STAT")
	}
	go func() { _, err := io.Copy(io.Discard, reader); read <- err }()
	cancel()
	go func() { closed <- reader.Close() }()
	for name, done := range map[string]<-chan error{"Read": read, "CurrentVersion": verified, "Close": closed} {
		if err := awaitSFTPReadOperation(t, "cancel pending "+name, drop, done); !errors.Is(err, context.Canceled) {
			t.Errorf("%s returned %v, expected cancellation", name, err)
		}
	}
	if _, err := verifier.CurrentVersion(); !errors.Is(err, os.ErrClosed) {
		t.Fatalf("verification after canceled Close returned %v", err)
	}
	if err := backend.Close(); err != nil {
		t.Fatal(err)
	}
}
