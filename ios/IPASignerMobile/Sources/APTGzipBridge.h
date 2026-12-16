#ifndef IPA_SIGNER_APT_GZIP_BRIDGE_H
#define IPA_SIGNER_APT_GZIP_BRIDGE_H
#include <stddef.h>
#include <stdint.h>

/*
 * Bounded gzip decoder for public APT Packages.gz indexes.
 * Returns 0 only on a complete single-member gzip stream with a valid CRC.
 * Output capacity is provided by the caller; no dynamic allocation or file I/O.
 */
int ips_apt_gzip_decode(const uint8_t *input, size_t input_size,
                        uint8_t *output, size_t output_capacity,
                        size_t *output_size);
/* Bounded gzip encoder for local DEB control archive staging. */
int ips_bounded_gzip_encode(const uint8_t *input, size_t input_size,
                            uint8_t *output, size_t output_capacity,
                            size_t *output_size);

#include "DebXzBridge.h"
#endif
