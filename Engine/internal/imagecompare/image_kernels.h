#ifndef HARBORLEAF_IMAGE_KERNELS_H
#define HARBORLEAF_IMAGE_KERNELS_H

#include <stddef.h>
#include <stdint.h>

typedef struct {
    const uint8_t *pixels;
    size_t length, stride;
} harborleaf_pixels;

typedef struct {
    size_t source_width, source_height, output_width, output_height;
} harborleaf_raster_size;

typedef struct {
    size_t count, min_x, min_y, max_x, max_y;
} harborleaf_difference;

enum {
    HARBORLEAF_NRGBA = 1,
    HARBORLEAF_RGBA = 2,
    HARBORLEAF_GRAY = 3,
};

// Pointers are borrowed for the call. A negative result requests the Go fallback.
int harborleaf_preview(harborleaf_pixels source, harborleaf_raster_size size,
                       uint8_t format, uint8_t *output, size_t output_length);

int harborleaf_difference_mask(harborleaf_pixels server, harborleaf_pixels local,
                               harborleaf_raster_size size, uint8_t format,
                               uint8_t *output, size_t output_length,
                               harborleaf_difference *difference);
#endif
