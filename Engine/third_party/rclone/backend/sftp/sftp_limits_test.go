//go:build !plan9

package sftp

import (
	"bytes"
	"encoding/binary"
	"io"
	"strings"
	"testing"
)

func handshakePacket(kind byte, id uint32, payload []byte) []byte {
	packet := make([]byte, 9+len(payload))
	binary.BigEndian.PutUint32(packet[:4], uint32(len(packet)-4))
	packet[4] = kind
	binary.BigEndian.PutUint32(packet[5:9], id)
	copy(packet[9:], payload)
	return packet
}

func limitsVersion() []byte {
	var extensions bytes.Buffer
	for _, value := range []string{"limits@openssh.com", "1"} {
		_ = binary.Write(&extensions, binary.BigEndian, uint32(len(value)))
		extensions.WriteString(value)
	}
	return handshakePacket(2, 3, extensions.Bytes())
}

func TestSFTPLimitsNegotiation(t *testing.T) {
	for _, test := range []struct {
		name   string
		limits [4]uint64
		want   int
	}{
		{"asyncssh", [4]uint64{4<<20 + 1024, 4 << 20, 4 << 20, 1024}, 256<<10 - 1024},
		{"openssh", [4]uint64{256 << 10, 256<<10 - 1024, 256<<10 - 1024, 1024}, 256<<10 - 1024},
		{"small", [4]uint64{64 << 10, 16 << 10, 8 << 10, 4}, 8 << 10},
		{"unlimited", [4]uint64{}, 256<<10 - 1024},
	} {
		t.Run(test.name, func(t *testing.T) {
			var limits bytes.Buffer
			_ = binary.Write(&limits, binary.BigEndian, test.limits)
			version := limitsVersion()
			input := append(append([]byte{}, version...), handshakePacket(201, ^uint32(0), limits.Bytes())...)
			var sent bytes.Buffer
			got, packet, err := negotiateSFTPLimits(bytes.NewReader(input), &sent, 32<<10)
			if err != nil || packet != test.want || !bytes.Equal(got, version) {
				t.Fatalf("size=%d want=%d error=%v", packet, test.want, err)
			}
			if !bytes.HasPrefix(sent.Bytes(), sftpInitV3) || !bytes.Contains(sent.Bytes(), []byte("limits@openssh.com")) {
				t.Fatal("missing INIT/limits exchange")
			}
		})
	}
}

func TestSFTPLimitsFallbackAndMalformedReplies(t *testing.T) {
	for _, test := range []struct {
		name     string
		input    []byte
		fallback int
		wantErr  bool
		requests int
	}{
		{"old-server", handshakePacket(2, 3, nil), 32768, false, 9},
		{"override", limitsVersion(), 16384, false, 9},
		{"unsupported", append(limitsVersion(), handshakePacket(101, ^uint32(0), []byte{0, 0, 0, 8})...), 32768, false, 40},
		{"bad-id", append(limitsVersion(), handshakePacket(201, 5, make([]byte, 32))...), 32768, true, 40},
		{"bad-size", append(limitsVersion(), handshakePacket(201, ^uint32(0), make([]byte, 31))...), 32768, true, 40},
		{"truncated-extension", handshakePacket(2, 3, []byte{0, 0, 1, 0}), 32768, true, 9},
		{"oversized", []byte{0, 4, 0, 1}, 32768, true, 9},
	} {
		t.Run(test.name, func(t *testing.T) {
			var output bytes.Buffer
			_, size, err := negotiateSFTPLimits(bytes.NewReader(test.input), &output, test.fallback)
			if (err != nil) != test.wantErr || (!test.wantErr && size != test.fallback) {
				t.Fatalf("size=%d error=%v", size, err)
			}
			if output.Len() != test.requests {
				t.Fatalf("sent %d bytes, expected %d", output.Len(), test.requests)
			}
		})
	}
}

type nopWriteCloser struct{ io.Writer }

func (nopWriteCloser) Close() error { return nil }

func TestSFTPInitializationReplayWritesInitOnlyOnce(t *testing.T) {
	var output bytes.Buffer
	w := &initializedSFTPWriter{WriteCloser: nopWriteCloser{&output}}
	if n, err := w.Write(sftpInitV3); n != len(sftpInitV3) || err != nil || output.Len() != 0 {
		t.Fatal("library INIT was not consumed")
	}
	if _, err := w.Write([]byte("ordinary request")); err != nil || output.String() != "ordinary request" {
		t.Fatal("ordinary request was not passed through")
	}
	w = &initializedSFTPWriter{WriteCloser: nopWriteCloser{&output}}
	if _, err := w.Write([]byte("unknown initialization")); err == nil {
		t.Fatal("library handshake drift was silently consumed")
	}
}

type trackedHandshakeWriter struct {
	bytes.Buffer
	closed bool
}

func (w *trackedHandshakeWriter) Close() error { w.closed = true; return nil }

func TestSFTPLimitsRejectInvalidConfigurationBeforeHandshake(t *testing.T) {
	for _, test := range []struct{ packet, concurrency int }{{0, 64}, {-1, 64}, {32768, 0}, {32768, -1}} {
		writer := &trackedHandshakeWriter{}
		client, err := newLimitedSFTPClient(bytes.NewReader(handshakePacket(2, 3, nil)), writer, test.packet, test.concurrency)
		if client != nil || err == nil || !writer.closed || writer.Len() != 0 {
			t.Fatalf("invalid config %+v started handshake or kept owned writer: client=%v err=%v closed=%v bytes=%d", test, client, err, writer.closed, writer.Len())
		}
	}
}

func TestSFTPLimitsLargeUnknownVersionRetainsLibraryCompatibility(t *testing.T) {
	var payload bytes.Buffer
	for _, value := range []string{"large-unknown@fixture", strings.Repeat("x", 70<<10)} {
		_ = binary.Write(&payload, binary.BigEndian, uint32(len(value)))
		payload.WriteString(value)
	}
	version := handshakePacket(2, 3, payload.Bytes())
	var sent bytes.Buffer
	got, size, err := negotiateSFTPLimits(bytes.NewReader(version), &sent, 32768)
	if err != nil || size != 32768 || !bytes.Equal(got, version) || !bytes.Equal(sent.Bytes(), sftpInitV3) {
		t.Fatalf("valid unknown VERSION no longer falls back: size=%d err=%v", size, err)
	}
}
