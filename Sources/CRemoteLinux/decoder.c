// Video decoding for the Linux viewer through libavcodec (H.264 and HEVC), pictures turned into BGRA by libswscale.
#ifdef __linux__
#include "CRemoteLinux.h"
#include <libavcodec/avcodec.h>
#include <libavutil/imgutils.h>
#include <libswscale/swscale.h>
#include <stdlib.h>
#include <string.h>

struct RLDecoder {
  AVCodecContext *context;
  AVPacket *packet;
  AVFrame *frame;
  struct SwsContext *scaler;
  uint8_t *bgra;
  int width, height, format;
};

RLDecoder *rl_decoder_create(int32_t hevc, int32_t *status) {
  const AVCodec *codec = avcodec_find_decoder(hevc ? AV_CODEC_ID_HEVC : AV_CODEC_ID_H264);
  if (!codec) {
    *status = -1;
    return NULL;
  }
  RLDecoder *d = calloc(1, sizeof(RLDecoder));
  d->context = avcodec_alloc_context3(codec);
  d->context->flags |= AV_CODEC_FLAG_LOW_DELAY;
  d->context->thread_count = 2;
  d->context->thread_type = FF_THREAD_SLICE;  // frame threads would hold pictures back
  if (avcodec_open2(d->context, codec, NULL) < 0) {
    avcodec_free_context(&d->context);
    free(d);
    *status = -2;
    return NULL;
  }
  d->packet = av_packet_alloc();
  d->frame = av_frame_alloc();
  *status = 0;
  return d;
}

static void Emit(RLDecoder *d, int64_t time, RLDecodedFn decoded, void *context) {
  AVFrame *f = d->frame;
  if (!d->scaler || d->width != f->width || d->height != f->height || d->format != f->format) {
    sws_freeContext(d->scaler);
    free(d->bgra);
    d->width = f->width;
    d->height = f->height;
    d->format = f->format;
    d->scaler = sws_getContext(f->width, f->height, f->format, f->width, f->height, AV_PIX_FMT_BGRA, SWS_POINT, NULL,
                               NULL, NULL);
    d->bgra = malloc((size_t)f->width * f->height * 4);
  }
  if (!d->scaler) return;
  uint8_t *planes[1] = {d->bgra};
  int strides[1] = {f->width * 4};
  sws_scale(d->scaler, (const uint8_t *const *)f->data, f->linesize, 0, f->height, planes, strides);
  decoded(context, d->bgra, f->width, f->height, time);
}

int32_t rl_decoder_decode(RLDecoder *d, const uint8_t *annexB, size_t length, int64_t time, RLDecodedFn decoded,
                          void *context) {
  if (av_new_packet(d->packet, (int)length) < 0) return -1;
  memcpy(d->packet->data, annexB, length);
  d->packet->pts = time;
  int result = avcodec_send_packet(d->context, d->packet);
  av_packet_unref(d->packet);
  if (result < 0) return result;
  while ((result = avcodec_receive_frame(d->context, d->frame)) == 0) {
    Emit(d, time, decoded, context);
    av_frame_unref(d->frame);
  }
  return result == AVERROR(EAGAIN) || result == AVERROR_EOF ? 0 : result;
}

void rl_decoder_flush(RLDecoder *d) { avcodec_flush_buffers(d->context); }

void rl_decoder_destroy(RLDecoder *d) {
  if (!d) return;
  avcodec_free_context(&d->context);
  av_packet_free(&d->packet);
  av_frame_free(&d->frame);
  sws_freeContext(d->scaler);
  free(d->bgra);
  free(d);
}
#endif
