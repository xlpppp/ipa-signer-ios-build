#include "APTGzipBridge.h"
#include <limits.h>
#include <string.h>
#include <zlib.h>

int ips_apt_gzip_decode(const uint8_t *input, size_t input_size,
                        uint8_t *output, size_t output_capacity,
                        size_t *output_size) {
    if (output_size != NULL) *output_size = 0;
    if (input == NULL || output == NULL || output_size == NULL ||
        input_size < 18 || input_size > UINT_MAX ||
        output_capacity == 0 || output_capacity > UINT_MAX) return -1;
    z_stream stream;
    memset(&stream, 0, sizeof(stream));
    stream.next_in = (Bytef *)input;
    stream.avail_in = (uInt)input_size;
    stream.next_out = output;
    stream.avail_out = (uInt)output_capacity;
    if (inflateInit2(&stream, MAX_WBITS + 16) != Z_OK) return -2;
    int status = inflate(&stream, Z_FINISH);
    int result = (status == Z_STREAM_END && stream.avail_in == 0 &&
                  stream.total_out <= output_capacity) ? 0 : -3;
    if (result == 0) *output_size = (size_t)stream.total_out;
    inflateEnd(&stream);
    return result;
}

int ips_bounded_gzip_encode(const uint8_t *input, size_t input_size,
                            uint8_t *output, size_t output_capacity,
                            size_t *output_size) {
    if (output_size != NULL) *output_size = 0;
    if (input == NULL || output == NULL || output_size == NULL ||
        input_size == 0 || input_size > UINT_MAX ||
        output_capacity == 0 || output_capacity > UINT_MAX) return -1;
    z_stream stream;
    memset(&stream, 0, sizeof(stream));
    stream.next_in = (Bytef *)input;
    stream.avail_in = (uInt)input_size;
    stream.next_out = output;
    stream.avail_out = (uInt)output_capacity;
    if (deflateInit2(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED,
                     MAX_WBITS + 16, 8, Z_DEFAULT_STRATEGY) != Z_OK) return -2;
    int status = deflate(&stream, Z_FINISH);
    int result = (status == Z_STREAM_END && stream.avail_in == 0 &&
                  stream.total_out <= output_capacity) ? 0 : -3;
    if (result == 0) *output_size = (size_t)stream.total_out;
    deflateEnd(&stream);
    return result;
}
