// BGRA → NV12 for the encoder (the same conversion as the Windows host's).
#ifdef __linux__
#include "CRemoteLinux.h"
#include <stddef.h>

static inline uint8_t Clamp(int v) { return (uint8_t)(v < 0 ? 0 : v > 255 ? 255 : v); }

void rl_bgra_to_nv12(const uint8_t *bgra, int32_t stride, int32_t sourceWidth, int32_t sourceHeight, uint8_t *nv12,
                     int32_t width, int32_t height) {
  uint8_t *luma = nv12;
  uint8_t *chroma = nv12 + (size_t)width * height;
  for (int32_t y = 0; y < height; y++) {
    const uint8_t *row = bgra + (size_t)((int64_t)y * sourceHeight / height) * stride;
    for (int32_t x = 0; x < width; x++) {
      const uint8_t *p = row + (size_t)((int64_t)x * sourceWidth / width) * 4;
      luma[(size_t)y * width + x] = Clamp(((66 * p[2] + 129 * p[1] + 25 * p[0] + 128) >> 8) + 16);
    }
  }
  for (int32_t y = 0; y < height / 2; y++) {
    for (int32_t x = 0; x < width / 2; x++) {
      int r = 0, g = 0, b = 0;
      for (int dy = 0; dy < 2; dy++) {
        const uint8_t *row = bgra + (size_t)((int64_t)(y * 2 + dy) * sourceHeight / height) * stride;
        for (int dx = 0; dx < 2; dx++) {
          const uint8_t *p = row + (size_t)((int64_t)(x * 2 + dx) * sourceWidth / width) * 4;
          b += p[0];
          g += p[1];
          r += p[2];
        }
      }
      r /= 4;
      g /= 4;
      b /= 4;
      chroma[(size_t)y * width + x * 2] = Clamp(((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128);
      chroma[(size_t)y * width + x * 2 + 1] = Clamp(((112 * r - 94 * g - 18 * b + 128) >> 8) + 128);
    }
  }
}
#endif
