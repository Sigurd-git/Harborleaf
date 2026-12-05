package remote

import (
	"bufio"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"fmt"
	"io"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// This real explicit FTPS fixture intentionally requires AUTH TLS and PROT P.
// All filesystem writes and certificate trust are confined to t.TempDir.
type ftpsFixture struct {
	root, port                                        string
	controlTLS, dataTLS                               *tls.Config
	listener                                          net.Listener
	mu                                                sync.Mutex
	closed                                            bool
	connections                                       map[net.Conn]bool
	passive                                           map[net.Listener]bool
	workers                                           sync.WaitGroup
	controls, protected, uploads, downloads, listings atomic.Int64
	controlSNI, dataSNI                               atomic.Int64
	failedDataTLS                                     atomic.Int64
}

type ftpsCA struct {
	certificate *x509.Certificate
	key         *ecdsa.PrivateKey
	file        string
}

func newFTPSCA(t *testing.T) ftpsCA {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	ca := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "isolated FTPS test CA"}, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour), IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign}
	der, err := x509.CreateCertificate(rand.Reader, ca, ca, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	certificate, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(t.TempDir(), "test-ca.pem")
	if err := os.WriteFile(file, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0600); err != nil {
		t.Fatal(err)
	}
	return ftpsCA{certificate: certificate, key: key, file: file}
}

func (ca ftpsCA) serverTLS(t *testing.T, hostname string, expired bool) *tls.Config {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	notAfter := time.Now().Add(time.Hour)
	if expired {
		notAfter = time.Now().Add(-time.Minute)
	}
	leaf := &x509.Certificate{SerialNumber: big.NewInt(2), DNSNames: []string{hostname}, NotBefore: time.Now().Add(-time.Hour), NotAfter: notAfter, KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	der, err := x509.CreateCertificate(rand.Reader, leaf, ca.certificate, &key.PublicKey, ca.key)
	if err != nil {
		t.Fatal(err)
	}
	return &tls.Config{MinVersion: tls.VersionTLS12, Certificates: []tls.Certificate{{Certificate: [][]byte{der, ca.certificate.Raw}, PrivateKey: key}}}
}

func newFTPSFixture(t *testing.T, controlTLS, dataTLS *tls.Config) *ftpsFixture {
	t.Helper()
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	_, port, _ := net.SplitHostPort(listener.Addr().String())
	f := &ftpsFixture{root: t.TempDir(), port: port, controlTLS: controlTLS, dataTLS: dataTLS, listener: listener, connections: make(map[net.Conn]bool), passive: make(map[net.Listener]bool)}
	f.workers.Add(1)
	go func() {
		defer f.workers.Done()
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			if !f.trackConnection(conn) {
				continue
			}
			f.workers.Add(1)
			go func() { defer f.workers.Done(); f.serve(conn) }()
		}
	}()
	t.Cleanup(func() {
		f.mu.Lock()
		f.closed = true
		_ = f.listener.Close()
		for conn := range f.connections {
			_ = conn.Close()
		}
		for passive := range f.passive {
			_ = passive.Close()
		}
		f.mu.Unlock()
		f.workers.Wait()
	})
	return f
}

func (f *ftpsFixture) trackConnection(conn net.Conn) bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.closed {
		_ = conn.Close()
		return false
	}
	f.connections[conn] = true
	return true
}

func (f *ftpsFixture) closeConnection(conn net.Conn) {
	_ = conn.Close()
	f.mu.Lock()
	delete(f.connections, conn)
	f.mu.Unlock()
}

func (f *ftpsFixture) closePassive(listener net.Listener) {
	_ = listener.Close()
	f.mu.Lock()
	delete(f.passive, listener)
	f.mu.Unlock()
}

func (f *ftpsFixture) localPath(name string) (string, error) {
	name = strings.TrimPrefix(name, "/")
	for _, segment := range strings.Split(name, "/") {
		if segment == ".." {
			return "", fmt.Errorf("path outside fixture")
		}
	}
	if strings.ContainsAny(name, "\x00\r\n") {
		return "", fmt.Errorf("invalid path")
	}
	return filepath.Join(f.root, filepath.FromSlash(name)), nil
}

func ftpsFacts(name string, info os.FileInfo) string {
	kind := "file"
	if info.IsDir() {
		kind = "dir"
	}
	return fmt.Sprintf("type=%s;size=%d;modify=%s; %s", kind, info.Size(), info.ModTime().UTC().Format("20060102150405"), name)
}

func (f *ftpsFixture) serve(raw net.Conn) {
	defer f.closeConnection(raw)
	conn := raw
	reader := bufio.NewReader(conn)
	reply := func(format string, args ...any) { _, _ = fmt.Fprintf(conn, format+"\r\n", args...) }
	reply("220 isolated explicit FTPS fixture")
	secure, loggedIn, protected := false, false, false
	var passive net.Listener
	defer func() {
		if passive != nil {
			f.closePassive(passive)
		}
	}()
	var renameSource string
	var offset int64
	for {
		_ = raw.SetDeadline(time.Now().Add(5 * time.Second))
		line, err := reader.ReadString('\n')
		if err != nil {
			return
		}
		command, argument, _ := strings.Cut(strings.TrimRight(line, "\r\n"), " ")
		command = strings.ToUpper(command)
		if command == "AUTH" {
			if secure || strings.ToUpper(argument) != "TLS" {
				reply("534 TLS required")
				continue
			}
			reply("234 begin TLS")
			tlsConn := tls.Server(raw, f.controlTLS)
			if err := tlsConn.Handshake(); err != nil {
				return
			}
			conn, reader, secure = tlsConn, bufio.NewReader(tlsConn), true
			f.controls.Add(1)
			if tlsConn.ConnectionState().ServerName == "localhost" {
				f.controlSNI.Add(1)
			}
			continue
		}
		if command == "QUIT" {
			reply("221 goodbye")
			return
		}
		if !secure {
			reply("534 AUTH TLS required before credentials")
			continue
		}
		switch command {
		case "USER":
			reply("331 password required")
		case "PASS":
			if argument != "fixture-only" {
				reply("530 login refused")
				continue
			}
			loggedIn = true
			reply("230 logged in")
		default:
			if !loggedIn {
				reply("530 login required")
				continue
			}
			switch command {
			case "FEAT":
				reply("211-Features\r\n MLST type*;size*;modify*;\r\n UTF8\r\n MDTM\r\n211 End")
			case "TYPE", "OPTS", "NOOP", "PBSZ":
				reply("200 OK")
			case "PROT":
				if argument != "P" {
					reply("534 encrypted data required")
					continue
				}
				protected = true
				f.protected.Add(1)
				reply("200 private data channel")
			case "PWD":
				reply("257 \"/\"")
			case "SYST":
				reply("215 UNIX Type: L8")
			case "CWD":
				reply("250 directory changed")
			case "EPSV", "PASV":
				if !protected {
					reply("534 PROT P required")
					continue
				}
				if passive != nil {
					f.closePassive(passive)
					passive = nil
				}
				listener, err := net.Listen("tcp4", "127.0.0.1:0")
				if err != nil {
					reply("425 passive unavailable")
					continue
				}
				f.mu.Lock()
				if f.closed {
					f.mu.Unlock()
					_ = listener.Close()
					return
				}
				f.passive[listener] = true
				f.mu.Unlock()
				passive = listener
				_ = listener.(*net.TCPListener).SetDeadline(time.Now().Add(3 * time.Second))
				port := listener.Addr().(*net.TCPAddr).Port
				if command == "EPSV" {
					reply("229 Entering Extended Passive Mode (|||%d|)", port)
				} else {
					reply("227 Entering Passive Mode (127,0,0,1,%d,%d)", port/256, port%256)
				}
			case "REST":
				parsed, err := strconv.ParseInt(argument, 10, 64)
				if err != nil || parsed < 0 {
					reply("501 invalid offset")
					continue
				}
				offset = parsed
				reply("350 restart accepted")
			case "MLST", "SIZE", "MDTM", "RNFR":
				path, err := f.localPath(argument)
				if err != nil {
					reply("550 invalid path")
					continue
				}
				info, err := os.Stat(path)
				if err != nil {
					reply("550 missing entry")
					continue
				}
				switch command {
				case "MLST":
					reply("250-Entry\r\n %s\r\n250 End", ftpsFacts(argument, info))
				case "SIZE":
					reply("213 %d", info.Size())
				case "MDTM":
					reply("213 %s", info.ModTime().UTC().Format("20060102150405"))
				case "RNFR":
					renameSource = path
					reply("350 rename pending")
				}
			case "RNTO", "DELE", "RMD", "MKD":
				path, err := f.localPath(argument)
				if err == nil {
					switch command {
					case "RNTO":
						if renameSource == "" {
							reply("503 RNFR required")
							continue
						}
						err = os.Rename(renameSource, path)
						renameSource = ""
					case "MKD":
						err = os.Mkdir(path, 0700)
					default:
						err = os.Remove(path)
					}
				}
				if err != nil {
					reply("550 action refused")
				} else if command == "MKD" {
					reply("257 directory created")
				} else {
					reply("250 action completed")
				}
			case "STOR", "RETR", "MLSD":
				path, err := f.localPath(argument)
				if err != nil || passive == nil || !protected {
					reply("425 protected passive channel required")
					continue
				}
				reply("150 opening encrypted data")
				data, err := passive.Accept()
				f.closePassive(passive)
				passive = nil
				if err != nil {
					reply("425 data unavailable")
					continue
				}
				if !f.trackConnection(data) {
					return
				}
				_ = data.SetDeadline(time.Now().Add(3 * time.Second))
				tlsData := tls.Server(data, f.dataTLS)
				if err := tlsData.HandshakeContext(context.Background()); err != nil {
					f.failedDataTLS.Add(1)
					f.closeConnection(data)
					reply("426 TLS data handshake refused")
					continue
				}
				if tlsData.ConnectionState().ServerName == "localhost" {
					f.dataSNI.Add(1)
				}
				switch command {
				case "STOR":
					file, openErr := os.Create(path)
					err = openErr
					if err == nil {
						_, err = io.Copy(file, tlsData)
						_ = file.Close()
					}
					if err == nil {
						f.uploads.Add(1)
					}
				case "RETR":
					file, openErr := os.Open(path)
					err = openErr
					if err == nil {
						_, err = file.Seek(offset, io.SeekStart)
						if err == nil {
							_, err = io.Copy(tlsData, file)
						}
						_ = file.Close()
					}
					if err == nil {
						f.downloads.Add(1)
					}
				case "MLSD":
					entries, readErr := os.ReadDir(path)
					err = readErr
					if err == nil {
						for _, entry := range entries {
							info, infoErr := entry.Info()
							if infoErr != nil {
								err = infoErr
								break
							}
							if _, err = fmt.Fprintf(tlsData, "%s\r\n", ftpsFacts(entry.Name(), info)); err != nil {
								break
							}
						}
					}
					if err == nil {
						f.listings.Add(1)
					}
				}
				offset = 0
				_ = tlsData.Close()
				f.closeConnection(data)
				if err != nil {
					reply("426 data transfer failed")
				} else {
					reply("226 transfer completed")
				}
			default:
				reply("502 command unavailable")
			}
		}
	}
}
