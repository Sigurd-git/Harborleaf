package remote

import (
	"context"
	"crypto/x509"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/config/obscure"
)

// Fixed rclone FTP uses fshttp.NewTransport's process-wide sync.Once. Running
// each trust scenario in its own test child prevents a fixture CA from leaking
// into another test/backend or depending on whichever transport ran first.
func isolatedFTPSCase(t *testing.T, scenario string) bool {
	t.Helper()
	if os.Getenv("HARBORLEAF_FTPS_TEST_CHILD") == scenario {
		return true
	}
	executable, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	command := exec.CommandContext(ctx, executable, "-test.run=^"+strings.ReplaceAll(t.Name(), "/", "$/^")+"$", "-test.v")
	command.Env = append(os.Environ(), "HARBORLEAF_FTPS_TEST_CHILD="+scenario)
	output, err := command.CombinedOutput()
	if err != nil {
		t.Fatalf("isolated FTPS scenario %s: %v\n%s", scenario, err, output)
	}
	t.Log(strings.TrimSpace(string(output)))
	return false
}

func ftpsTestContext(t *testing.T, ca ftpsCA) context.Context {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	t.Cleanup(cancel)
	ctx, settings := fs.AddConfig(ctx)
	// Only this context's rclone transport receives the private test CA.
	settings.CaCert = []string{ca.file}
	settings.InsecureSkipVerify = false
	settings.LowLevelRetries = 1
	return ctx
}

func (f *ftpsFixture) config(t *testing.T) Config {
	t.Helper()
	password, err := obscure.Obscure("fixture-only")
	if err != nil {
		t.Fatal(err)
	}
	return Config{Kind: "ftp", Name: "isolated-explicit-ftps", Options: map[string]string{"host": "localhost", "port": f.port, "user": "fixture", "pass": password, "explicit_tls": "true"}}
}

func TestExplicitFTPSTrustedControlAndEncryptedData(t *testing.T) {
	if !isolatedFTPSCase(t, "trusted") {
		return
	}
	ca := newFTPSCA(t)
	serverTLS := ca.serverTLS(t, "localhost", false)
	f := newFTPSFixture(t, serverTLS, serverTLS)
	ctx := ftpsTestContext(t, ca)
	backend, err := New(ctx, f.config(t))
	if err != nil {
		t.Fatal(err)
	}
	defer backend.Close()
	if backend.Conditional() {
		t.Fatal("FTP advertised CAS")
	}
	first, err := backend.Put(WithOperationID(ctx, "ftps-create"), "payload.txt", strings.NewReader("initial"), 7, &Version{})
	if err != nil {
		t.Fatal(err)
	}
	if !first.Exists || first.Size != 7 {
		t.Fatalf("incomplete initial version: %+v", first)
	}
	content := "trusted encrypted replacement"
	version, err := backend.Put(WithOperationID(ctx, "ftps-overwrite"), "payload.txt", strings.NewReader(content), int64(len(content)), &first)
	if err != nil {
		t.Fatal(err)
	}
	if version.Size != int64(len(content)) {
		t.Fatalf("replacement version: %+v", version)
	}
	stream, err := backend.Open(ctx, "payload.txt", 8, 9)
	if err != nil {
		t.Fatal(err)
	}
	bytes, readErr := io.ReadAll(stream)
	closeErr := stream.Close()
	if readErr != nil || closeErr != nil || string(bytes) != "encrypted" {
		t.Fatalf("TLS range: bytes=%q read=%v close=%v", bytes, readErr, closeErr)
	}
	entries, err := backend.List(ctx, "")
	if err != nil || len(entries) != 1 || entries[0].Path != "payload.txt" {
		t.Fatalf("encrypted MLSD: %+v %v", entries, err)
	}
	if err := backend.Delete(ctx, "payload.txt", &version); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(f.root, "payload.txt")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("file not deleted: %v", err)
	}
	if err := backend.Close(); err != nil {
		t.Fatal(err)
	}
	if f.controls.Load() < 1 || f.protected.Load() != f.controls.Load() || f.controlSNI.Load() != f.controls.Load() {
		t.Fatalf("control AUTH TLS/PROT P/hostname: controls=%d PROT=%d SNI=%d", f.controls.Load(), f.protected.Load(), f.controlSNI.Load())
	}
	if f.uploads.Load() != 2 || f.downloads.Load() != 1 || f.listings.Load() < 1 || f.failedDataTLS.Load() != 0 {
		t.Fatalf("encrypted transfers: uploads=%d downloads=%d lists=%d failures=%d", f.uploads.Load(), f.downloads.Load(), f.listings.Load(), f.failedDataTLS.Load())
	}
	if f.dataSNI.Load() != f.uploads.Load()+f.downloads.Load()+f.listings.Load() {
		t.Fatal("data connections did not verify the configured hostname")
	}
	// Trust injection was local: a fresh fs context must not inherit the test CA.
	if len(fs.GetConfig(context.Background()).CaCert) != 0 || fs.GetConfig(context.Background()).InsecureSkipVerify {
		t.Fatal("test changed global CA/TLS configuration")
	}
	t.Logf("AUTH TLS controls=%d; PROT P encrypted STOR=%d RETR=%d MLSD=%d; hostname localhost on both channels", f.controls.Load(), f.uploads.Load(), f.downloads.Load(), f.listings.Load())
}

func TestExplicitFTPSRejectsInvalidControlCertificate(t *testing.T) {
	for _, kind := range []string{"untrusted-ca", "wrong-hostname", "expired"} {
		t.Run(kind, func(t *testing.T) {
			if !isolatedFTPSCase(t, "control-"+kind) {
				return
			}
			ca := newFTPSCA(t)
			trustedCA, signingCA, hostname := ca, ca, "localhost"
			if kind == "untrusted-ca" {
				signingCA = newFTPSCA(t)
			}
			if kind == "wrong-hostname" {
				hostname = "wrong.invalid"
			}
			serverTLS := signingCA.serverTLS(t, hostname, kind == "expired")
			f := newFTPSFixture(t, serverTLS, serverTLS)
			backend, err := New(ftpsTestContext(t, trustedCA), f.config(t))
			if backend != nil {
				_ = backend.Close()
			}
			if err == nil {
				t.Fatal("invalid control certificate was accepted")
			}
			assertFTPSCertificateError(t, kind, err)
			if f.protected.Load() != 0 || f.uploads.Load() != 0 {
				t.Fatal("credentials/data negotiation proceeded after rejected control TLS")
			}
		})
	}
}

func TestExplicitFTPSRejectsInvalidDataCertificatePreservesOriginal(t *testing.T) {
	for _, kind := range []string{"untrusted-ca", "wrong-hostname", "expired"} {
		t.Run(kind, func(t *testing.T) {
			if !isolatedFTPSCase(t, "data-"+kind) {
				return
			}
			ca := newFTPSCA(t)
			dataCA, hostname := ca, "localhost"
			if kind == "untrusted-ca" {
				dataCA = newFTPSCA(t)
			}
			if kind == "wrong-hostname" {
				hostname = "wrong.invalid"
			}
			f := newFTPSFixture(t, ca.serverTLS(t, "localhost", false), dataCA.serverTLS(t, hostname, kind == "expired"))
			if err := os.WriteFile(filepath.Join(f.root, "original.txt"), []byte("original"), 0600); err != nil {
				t.Fatal(err)
			}
			ctx := ftpsTestContext(t, ca)
			backend, err := New(ctx, f.config(t))
			if err != nil {
				t.Fatal(err)
			}
			defer backend.Close()
			before, err := backend.Stat(ctx, "original.txt")
			if err != nil {
				t.Fatal(err)
			}
			stream, openErr := backend.Open(ctx, "original.txt", 0, -1)
			var received []byte
			if openErr == nil {
				received, openErr = io.ReadAll(stream)
				closeErr := stream.Close()
				if openErr == nil {
					openErr = closeErr
				}
			}
			if openErr == nil || len(received) != 0 {
				t.Fatalf("untrusted TLS download disclosed bytes: count=%d err=%v", len(received), openErr)
			}
			assertFTPSCertificateError(t, kind, openErr)
			_, err = backend.Put(WithOperationID(ctx, "ftps-refused-data"), "original.txt", strings.NewReader("replacement"), 11, &before)
			if err == nil {
				t.Fatal("invalid data certificate accepted")
			}
			assertFTPSCertificateError(t, kind, err)
			assertFixtureBytes(t, f.root, "original.txt", []byte("original"))
			if f.uploads.Load() != 0 || f.downloads.Load() != 0 || f.failedDataTLS.Load() < 2 {
				t.Fatalf("invalid TLS data reached filesystem: uploads=%d downloads=%d handshake failures=%d", f.uploads.Load(), f.downloads.Load(), f.failedDataTLS.Load())
			}
		})
	}
}

func assertFTPSCertificateError(t *testing.T, kind string, err error) {
	t.Helper()
	var untrusted x509.UnknownAuthorityError
	var hostname x509.HostnameError
	var invalid x509.CertificateInvalidError
	valid := false
	switch kind {
	case "untrusted-ca":
		valid = errors.As(err, &untrusted)
	case "wrong-hostname":
		valid = errors.As(err, &hostname)
	case "expired":
		valid = errors.As(err, &invalid) && invalid.Reason == x509.Expired
	}
	if !valid {
		t.Fatalf("expected %s certificate rejection, got %T: %v", kind, err, err)
	}
}
