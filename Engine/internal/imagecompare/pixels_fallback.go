//go:build !harborleaf_rust || !cgo || !(((darwin || linux) && (amd64 || arm64)) || (windows && amd64))

package imagecompare

import "image"

func renderNativePreview(raster, *image.RGBA) (transparent, rendered bool) {
	return false, false
}

func renderNativeDifference(raster, raster, *image.Paletted) (changed int, bounds *Bounds, rendered bool) {
	return 0, nil, false
}
