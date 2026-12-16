#include "DebXzBridge.h"
#include <string.h>
#ifdef __APPLE__
#include <compression.h>
#else
#include <lzma.h>
#endif

int ips_xz_decode(const uint8_t *src, size_t source_size,
                  uint8_t *dest, size_t dest_cap, size_t *written) {
    if (!src || !dest || !written || source_size == 0 || source_size > 4000000 ||
        dest_cap == 0 || dest_cap > 16777217) return 1;
    *written = 0;
#ifdef __APPLE__
    // Apple COMPRESSION_LZMA operates on XZ/LZMA2 container data.
    size_t result = compression_decode_buffer(dest, dest_cap, src, source_size,
                                               NULL, COMPRESSION_LZMA);
    if (result == 0 || result >= dest_cap) return 2;
    *written = result;
    return 0;
#else
    lzma_stream stream = LZMA_STREAM_INIT;
    if (lzma_stream_decoder(&stream, 64U * 1024U * 1024U, LZMA_CONCATENATED) != LZMA_OK)
        return 3;
    stream.next_in = src;
    stream.avail_in = source_size;
    stream.next_out = dest;
    stream.avail_out = dest_cap;
    lzma_ret result = LZMA_OK;
    for (unsigned int tries = 0; tries < 32 && result == LZMA_OK; ++tries)
        result = lzma_code(&stream, LZMA_FINISH);
    if (result != LZMA_STREAM_END || stream.avail_in != 0 || stream.avail_out == 0) {
        lzma_end(&stream);
        return 4;
    }
    *written = dest_cap - stream.avail_out;
    lzma_end(&stream);
    return 0;
#endif
}

int ips_xz_encode(const uint8_t *src, size_t source_size,
                  uint8_t *dest, size_t dest_cap, size_t *written) {
    if (!src || !dest || !written || source_size == 0 || source_size > 16777216 ||
        dest_cap == 0 || dest_cap > 4000000) return 1;
    *written = 0;
#ifdef __APPLE__
    size_t result = compression_encode_buffer(dest, dest_cap, src, source_size,
                                               NULL, COMPRESSION_LZMA);
    if (result == 0 || result >= dest_cap) return 2;
    *written = result;
    return 0;
#else
    size_t position = 0;
    lzma_ret result = lzma_easy_buffer_encode(6, LZMA_CHECK_CRC64, NULL,
                                             src, source_size, dest, &position, dest_cap);
    if (result != LZMA_OK || position == 0 || position >= dest_cap) return 2;
    *written = position;
    return 0;
#endif
}
