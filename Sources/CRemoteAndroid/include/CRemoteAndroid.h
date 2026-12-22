// The Android viewer's video decoder: MediaCodec drawing straight into a native window.
#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __ANDROID__

#ifdef __cplusplus
extern "C" {
#endif

typedef struct RAVideoDecoder RAVideoDecoder;

/// A frame went to the window (called on the decoder's own thread): its time as `ra_decoder_decode` got it, and the
/// picture's size.
typedef void (*RAFrameShown)(void *context, int64_t time, int32_t width, int32_t height);

/// A decoder for H.264 (`hevc` 0) or HEVC drawing into `window` (an ANativeWindow it keeps a reference to). NULL when
/// the device has none, with MediaCodec's reason in `status`. `width` and `height` are a hint: the stream says its size.
RAVideoDecoder *ra_decoder_create(
  int32_t hevc, void *window, int32_t width, int32_t height, RAFrameShown shown, void *context, int32_t *status);
/// Decodes one access unit in Annex B, its parameter sets in front on keyframes. 0, or MediaCodec's error; -1 when no
/// input buffer came free in time.
int32_t ra_decoder_decode(RAVideoDecoder *decoder, const uint8_t *data, size_t length, int64_t time);
/// Stops: when this returns nothing draws into the window and `shown` isn't called again.
void ra_decoder_destroy(RAVideoDecoder *decoder);

/// ANativeWindow_acquire and ANativeWindow_release.
void ra_window_retain(void *window);
void ra_window_release(void *window);

#ifdef __cplusplus
}
#endif
#endif
