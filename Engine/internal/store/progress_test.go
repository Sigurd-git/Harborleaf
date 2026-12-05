package store_test

import (
	"bytes"
	"context"
	"encoding/hex"
	"io"
	"math"
	"strings"
	"testing"
	"time"
)

// The second-read barrier means Store has counted the first chunk before a
// test inspects Status, independent of goroutine scheduling speed.
type gatedDownload struct {
	reader *bytes.Reader
	gate   *uploadGate
	cutoff int
	read   int
	held   bool
	ctx    context.Context
}

func (r *gatedDownload) Read(data []byte) (int, error) {
	if r.read == r.cutoff && !r.held {
		r.held = true
		r.gate.entered <- nil
		select {
		case <-r.gate.release:
		case <-r.ctx.Done():
			return 0, r.ctx.Err()
		}
	}
	if r.read < r.cutoff && len(data) > r.cutoff-r.read {
		data = data[:r.cutoff-r.read]
	}
	count, err := r.reader.Read(data)
	r.read += count
	return count, err
}

func (*gatedDownload) Close() error { return nil }

func canonicalOperationID(value string) bool {
	if len(value) != 36 || value[8] != '-' || value[13] != '-' || value[18] != '-' || value[23] != '-' || value[14] != '4' || !strings.ContainsRune("89abAB", rune(value[19])) {
		return false
	}
	decoded, err := hex.DecodeString(strings.ReplaceAll(value, "-", ""))
	return err == nil && len(decoded) == 16
}

func TestStoreTransferProgressListsActiveDownloadAndUpload(t *testing.T) {
	b := newMemoryBackend(false)
	downloadData := strings.Repeat("d", 512<<10)
	b.seed("download.bin", downloadData, false)
	h := newStoreHarness(t, b)
	download := &uploadGate{entered: make(chan []byte, 1), release: make(chan struct{})}
	b.mu.Lock()
	b.downloadGate, b.downloadPath = download, "download.bin"
	b.mu.Unlock()
	t.Cleanup(download.unblock)
	type downloadResult struct {
		data []byte
		err  error
	}
	completed := make(chan downloadResult, 1)
	go func() {
		opened, err := h.store.Open("download.bin")
		if err != nil {
			completed <- downloadResult{err: err}
			return
		}
		data, err := io.ReadAll(opened)
		if closeErr := opened.Close(); err == nil {
			err = closeErr
		}
		completed <- downloadResult{data: data, err: err}
	}()
	select {
	case <-download.entered:
	case <-time.After(8 * time.Second):
		t.Fatal("download did not reach progress barrier")
	}
	status := requireStatus(t, h.store)
	if len(status.Transfers) != 1 || status.Transfers[0].Kind != "download" || status.Transfers[0].State != "downloading" || status.Transfers[0].Path != "download.bin" || status.Transfers[0].Size != int64(len(downloadData)) || status.Transfers[0].Bytes != int64(len(downloadData)/2) {
		t.Fatalf("active partial download missing/wrong in transfer list: %+v", status.Transfers)
	}
	if status.BytesTransferred != int64(len(downloadData)/2) {
		t.Fatalf("partial download byte counter = %d; want %d", status.BytesTransferred, len(downloadData)/2)
	}
	download.unblock()
	select {
	case result := <-completed:
		if result.err != nil || string(result.data) != downloadData {
			t.Fatalf("download completion: bytes=%d err=%v", len(result.data), result.err)
		}
	case <-time.After(8 * time.Second):
		t.Fatal("download did not complete after release")
	}
	status = requireStatus(t, h.store)
	if len(status.Transfers) != 0 || status.BytesTransferred != int64(len(downloadData)) {
		t.Fatalf("completed download retained a transfer or counted twice: %+v", status)
	}

	uploadData := strings.Repeat("u", 64<<10)
	requireWrite(t, h.store, "upload.bin", uploadData)
	upload := &uploadGate{entered: make(chan []byte, 1), release: make(chan struct{})}
	b.mu.Lock()
	b.gate, b.gatePath = upload, "upload.bin"
	b.mu.Unlock()
	t.Cleanup(upload.unblock)
	h.replay()
	select {
	case data := <-upload.entered:
		if string(data) != uploadData {
			t.Fatal("upload snapshot payload changed")
		}
	case <-time.After(8 * time.Second):
		t.Fatal("upload did not reach progress barrier")
	}
	status = requireStatus(t, h.store)
	expectedBytes := int64(len(downloadData) + len(uploadData))
	if status.Uploading != 1 || len(status.Transfers) != 1 || status.Transfers[0].Kind != "upload" || status.Transfers[0].State != "uploading" || status.Transfers[0].Path != "upload.bin" || status.Transfers[0].Bytes != int64(len(uploadData)) || status.Transfers[0].Size != int64(len(uploadData)) || status.BytesTransferred != expectedBytes {
		t.Fatalf("active upload progress/counter incorrect: %+v", status)
	}
	if status.Speed < 0 || math.IsNaN(status.Speed) || math.IsInf(status.Speed, 0) {
		t.Fatalf("invalid progress speed: %v", status.Speed)
	}
	upload.unblock()
	status = requireSettled(t, h.store)
	if len(status.Transfers) != 0 || status.BytesTransferred != expectedBytes {
		t.Fatalf("completed upload retained a transfer or counted twice: %+v", status)
	}
	requireRemote(t, b, "upload.bin", uploadData)
}
