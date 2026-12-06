package imagecompare

import (
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"hash/crc32"
	"image"
	"image/color"
	"image/jpeg"
	"image/png"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func asPNG(t *testing.T, img image.Image) []byte {
	t.Helper()
	var b bytes.Buffer
	if err := png.Encode(&b, img); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func addPNGChunk(data []byte, kind string, value []byte) []byte {
	chunk := make([]byte, 12+len(value))
	binary.BigEndian.PutUint32(chunk, uint32(len(value)))
	copy(chunk[4:], kind)
	copy(chunk[8:], value)
	binary.BigEndian.PutUint32(chunk[8+len(value):], crc32.ChecksumIEEE(chunk[4:8+len(value)]))
	// Insert immediately after IHDR.
	return bytes.Join([][]byte{data[:33], chunk, data[33:]}, nil)
}

func TestTinyChangeSurvivesPreviewReduction(t *testing.T) {
	im := image.NewNRGBA64(image.Rect(0, 0, 2000, 4))
	server := asPNG(t, im)
	im.SetNRGBA64(1981, 3, color.NRGBA64{R: 1, A: 65535})
	local := asPNG(t, im)
	r, err := Compare(server, local, 17, 12)
	if err != nil {
		t.Fatal(err)
	}
	if !r.Compared || r.ChangedPixels != 1 || r.TotalPixels != 8000 || *r.ChangedBounds != (Bounds{1981, 3, 1, 1}) || !r.Local.HasTransparency {
		t.Fatalf("incorrect sample evidence: %v", r.ChangedBounds)
	}
	b, err := base64.StdEncoding.DecodeString(r.DifferencePNG)
	if err != nil {
		t.Fatal(err)
	}
	mask, err := png.Decode(bytes.NewReader(b))
	if err != nil {
		t.Fatal(err)
	}
	if mask.Bounds().Dx() != previewEdge {
		t.Fatalf("mask width %d", mask.Bounds().Dx())
	}
	x := ((1981+1)*previewEdge - 1) / 2000
	red, _, _, _ := mask.At(x, mask.Bounds().Dy()-1).RGBA()
	if red != 65535 {
		t.Fatal("mask lost a change smaller than one preview pixel")
	}
}

func TestMetadataOnlyAndUnknownTime(t *testing.T) {
	raw := asPNG(t, image.NewGray(image.Rect(0, 0, 5, 2)))
	local := addPNGChunk(raw, "tEXt", []byte("Creation Time\x002025-03-02T03:04:05+08:00"))
	local = addPNGChunk(local, "tEXt", []byte("Comment\x00private note"))
	r, err := Compare(raw, local, 0, 123)
	if err != nil {
		t.Fatal(err)
	}
	if !r.Compared || r.ChangedPixels != 0 || r.ChangedBounds != nil || r.Server.SHA256 == r.Local.SHA256 || r.Server.PreviewPNG != r.Local.PreviewPNG {
		t.Fatal("metadata-only change misclassified")
	}
	if r.Server.GeneratedAt != "" || r.Local.GeneratedAt != "2025-03-02 03:04:05 +08:00 (PNG Creation Time)" || r.Server.ModifiedAt != 0 || r.Local.ModifiedAt != 123 {
		t.Fatal("time or provenance incorrect")
	}
	decoded, _ := base64.StdEncoding.DecodeString(r.Local.PreviewPNG)
	if bytes.Contains(decoded, []byte("private note")) || bytes.Contains(decoded, []byte("Creation Time")) {
		t.Fatal("preview leaked metadata")
	}
	if got := metadataDate("2025:03:02 03:04:05", "EXIF DateTimeOriginal"); got != "2025-03-02 03:04:05 (EXIF DateTimeOriginal)" {
		t.Fatal("inferred a timezone", got)
	}
}

func TestJPEGOrientationAndXMP(t *testing.T) {
	original := image.NewRGBA(image.Rect(0, 0, 6, 3))
	var jpegBuf bytes.Buffer
	if err := jpeg.Encode(&jpegBuf, original, nil); err != nil {
		t.Fatal(err)
	}
	raw := jpegBuf.Bytes()
	var tiff = []byte{'I', 'I', 42, 0, 8, 0, 0, 0, 1, 0, 0x12, 1, 3, 0, 1, 0, 0, 0, 6, 0, 0, 0, 0, 0, 0, 0}
	withAPP1 := func(data, payload []byte) []byte {
		n := len(payload) + 2
		head := []byte{0xff, 0xe1, byte(n >> 8), byte(n)}
		return bytes.Join([][]byte{data[:2], head, payload, data[2:]}, nil)
	}
	withExif := withAPP1(raw, append([]byte("Exif\x00\x00"), tiff...))
	withBoth := withAPP1(withExif, []byte("http://ns.adobe.com/xap/1.0/\x00"+`<r xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:CreateDate="2024-03-01T07:00:00Z"/>`))
	r, err := Compare(raw, withBoth, 9, 8)
	if err != nil {
		t.Fatal(err)
	}
	if r.Compared || r.DifferencePNG != "" || r.Server.Width != 6 || r.Local.Width != 3 || r.Local.Height != 6 || !strings.Contains(r.Local.GeneratedAt, "XMP CreateDate") {
		t.Fatal("different oriented extents must not be aligned")
	}
}

func TestRejectsAnimatedOrBrokenImage(t *testing.T) {
	data := asPNG(t, image.NewGray(image.Rect(0, 0, 2, 2)))
	for _, bad := range [][]byte{addPNGChunk(data, "acTL", []byte{0, 0, 0, 2, 0, 0, 0, 0}), data[:30], []byte("text")} {
		if _, err := Compare(data, bad, 0, 0); err == nil {
			t.Fatal("invalid or animated input accepted as still image")
		}
	}
}

func TestLargeOriginalComparedAtFullResolution(t *testing.T) {
	// The source is over 24 MiB and the raster exceeds 24 megapixels.
	const width, height = 5001, 4800
	im := image.NewGray(image.Rect(0, 0, width, height))
	raw := asPNG(t, im)
	file, err := os.Create(filepath.Join(t.TempDir(), "camera.png"))
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	write := func(w io.Writer, data []byte) {
		t.Helper()
		if _, err := w.Write(data); err != nil {
			t.Fatal(err)
		}
	}
	write(file, raw[:33])
	const blocks = 100
	block := make([]byte, 256<<10)
	if err := binary.Write(file, binary.BigEndian, uint32(len(block)*blocks)); err != nil {
		t.Fatal(err)
	}
	crc := crc32.NewIEEE()
	chunk := io.MultiWriter(file, crc)
	write(chunk, []byte("teSt"))
	for i := 0; i < blocks; i++ {
		write(chunk, block)
	}
	if err := binary.Write(file, binary.BigEndian, crc.Sum32()); err != nil {
		t.Fatal(err)
	}
	write(file, raw[33:])

	im.SetGray(width-1, height-1, color.Gray{Y: 1})
	r, err := CompareReaders(file, bytes.NewReader(asPNG(t, im)), 17, 18)
	if err != nil {
		t.Fatal(err)
	}
	if r.TotalPixels != width*height || r.ChangedPixels != 1 || r.ChangedBounds == nil || r.ChangedBounds.X != width-1 || r.ChangedBounds.Y != height-1 {
		t.Fatal("incomplete comparison", r.TotalPixels, r.ChangedBounds)
	}
}
