#![cfg_attr(all(windows, not(test)), no_std)]

use core::slice;

// The Windows library links into the Go executable with Zig's C runtime.
// No Rust allocator, threads, or exception unwinder are needed by the kernels.
#[cfg(all(windows, not(test)))]
unsafe extern "C" {
    fn abort() -> !;
}

#[cfg(all(windows, not(test)))]
#[panic_handler]
fn abort_on_panic(_: &core::panic::PanicInfo<'_>) -> ! {
    unsafe { abort() }
}

// The distributed core library still references this symbol in its Windows
// exception table. Native image comparisons cannot unwind into cgo.
#[cfg(all(windows, not(test)))]
#[unsafe(export_name = "rust_eh_personality")]
extern "C" fn abort_on_unwind() -> ! {
    unsafe { abort() }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Pixels {
    pixels: *const u8,
    length: usize,
    stride: usize,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct RasterSize {
    source_width: usize,
    source_height: usize,
    output_width: usize,
    output_height: usize,
}

#[repr(C)]
pub struct Difference {
    count: usize,
    min_x: usize,
    min_y: usize,
    max_x: usize,
    max_y: usize,
}

const NRGBA: u8 = 1;
const RGBA: u8 = 2;
const GRAY: u8 = 3;

impl RasterSize {
    fn valid(self) -> bool {
        self.output_width > 0
            && self.output_height > 0
            && self.output_width <= self.source_width
            && self.output_height <= self.source_height
            && self.source_width.checked_mul(self.source_height).is_some()
            && self.source_width.checked_mul(self.output_width).is_some()
            && self.source_height.checked_mul(self.output_height).is_some()
            && self
                .source_width
                .checked_mul(self.source_height)
                .and_then(|pixels| (pixels as u64).checked_mul(65_664))
                .is_some()
    }
}

fn channels(format: u8) -> Option<usize> {
    match format {
        NRGBA | RGBA => Some(4),
        GRAY => Some(1),
        _ => None,
    }
}

impl Pixels {
    // The caller keeps the underlying bytes alive for the entire native call.
    unsafe fn view<'a>(self, size: RasterSize, channels: usize) -> Option<&'a [u8]> {
        let row = size.source_width.checked_mul(channels)?;
        let needed = self
            .stride
            .checked_mul(size.source_height - 1)?
            .checked_add(row)?;
        if self.pixels.is_null()
            || self.stride < row
            || self.length < needed
            || needed > isize::MAX as usize
        {
            return None;
        }
        Some(unsafe { slice::from_raw_parts(self.pixels, needed) })
    }
}

unsafe fn output_view<'a>(
    output: *mut u8,
    length: usize,
    size: RasterSize,
    channels: usize,
) -> Option<&'a mut [u8]> {
    let needed = size
        .output_width
        .checked_mul(size.output_height)?
        .checked_mul(channels)?;
    if output.is_null() || length < needed || needed > isize::MAX as usize {
        return None;
    }
    Some(unsafe { slice::from_raw_parts_mut(output, needed) })
}

#[inline]
fn samples<const CHANNELS: usize, const PREMULTIPLY: bool>(pix: &[u8]) -> [u64; 4] {
    let red = u64::from(pix[0]) * 257;
    if CHANNELS == 1 {
        return [red, red, red, 65_535];
    }
    let green = u64::from(pix[1]) * 257;
    let blue = u64::from(pix[2]) * 257;
    let alpha = u64::from(pix[3]);
    if PREMULTIPLY {
        return [
            red * alpha / 255,
            green * alpha / 255,
            blue * alpha / 255,
            alpha * 257,
        ];
    }
    [red, green, blue, alpha * 257]
}

fn preview<const CHANNELS: usize, const PREMULTIPLY: bool>(
    source: &[u8],
    stride: usize,
    size: RasterSize,
    output: &mut [u8],
) -> bool {
    let mut transparent = false;
    for (py, output_row) in output.chunks_exact_mut(size.output_width * 4).enumerate() {
        let y0 = py * size.source_height / size.output_height;
        let y1 = (py + 1) * size.source_height / size.output_height;
        for (px, output_pixel) in output_row.chunks_exact_mut(4).enumerate() {
            let x0 = px * size.source_width / size.output_width;
            let x1 = (px + 1) * size.source_width / size.output_width;
            let mut total = [0; 4];
            for y in y0..y1 {
                let row = y * stride;
                let pixels = &source[row + x0 * CHANNELS..row + x1 * CHANNELS];
                for pixel in pixels.chunks_exact(CHANNELS) {
                    let sample = samples::<CHANNELS, PREMULTIPLY>(pixel);
                    for (channel, value) in total.iter_mut().zip(sample) {
                        *channel += value;
                    }
                }
            }
            let count = ((y1 - y0) * (x1 - x0)) as u64;
            transparent |= total[3] < count * 65_535;
            let divisor = count * 257;
            for (channel, value) in output_pixel.iter_mut().zip(total) {
                *channel = ((value + divisor / 2) / divisor) as u8;
            }
        }
    }
    transparent
}

fn difference<const CHANNELS: usize, const PREMULTIPLY: bool>(
    server: &[u8],
    server_stride: usize,
    local: &[u8],
    local_stride: usize,
    size: RasterSize,
    output: &mut [u8],
) -> Difference {
    let mut result = Difference {
        count: 0,
        min_x: size.source_width,
        min_y: size.source_height,
        max_x: 0,
        max_y: 0,
    };
    let row_bytes = size.source_width * CHANNELS;
    for y in 0..size.source_height {
        let a = &server[y * server_stride..y * server_stride + row_bytes];
        let b = &local[y * local_stride..y * local_stride + row_bytes];
        if a == b {
            continue;
        }
        let out_row = (((y + 1) * size.output_height - 1) / size.source_height) * size.output_width;
        for (x, (a, b)) in a
            .chunks_exact(CHANNELS)
            .zip(b.chunks_exact(CHANNELS))
            .enumerate()
        {
            if a == b
                || (PREMULTIPLY && samples::<CHANNELS, true>(a) == samples::<CHANNELS, true>(b))
            {
                continue;
            }
            result.count += 1;
            result.min_x = result.min_x.min(x);
            result.min_y = result.min_y.min(y);
            result.max_x = result.max_x.max(x);
            result.max_y = result.max_y.max(y);
            let out_x = ((x + 1) * size.output_width - 1) / size.source_width;
            output[out_row + out_x] = 1;
        }
    }
    result
}

/// # Safety
/// Inputs and output must be valid for the stated lengths, and output may not alias inputs.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn harborleaf_preview(
    source: Pixels,
    size: RasterSize,
    format: u8,
    output: *mut u8,
    output_length: usize,
) -> i32 {
    if !size.valid() {
        return -1;
    }
    let Some(channels) = channels(format) else {
        return -1;
    };
    let Some(bytes) = (unsafe { source.view(size, channels) }) else {
        return -1;
    };
    let Some(output) = (unsafe { output_view(output, output_length, size, 4) }) else {
        return -1;
    };
    let transparent = match format {
        NRGBA => preview::<4, true>(bytes, source.stride, size, output),
        RGBA => preview::<4, false>(bytes, source.stride, size, output),
        GRAY => preview::<1, false>(bytes, source.stride, size, output),
        _ => return -1,
    };
    i32::from(transparent)
}

/// # Safety
/// Inputs and outputs must be valid for the stated lengths, and outputs must not alias any other argument.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn harborleaf_difference_mask(
    server: Pixels,
    local: Pixels,
    size: RasterSize,
    format: u8,
    output: *mut u8,
    output_length: usize,
    result: *mut Difference,
) -> i32 {
    if !size.valid() || result.is_null() {
        return -1;
    }
    let Some(channels) = channels(format) else {
        return -1;
    };
    let Some(server_bytes) = (unsafe { server.view(size, channels) }) else {
        return -1;
    };
    let Some(local_bytes) = (unsafe { local.view(size, channels) }) else {
        return -1;
    };
    let Some(output) = (unsafe { output_view(output, output_length, size, 1) }) else {
        return -1;
    };
    let diff = match format {
        NRGBA => difference::<4, true>(
            server_bytes,
            server.stride,
            local_bytes,
            local.stride,
            size,
            output,
        ),
        RGBA => difference::<4, false>(
            server_bytes,
            server.stride,
            local_bytes,
            local.stride,
            size,
            output,
        ),
        GRAY => difference::<1, false>(
            server_bytes,
            server.stride,
            local_bytes,
            local.stride,
            size,
            output,
        ),
        _ => return -1,
    };
    unsafe { result.write(diff) };
    0
}
