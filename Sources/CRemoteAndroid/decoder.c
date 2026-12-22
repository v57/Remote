// H.264 and HEVC through the NDK's MediaCodec, into an ANativeWindow. Input goes in on the caller's thread; a thread of
// the decoder's own takes the pictures out and shows the newest, so nothing queues up behind the screen.
#ifdef __ANDROID__
#include "CRemoteAndroid.h"
#include <android/native_window.h>
#include <media/NdkMediaCodec.h>
#include <media/NdkMediaFormat.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct RAVideoDecoder {
  AMediaCodec *codec;
  ANativeWindow *window;
  RAFrameShown shown;
  void *context;
  pthread_t thread;
  atomic_int stopping;
  /// The decoder failed: every call after says so, and the caller makes another.
  atomic_int failure;
  int32_t width, height;
};

static void ReadSize(RAVideoDecoder *d) {
  AMediaFormat *format = AMediaCodec_getOutputFormat(d->codec);
  if (!format) return;
  int32_t width = 0, height = 0, left = 0, top = 0, right = 0, bottom = 0;
  AMediaFormat_getInt32(format, AMEDIAFORMAT_KEY_WIDTH, &width);
  AMediaFormat_getInt32(format, AMEDIAFORMAT_KEY_HEIGHT, &height);
  // The coded size is whole macroblocks; the picture is the crop.
  if (AMediaFormat_getInt32(format, "crop-right", &right) && AMediaFormat_getInt32(format, "crop-bottom", &bottom)) {
    AMediaFormat_getInt32(format, "crop-left", &left);
    AMediaFormat_getInt32(format, "crop-top", &top);
    width = right - left + 1;
    height = bottom - top + 1;
  }
  AMediaFormat_delete(format);
  d->width = width;
  d->height = height;
}

static void *Output(void *context) {
  RAVideoDecoder *d = context;
  pthread_setname_np(pthread_self(), "remote-video");
  ssize_t held = -1;
  AMediaCodecBufferInfo heldInfo = {0};
  while (!atomic_load(&d->stopping)) {
    AMediaCodecBufferInfo info;
    // Wait for a picture; once one is in hand, only see whether a newer one is ready too.
    ssize_t index = AMediaCodec_dequeueOutputBuffer(d->codec, &info, held >= 0 ? 0 : 20000);
    if (index >= 0) {
      if (held >= 0) AMediaCodec_releaseOutputBuffer(d->codec, (size_t)held, false);
      held = index;
      heldInfo = info;
      continue;
    }
    if (index == AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED) {
      // The pictures before it have the old size.
      if (held >= 0) AMediaCodec_releaseOutputBuffer(d->codec, (size_t)held, true);
      held = -1;
      ReadSize(d);
      continue;
    }
    if (held >= 0) {
      AMediaCodec_releaseOutputBuffer(d->codec, (size_t)held, true);
      held = -1;
      d->shown(d->context, heldInfo.presentationTimeUs, d->width, d->height);
      continue;
    }
    if (index != AMEDIACODEC_INFO_TRY_AGAIN_LATER && index != AMEDIACODEC_INFO_OUTPUT_BUFFERS_CHANGED) {
      atomic_store(&d->failure, (int)index);
      break;
    }
  }
  return NULL;
}

RAVideoDecoder *ra_decoder_create(
  int32_t hevc, void *window, int32_t width, int32_t height, RAFrameShown shown, void *context, int32_t *status) {
  const char *type = hevc ? "video/hevc" : "video/avc";
  AMediaCodec *codec = AMediaCodec_createDecoderByType(type);
  if (!codec) {
    *status = AMEDIA_ERROR_UNSUPPORTED;
    return NULL;
  }
  AMediaFormat *format = AMediaFormat_new();
  AMediaFormat_setString(format, AMEDIAFORMAT_KEY_MIME, type);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_WIDTH, width);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_HEIGHT, height);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_MAX_INPUT_SIZE, 4 << 20);
  AMediaFormat_setInt32(format, "low-latency", 1);  // Android 11
  AMediaFormat_setInt32(format, "priority", 0);     // real time
  media_status_t result = AMediaCodec_configure(codec, format, window, NULL, 0);
  AMediaFormat_delete(format);
  if (result == AMEDIA_OK) result = AMediaCodec_start(codec);
  if (result != AMEDIA_OK) {
    AMediaCodec_delete(codec);
    *status = result;
    return NULL;
  }
  RAVideoDecoder *d = calloc(1, sizeof(RAVideoDecoder));
  d->codec = codec;
  d->window = window;
  ANativeWindow_acquire(d->window);
  d->shown = shown;
  d->context = context;
  d->width = width;
  d->height = height;
  if (pthread_create(&d->thread, NULL, Output, d) != 0) {
    AMediaCodec_delete(codec);
    ANativeWindow_release(d->window);
    free(d);
    *status = AMEDIA_ERROR_UNKNOWN;
    return NULL;
  }
  *status = 0;
  return d;
}

int32_t ra_decoder_decode(RAVideoDecoder *d, const uint8_t *data, size_t length, int64_t time) {
  int failure = atomic_load(&d->failure);
  if (failure) return failure;
  ssize_t index = AMediaCodec_dequeueInputBuffer(d->codec, 100000);
  if (index < 0) return index == AMEDIACODEC_INFO_TRY_AGAIN_LATER ? -1 : (int32_t)index;
  size_t capacity = 0;
  uint8_t *buffer = AMediaCodec_getInputBuffer(d->codec, (size_t)index, &capacity);
  int fits = buffer && length <= capacity;
  if (fits) memcpy(buffer, data, length);
  media_status_t status =
    AMediaCodec_queueInputBuffer(d->codec, (size_t)index, 0, fits ? length : 0, (uint64_t)time, 0);
  return fits ? status : AMEDIA_ERROR_MALFORMED;
}

void ra_decoder_destroy(RAVideoDecoder *d) {
  if (!d) return;
  atomic_store(&d->stopping, 1);
  pthread_join(d->thread, NULL);
  AMediaCodec_stop(d->codec);
  AMediaCodec_delete(d->codec);
  ANativeWindow_release(d->window);
  free(d);
}

void ra_window_retain(void *window) { ANativeWindow_acquire(window); }
void ra_window_release(void *window) { ANativeWindow_release(window); }
#endif
