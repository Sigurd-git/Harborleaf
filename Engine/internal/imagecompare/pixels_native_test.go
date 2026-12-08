//go:build harborleaf_rust && cgo && (((darwin || linux) && (amd64 || arm64)) || (windows && amd64))

package imagecompare

import (
	"bytes"
	"image"
	"image/color"
	"reflect"
	"testing"
)

func TestRustRasterMatchesGo(t *testing.T) {
	const width, height = 1031, 17
	// Keep stride padding to verify the native kernel treats only visible pixels as image data.
	rect := image.Rect(0, 0, width+9, height)
	bounds := image.Rect(0, 0, width, height)
	for _, format := range []string{"non-premultiplied", "premultiplied", "gray"} {
		t.Run(format, func(t *testing.T) {
			var a, b image.RGBA64Image
			switch format {
			case "non-premultiplied":
				left := image.NewNRGBA(rect).SubImage(bounds).(*image.NRGBA)
				right := image.NewNRGBA(rect).SubImage(bounds).(*image.NRGBA)
				for i := range left.Pix {
					left.Pix[i] = byte(i * 11)
					right.Pix[i] = byte(i * 11)
				}
				// Distinct hidden RGB values have the same premultiplied color.
				left.SetNRGBA(10, 3, color.NRGBA{R: 11})
				right.SetNRGBA(10, 3, color.NRGBA{R: 211})
				right.SetNRGBA(width-1, height-1, color.NRGBA{G: 17, A: 1})
				a, b = left, right
			case "premultiplied":
				left := image.NewRGBA(rect).SubImage(bounds).(*image.RGBA)
				right := image.NewRGBA(rect).SubImage(bounds).(*image.RGBA)
				for y := range height {
					for x := range width {
						c := color.RGBA{R: byte(x * 3), G: byte(y * 13), B: byte(x * y), A: 255}
						left.SetRGBA(x, y, c)
						right.SetRGBA(x, y, c)
					}
				}
				right.SetRGBA(width-1, height-1, color.RGBA{B: 17, A: 52})
				a, b = left, right
			case "gray":
				left := image.NewGray(rect).SubImage(bounds).(*image.Gray)
				right := image.NewGray(rect).SubImage(bounds).(*image.Gray)
				for i := range left.Pix {
					left.Pix[i] = byte(i * 11)
					right.Pix[i] = byte(i * 11)
				}
				right.Pix[0] = 255
				a, b = left, right
			}
			A, B := raster{a, 1, width, height}, raster{b, 1, width, height}
			w, h := previewSize(width, height)
			previewBounds := image.Rect(0, 0, w, h)
			for _, imageRaster := range []raster{A, B} {
				goPreview, rustPreview := image.NewRGBA(previewBounds), image.NewRGBA(previewBounds)
				goTransparency := renderGoPreview(imageRaster, goPreview)
				rustTransparency, rendered := renderNativePreview(imageRaster, rustPreview)
				if !rendered || goTransparency != rustTransparency || !bytes.Equal(goPreview.Pix, rustPreview.Pix) {
					t.Fatal("Rust preview differs from Go")
				}
			}
			palette := color.Palette{color.Black, color.White}
			goMask, rustMask := image.NewPaletted(previewBounds, palette), image.NewPaletted(previewBounds, palette)
			goCount, goBounds := renderGoDifference(A, B, goMask)
			rustCount, rustBounds, rendered := renderNativeDifference(A, B, rustMask)
			if !rendered || goCount != rustCount || !reflect.DeepEqual(goBounds, rustBounds) || !bytes.Equal(goMask.Pix, rustMask.Pix) {
				t.Fatalf("Rust mask differs from Go: Go %d %v, Rust %d %v", goCount, goBounds, rustCount, rustBounds)
			}
		})
	}
}
