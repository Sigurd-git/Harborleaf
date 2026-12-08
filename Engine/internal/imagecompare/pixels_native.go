//go:build harborleaf_rust && cgo && (((darwin || linux) && (amd64 || arm64)) || (windows && amd64))

package imagecompare

/*
#cgo LDFLAGS: -lharborleaf_image_kernels
#cgo linux LDFLAGS: -ldl -lpthread -lm
#cgo darwin LDFLAGS: -liconv -lSystem -lc -lm
#include "image_kernels.h"
*/
import "C"

import (
	"image"
	"unsafe"
)

func nativePixels(r raster) (C.harborleaf_pixels, C.uint8_t) {
	if (r.orientation != 0 && r.orientation != 1) || r.image.Bounds() != image.Rect(0, 0, r.width, r.height) {
		return C.harborleaf_pixels{}, 0
	}
	var pixels []uint8
	var stride int
	var format C.uint8_t
	switch value := r.image.(type) {
	case *image.NRGBA:
		pixels, stride, format = value.Pix, value.Stride, C.HARBORLEAF_NRGBA
	case *image.RGBA:
		pixels, stride, format = value.Pix, value.Stride, C.HARBORLEAF_RGBA
	case *image.Gray:
		pixels, stride, format = value.Pix, value.Stride, C.HARBORLEAF_GRAY
	}
	return C.harborleaf_pixels{pixels: (*C.uint8_t)(unsafe.SliceData(pixels)), length: C.size_t(len(pixels)), stride: C.size_t(stride)}, format
}

func nativeSize(r raster, output image.Rectangle) C.harborleaf_raster_size {
	return C.harborleaf_raster_size{
		source_width: C.size_t(r.width), source_height: C.size_t(r.height),
		output_width: C.size_t(output.Dx()), output_height: C.size_t(output.Dy()),
	}
}

func renderNativePreview(r raster, output *image.RGBA) (transparent, rendered bool) {
	input, format := nativePixels(r)
	if format == 0 {
		return false, false
	}
	result := C.harborleaf_preview(input, nativeSize(r, output.Bounds()), format,
		(*C.uint8_t)(unsafe.SliceData(output.Pix)), C.size_t(len(output.Pix)))
	return result == 1, result >= 0
}

func renderNativeDifference(a, b raster, output *image.Paletted) (changed int, bounds *Bounds, rendered bool) {
	server, format := nativePixels(a)
	local, localFormat := nativePixels(b)
	if format == 0 || format != localFormat {
		return 0, nil, false
	}
	var result C.harborleaf_difference
	status := C.harborleaf_difference_mask(server, local, nativeSize(a, output.Bounds()), format,
		(*C.uint8_t)(unsafe.SliceData(output.Pix)), C.size_t(len(output.Pix)), &result)
	if status < 0 {
		return 0, nil, false
	}
	if result.count > 0 {
		bounds = &Bounds{
			int(result.min_x), int(result.min_y),
			int(result.max_x-result.min_x) + 1, int(result.max_y-result.min_y) + 1,
		}
	}
	return int(result.count), bounds, true
}
