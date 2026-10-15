//go:build !plan9

package sftp

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"

	"github.com/pkg/sftp"
)

var sftpInitV3 = []byte{0, 0, 0, 5, 1, 0, 0, 0, 3}

type limitedSFTPClient struct {
	*sftp.Client
	packetSize, concurrency int
}

// newLimitedSFTPClient negotiates advertised limits before publishing a client.
// pkg/sftp has no limits request API. Complete this read-only handshake on the
// owned pipe, then replay VERSION and consume the library's identical INIT.
// No request is outstanding when pkg/sftp starts its response dispatcher.
func newLimitedSFTPClient(rd io.Reader, wr io.WriteCloser, packet, concurrency int, opts ...sftp.ClientOption) (*limitedSFTPClient, error) {
	if packet < 1 || concurrency < 1 {
		_ = wr.Close()
		return nil, errors.New("SFTP packet size and concurrency must be positive")
	}
	version, size, err := negotiateSFTPLimits(rd, wr, packet)
	if err != nil {
		_ = wr.Close()
		return nil, err
	}
	concurrency = min(concurrency, max(1, (4<<20)/size))
	opts = append(opts, sftp.MaxPacketUnchecked(size), sftp.MaxConcurrentRequestsPerFile(concurrency))
	client, err := sftp.NewClientPipe(io.MultiReader(bytes.NewReader(version), rd),
		&initializedSFTPWriter{WriteCloser: wr}, opts...)
	if err != nil {
		return nil, err
	}
	return &limitedSFTPClient{Client: client, packetSize: size, concurrency: concurrency}, nil
}

type initializedSFTPWriter struct {
	io.WriteCloser
	initialized bool
}

func (w *initializedSFTPWriter) Write(data []byte) (int, error) {
	if !w.initialized {
		if !bytes.Equal(data, sftpInitV3) {
			return 0, errors.New("unexpected SFTP library initialization")
		}
		w.initialized = true
		return len(data), nil
	}
	return w.WriteCloser.Write(data)
}

func readSFTPHandshakePacket(rd io.Reader) ([]byte, error) {
	var header [4]byte
	if _, err := io.ReadFull(rd, header[:]); err != nil {
		return nil, err
	}
	size := binary.BigEndian.Uint32(header[:])
	// Match pkg/sftp's existing receive ceiling for VERSION, including large
	// but valid unknown extensions. The limits reply is checked exactly below.
	if size < 5 || size > 256<<10 {
		return nil, errors.New("invalid SFTP handshake length")
	}
	packet := make([]byte, 4+size)
	copy(packet, header[:])
	_, err := io.ReadFull(rd, packet[4:])
	return packet, err
}

func sftpHandshakeString(data *[]byte) (string, error) {
	if len(*data) < 4 {
		return "", io.ErrUnexpectedEOF
	}
	size := binary.BigEndian.Uint32((*data)[:4])
	*data = (*data)[4:]
	if uint64(size) > uint64(len(*data)) {
		return "", io.ErrUnexpectedEOF
	}
	value := string((*data)[:size])
	*data = (*data)[size:]
	return value, nil
}

func negotiateSFTPLimits(rd io.Reader, wr io.Writer, fallback int) ([]byte, int, error) {
	if _, err := io.Copy(wr, bytes.NewReader(sftpInitV3)); err != nil {
		return nil, 0, err
	}
	version, err := readSFTPHandshakePacket(rd)
	if err != nil {
		return nil, 0, err
	}
	if version[4] != 2 || binary.BigEndian.Uint32(version[5:9]) != 3 {
		return nil, 0, errors.New("unsupported SFTP version")
	}
	advertised := false
	for rest := version[9:]; len(rest) > 0; {
		name, err := sftpHandshakeString(&rest)
		if err != nil {
			return nil, 0, err
		}
		value, err := sftpHandshakeString(&rest)
		if err != nil {
			return nil, 0, err
		}
		advertised = advertised || (name == "limits@openssh.com" && value == "1")
	}
	// Preserve explicit packet-size overrides and old/unknown servers verbatim.
	if !advertised || fallback != 32<<10 {
		return version, fallback, nil
	}
	const extension = "limits@openssh.com"
	request := make([]byte, 13+len(extension))
	binary.BigEndian.PutUint32(request[:4], uint32(len(request)-4))
	request[4] = 200 // SSH_FXP_EXTENDED
	binary.BigEndian.PutUint32(request[5:9], ^uint32(0))
	binary.BigEndian.PutUint32(request[9:13], uint32(len(extension)))
	copy(request[13:], extension)
	if _, err := io.Copy(wr, bytes.NewReader(request)); err != nil {
		return nil, 0, err
	}
	reply, err := readSFTPHandshakePacket(rd)
	if err != nil {
		return nil, 0, err
	}
	if binary.BigEndian.Uint32(reply[5:9]) != ^uint32(0) {
		return nil, 0, errors.New("unexpected SFTP limits response ID")
	}
	if reply[4] == 101 && len(reply) >= 13 && binary.BigEndian.Uint32(reply[9:13]) == 8 {
		return version, fallback, nil // Advertised but explicitly unsupported.
	}
	if reply[4] != 201 || len(reply) != 41 {
		return nil, 0, errors.New("invalid SFTP limits response")
	}
	// Include conservative handle/header overhead in both READ and WRITE.
	// Zero means unlimited. Never raise the packet size without explicit limits.
	// pkg/sftp v1.13.11 also caps received messages at 256 KiB. Keep DATA
	// framing below that bound even if the server advertises megabyte reads.
	size := uint64(256<<10 - 1024)
	if packet := binary.BigEndian.Uint64(reply[9:17]); packet != 0 {
		if packet <= 1024 {
			return nil, 0, errors.New("invalid SFTP packet limit")
		}
		size = min(size, packet-1024)
	}
	for _, offset := range []int{17, 25} {
		if limit := binary.BigEndian.Uint64(reply[offset : offset+8]); limit != 0 {
			size = min(size, limit)
		}
	}
	return version, int(size), nil
}
