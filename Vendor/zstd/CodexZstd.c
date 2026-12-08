#include "CodexZstd.h"
#include <errno.h>
#include <unistd.h>

#include "zstddeclib.inc"

int harborleaf_zstd_prefix(int fd, void *output, size_t capacity, size_t *written) {
    ZSTD_DCtx *decoder = ZSTD_createDCtx();
    if (decoder == NULL) {
        return -1;
    }

    // Bound decoder memory and compressed input even when the stream produces no text.
    size_t remaining = 4 * 1024 * 1024;
    unsigned char buffer[16 * 1024];
    ZSTD_inBuffer input = {buffer, 0, 0};
    ZSTD_outBuffer text = {output, capacity, 0};
    size_t next = 1;
    int status = -1;
    if (ZSTD_isError(ZSTD_DCtx_setParameter(decoder, ZSTD_d_windowLogMax, 26))) {
        goto done;
    }
    while (text.pos < capacity) {
        if (input.pos == input.size) {
            if (remaining == 0) {
                break;
            }
            size_t amount = remaining < sizeof(buffer) ? remaining : sizeof(buffer);
            ssize_t count;
            do {
                count = read(fd, buffer, amount);
            } while (count < 0 && errno == EINTR);
            if (count <= 0) {
                status = count == 0 && next == 0 ? 0 : -1;
                break;
            }
            input.size = (size_t)count;
            input.pos = 0;
            remaining -= input.size;
        }
        next = ZSTD_decompressStream(decoder, &text, &input);
        if (ZSTD_isError(next)) {
            goto done;
        }
    }
    if (text.pos == capacity) {
        status = 0;
    }

done:
    *written = text.pos;
    ZSTD_freeDCtx(decoder);
    return status;
}
