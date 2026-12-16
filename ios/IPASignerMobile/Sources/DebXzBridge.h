#ifndef IPS_DEB_XZ_BRIDGE_H
#define IPS_DEB_XZ_BRIDGE_H
#include <stddef.h>
#include <stdint.h>
// 0=complete valid XZ, all input consumed, output fits cap; nonzero=STOP.
int ips_xz_decode(const uint8_t *src, size_t source_size,
                  uint8_t *dest, size_t dest_cap, size_t *written);
int ips_xz_encode(const uint8_t *src, size_t source_size,
                  uint8_t *dest, size_t dest_cap, size_t *written);
#endif
