// Package imagecompare prepares metadata-free previews from the two reviewed files.
package imagecompare

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"image"
	"image/color"
	_ "image/jpeg"
	"image/png"
	"io"
	"math"

	"github.com/shirou/gopsutil/v4/mem"
)

const previewEdge = 768

type Side struct {
	PreviewPNG      string `json:"previewPNG"`
	Width           int    `json:"width"`
	Height          int    `json:"height"`
	Format          string `json:"format"`
	HasTransparency bool   `json:"hasTransparency"`
	ModifiedAt      int64  `json:"modifiedAt"`
	CapturedAt      string `json:"capturedAt,omitempty"`
	GeneratedAt     string `json:"generatedAt,omitempty"`
	SHA256          string `json:"sha256"`
}

type Bounds struct {
	X      int `json:"x"`
	Y      int `json:"y"`
	Width  int `json:"width"`
	Height int `json:"height"`
}

type Review struct {
	Server        Side    `json:"server"`
	Local         Side    `json:"local"`
	DifferencePNG string  `json:"differencePNG"`
	ChangedPixels int     `json:"changedPixels"`
	TotalPixels   int     `json:"totalPixels"`
	Compared      bool    `json:"compared"`
	ChangedBounds *Bounds `json:"changedBounds,omitempty"`
}

type raster struct {
	image         image.RGBA64Image
	orientation   int
	width, height int
}

func (r raster) at(x, y int) color.RGBA64 {
	switch r.orientation {
	case 2:
		x = r.width - 1 - x
	case 3:
		x, y = r.width-1-x, r.height-1-y
	case 4:
		y = r.height - 1 - y
	case 5:
		x, y = y, x
	case 6:
		x, y = y, r.width-1-x
	case 7:
		x, y = r.height-1-y, r.width-1-x
	case 8:
		x, y = r.height-1-y, x
	}
	return r.image.RGBA64At(x, y)
}

func decode(data io.ReadSeeker, modified int64) (raster, Side, error) {
	var r raster
	var side Side
	if _, err := data.Seek(0, io.SeekStart); err != nil {
		return r, side, err
	}
	cfg, format, err := image.DecodeConfig(data)
	if err != nil || (format != "png" && format != "jpeg") {
		return r, side, errors.New("expected a PNG or JPEG image")
	}
	// The native decoder needs a contiguous raster. Check actual available
	// memory before allocating it, regardless of the size of the source file.
	if cfg.Width <= 0 || cfg.Height <= 0 || uint64(cfg.Width) > math.MaxInt64/8/uint64(cfg.Height) {
		return r, side, errors.New("image dimensions cannot be represented")
	}
	pixelsNeeded := uint64(cfg.Width) * uint64(cfg.Height)
	if memory, err := mem.VirtualMemory(); err == nil && pixelsNeeded > memory.Available/16 {
		return r, side, errors.New("insufficient memory to decode the original raster")
	}
	meta := readMetadata(data, format)
	if meta.animated {
		return r, side, errors.New("animated PNG is not supported")
	}
	if _, err := data.Seek(0, io.SeekStart); err != nil {
		return r, side, err
	}
	hash := sha256.New()
	source, _, err := image.Decode(io.TeeReader(data, hash))
	if err != nil {
		return r, side, err
	}
	pixels, ok := source.(image.RGBA64Image)
	if !ok {
		return r, side, errors.New("unsupported image color model")
	}
	r = raster{pixels, meta.orientation, cfg.Width, cfg.Height}
	if r.orientation >= 5 && r.orientation <= 8 {
		r.width, r.height = r.height, r.width
	}
	// Decoders may stop after the image trailer. The identity covers all bytes.
	if _, err := io.Copy(hash, data); err != nil {
		return r, side, err
	}
	side = Side{Width: r.width, Height: r.height, Format: format, ModifiedAt: modified, CapturedAt: meta.captured, GeneratedAt: meta.generated, SHA256: hex.EncodeToString(hash.Sum(nil))}
	return r, side, nil
}

func previewSize(width, height int) (int, int) {
	edge := max(width, height)
	if edge <= previewEdge {
		return width, height
	}
	return max(1, (width*previewEdge+edge/2)/edge), max(1, (height*previewEdge+edge/2)/edge)
}

func preview(r raster) (*image.RGBA, bool) {
	w, h := previewSize(r.width, r.height)
	out := image.NewRGBA(image.Rect(0, 0, w, h))
	if transparent, rendered := renderNativePreview(r, out); rendered {
		return out, transparent
	}
	return out, renderGoPreview(r, out)
}

// Average premultiplied samples so a transparent edge retains its color on resize.
func renderGoPreview(r raster, out *image.RGBA) bool {
	w, h := out.Rect.Dx(), out.Rect.Dy()
	transparent := false
	for py := 0; py < h; py++ {
		y0, y1 := py*r.height/h, (py+1)*r.height/h
		for px := 0; px < w; px++ {
			x0, x1 := px*r.width/w, (px+1)*r.width/w
			var red, green, blue, alpha uint64
			for y := y0; y < y1; y++ {
				for x := x0; x < x1; x++ {
					c := r.at(x, y)
					red += uint64(c.R)
					green += uint64(c.G)
					blue += uint64(c.B)
					alpha += uint64(c.A)
				}
			}
			n := uint64((x1 - x0) * (y1 - y0))
			transparent = transparent || alpha < n*65535
			div := n * 257
			out.SetRGBA(px, py, color.RGBA{uint8((red + div/2) / div), uint8((green + div/2) / div), uint8((blue + div/2) / div), uint8((alpha + div/2) / div)})
		}
	}
	return transparent
}

func pngBase64(im image.Image) (string, error) {
	var buffer bytes.Buffer
	err := (&png.Encoder{CompressionLevel: png.BestSpeed}).Encode(&buffer, im)
	if err != nil {
		return "", err
	}
	return base64.StdEncoding.EncodeToString(buffer.Bytes()), nil
}

func makeSide(data io.ReadSeeker, modified int64) (raster, Side, error) {
	r, side, err := decode(data, modified)
	if err != nil {
		return r, side, err
	}
	small, transparent := preview(r)
	side.HasTransparency = transparent
	side.PreviewPNG, err = pngBase64(small)
	return r, side, err
}

// Compare one pair at a time so concurrent requests do not compete for raster memory.
var processing = make(chan struct{}, 1)

func Compare(server, local []byte, serverModified, localModified int64) (*Review, error) {
	return CompareReaders(bytes.NewReader(server), bytes.NewReader(local), serverModified, localModified)
}

func CompareReaders(server, local io.ReadSeeker, serverModified, localModified int64) (*Review, error) {
	select {
	case processing <- struct{}{}:
		defer func() { <-processing }()
	default:
		return nil, errors.New("another image comparison is in progress")
	}
	a, serverSide, err := makeSide(server, serverModified)
	if err != nil {
		return nil, err
	}
	b, localSide, err := makeSide(local, localModified)
	if err != nil {
		return nil, err
	}
	report := &Review{Server: serverSide, Local: localSide}
	if a.width != b.width || a.height != b.height {
		return report, nil
	}
	report.Compared = true
	report.TotalPixels = a.width * a.height
	w, h := previewSize(a.width, a.height)
	diff := image.NewPaletted(image.Rect(0, 0, w, h), color.Palette{color.RGBA{32, 44, 59, 255}, color.RGBA{255, 191, 59, 255}})
	changed, bounds, rendered := renderNativeDifference(a, b, diff)
	if !rendered {
		changed, bounds = renderGoDifference(a, b, diff)
	}
	report.ChangedPixels, report.ChangedBounds = changed, bounds
	report.DifferencePNG, err = pngBase64(diff)
	return report, err
}

func renderGoDifference(a, b raster, diff *image.Paletted) (int, *Bounds) {
	w, h := diff.Rect.Dx(), diff.Rect.Dy()
	changed := 0
	minX, minY, maxX, maxY := a.width, a.height, -1, -1
	for y := 0; y < a.height; y++ {
		for x := 0; x < a.width; x++ {
			if a.at(x, y) == b.at(x, y) {
				continue
			}
			changed++
			minX, minY = min(minX, x), min(minY, y)
			maxX, maxY = max(maxX, x), max(maxY, y)
			// Use the same partition as the preview. Preserve even a one-pixel change.
			diff.SetColorIndex(((x+1)*w-1)/a.width, ((y+1)*h-1)/a.height, 1)
		}
	}
	if changed == 0 {
		return 0, nil
	}
	return changed, &Bounds{minX, minY, maxX - minX + 1, maxY - minY + 1}
}
