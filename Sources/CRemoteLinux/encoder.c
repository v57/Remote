// H.264 for the Linux host through x264: low latency (no B-frames, no lookahead, one frame in, one out), parameter
// sets on every keyframe, a keyframe whenever the viewer asks for a recovery point.
#ifdef __linux__
#include "CRemoteLinux.h"
#include <stdlib.h>
#include <string.h>
#include <x264.h>

struct RLEncoder {
  x264_t *x264;
  x264_param_t param;
  x264_picture_t picture;
  int32_t width, height;
};

RLEncoder *rl_encoder_create(int32_t width, int32_t height, int32_t fps, int32_t bitrate, int32_t *status) {
  RLEncoder *e = calloc(1, sizeof(RLEncoder));
  e->width = width;
  e->height = height;
  x264_param_t *p = &e->param;
  if (x264_param_default_preset(p, "superfast", "zerolatency") < 0) {
    *status = -1;
    free(e);
    return NULL;
  }
  p->i_csp = X264_CSP_NV12;
  p->i_width = width;
  p->i_height = height;
  p->i_fps_num = (uint32_t)(fps > 0 ? fps : 30);
  p->i_fps_den = 1;
  p->i_timebase_num = 1;
  p->i_timebase_den = 1000000;  // microseconds
  p->b_vfr_input = 0;
  p->i_threads = 4;
  p->b_sliced_threads = 1;
  p->b_repeat_headers = 1;
  p->b_annexb = 1;
  p->i_keyint_max = X264_KEYINT_MAX_INFINITE;  // keyframes when asked
  p->rc.i_rc_method = X264_RC_ABR;
  p->rc.i_bitrate = bitrate / 1000;
  p->rc.i_vbv_max_bitrate = bitrate / 1000;
  p->rc.i_vbv_buffer_size = bitrate / 1000 / (fps > 0 ? fps : 30) * 2;
  p->vui.b_fullrange = 0;
  p->vui.i_colorprim = 6;  // BT.601 (SMPTE 170M), as rl_bgra_to_nv12 writes
  p->vui.i_transfer = 6;
  p->vui.i_colmatrix = 6;
  x264_param_apply_profile(p, "high");
  e->x264 = x264_encoder_open(p);
  if (!e->x264) {
    *status = -2;
    free(e);
    return NULL;
  }
  x264_picture_init(&e->picture);
  e->picture.img.i_csp = X264_CSP_NV12;
  e->picture.img.i_plane = 2;
  e->picture.img.i_stride[0] = width;
  e->picture.img.i_stride[1] = width;
  *status = 0;
  return e;
}

int32_t rl_encoder_encode(RLEncoder *e, const uint8_t *nv12, int64_t time, int32_t keyframe, RLEncodedFn encoded,
                          void *context) {
  e->picture.img.plane[0] = (uint8_t *)nv12;
  e->picture.img.plane[1] = (uint8_t *)nv12 + (size_t)e->width * e->height;
  e->picture.i_pts = time;
  e->picture.i_type = keyframe ? X264_TYPE_IDR : X264_TYPE_AUTO;
  x264_nal_t *nals = NULL;
  int count = 0;
  x264_picture_t out;
  int size = x264_encoder_encode(e->x264, &nals, &count, &e->picture, &out);
  if (size < 0) return size;
  // The NALs of one frame sit back to back in one buffer.
  if (size > 0 && count > 0) encoded(context, nals[0].p_payload, (size_t)size, out.b_keyframe, out.i_pts);
  return 0;
}

void rl_encoder_set_bitrate(RLEncoder *e, int32_t bitrate) {
  e->param.rc.i_bitrate = bitrate / 1000;
  e->param.rc.i_vbv_max_bitrate = bitrate / 1000;
  x264_encoder_reconfig(e->x264, &e->param);
}

void rl_encoder_destroy(RLEncoder *e) {
  if (!e) return;
  x264_encoder_close(e->x264);
  free(e);
}
#endif
