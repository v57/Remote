#pragma once
#include <stddef.h>
#include <stdint.h>

/// dst[i] ^= row[src[i]] for i < n: one Reed-Solomon row operation, where `row` is the 256-entry multiplication
/// table of the coefficient. In C so it stays fast in unoptimized (Debug) builds, where the Swift loop is ~250x slower.
void rmp_gf_mul_add(uint8_t *dst, const uint8_t *src, const uint8_t *row, size_t n);

/// dst[i] ^= src[i] for i < n.
void rmp_xor(uint8_t *dst, const uint8_t *src, size_t n);
