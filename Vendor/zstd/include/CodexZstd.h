#ifndef HARBORLEAF_CODEX_ZSTD_H
#define HARBORLEAF_CODEX_ZSTD_H

#include <stddef.h>

int harborleaf_zstd_prefix(int fd, void *output, size_t capacity, size_t *written);

#endif
