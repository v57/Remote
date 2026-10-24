// H.264 decoding for the Windows viewer through Media Foundation's decoder (msmpeg2vdec, software, synchronous),
// in low-latency mode so each frame comes out as soon as it goes in, turned into BGRA for drawing.
#ifdef _WIN32
#include <windows.h>
#include "CRemoteWindows.h"
#include <initguid.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mftransform.h>
#include <stdlib.h>
#include <string.h>

struct RWDecoder {
  IMFTransform *transform;
  int providesSamples;
  DWORD outputSize;
  UINT32 width, height, stride;
  /// The visible picture inside the decoded one (H.264 pads to 16 rows).
  UINT32 visibleWidth, visibleHeight;
  uint8_t *bgra;
  size_t bgraSize;
};

static void StartThread(void) {
  static volatile LONG started = 0;
  CoInitializeEx(NULL, COINIT_MULTITHREADED);
  if (InterlockedCompareExchange(&started, 1, 0) == 0) MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET);
}

/// Takes the decoder's NV12 output type and remembers its sizes.
static HRESULT ChooseOutput(RWDecoder *d) {
  for (DWORD i = 0;; i++) {
    IMFMediaType *type = NULL;
    HRESULT hr = IMFTransform_GetOutputAvailableType(d->transform, 0, i, &type);
    if (FAILED(hr)) return hr;
    GUID subtype;
    if (SUCCEEDED(IMFMediaType_GetGUID(type, &MF_MT_SUBTYPE, &subtype)) && IsEqualGUID(&subtype, &MFVideoFormat_NV12)) {
      hr = IMFTransform_SetOutputType(d->transform, 0, type, 0);
      if (SUCCEEDED(hr)) {
        UINT64 size = 0;
        IMFMediaType_GetUINT64(type, &MF_MT_FRAME_SIZE, &size);
        d->width = (UINT32)(size >> 32);
        d->height = (UINT32)size;
        UINT32 stride = 0;
        d->stride = SUCCEEDED(IMFMediaType_GetUINT32(type, &MF_MT_DEFAULT_STRIDE, &stride)) ? stride : d->width;
        MFVideoArea area;
        if (SUCCEEDED(IMFMediaType_GetBlob(type, &MF_MT_MINIMUM_DISPLAY_APERTURE, (UINT8 *)&area, sizeof(area), NULL))) {
          d->visibleWidth = (UINT32)area.Area.cx;
          d->visibleHeight = (UINT32)area.Area.cy;
        } else {
          d->visibleWidth = d->width;
          d->visibleHeight = d->height;
        }
        MFT_OUTPUT_STREAM_INFO info = {0};
        IMFTransform_GetOutputStreamInfo(d->transform, 0, &info);
        d->providesSamples =
            (info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES)) != 0;
        d->outputSize = info.cbSize ? info.cbSize : d->stride * d->height * 3 / 2;
      }
      IMFMediaType_Release(type);
      return hr;
    }
    IMFMediaType_Release(type);
  }
}

RWDecoder *rw_decoder_create(int32_t *status) {
  StartThread();
  MFT_REGISTER_TYPE_INFO input = {MFMediaType_Video, MFVideoFormat_H264};
  MFT_REGISTER_TYPE_INFO output = {MFMediaType_Video, MFVideoFormat_NV12};
  IMFActivate **activates = NULL;
  UINT32 count = 0;
  HRESULT hr = MFTEnumEx(MFT_CATEGORY_VIDEO_DECODER,
                         MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_LOCALMFT | MFT_ENUM_FLAG_SORTANDFILTER, &input, &output,
                         &activates, &count);
  if (FAILED(hr) || count == 0) {
    *status = FAILED(hr) ? (int32_t)hr : (int32_t)MF_E_TOPO_CODEC_NOT_FOUND;
    return NULL;
  }
  RWDecoder *d = calloc(1, sizeof(RWDecoder));
  hr = IMFActivate_ActivateObject(activates[0], &IID_IMFTransform, (void **)&d->transform);
  for (UINT32 i = 0; i < count; i++) IMFActivate_Release(activates[i]);
  CoTaskMemFree(activates);
  if (FAILED(hr)) goto fail;
  IMFAttributes *attributes = NULL;
  if (SUCCEEDED(IMFTransform_GetAttributes(d->transform, &attributes))) {
    IMFAttributes_SetUINT32(attributes, &MF_LOW_LATENCY, TRUE);
    IMFAttributes_Release(attributes);
  }
  IMFMediaType *in = NULL;
  hr = MFCreateMediaType(&in);
  if (FAILED(hr)) goto fail;
  IMFMediaType_SetGUID(in, &MF_MT_MAJOR_TYPE, &MFMediaType_Video);
  IMFMediaType_SetGUID(in, &MF_MT_SUBTYPE, &MFVideoFormat_H264);
  IMFMediaType_SetUINT32(in, &MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
  hr = IMFTransform_SetInputType(d->transform, 0, in, 0);
  IMFMediaType_Release(in);
  if (FAILED(hr)) goto fail;
  hr = ChooseOutput(d);
  if (FAILED(hr)) goto fail;
  IMFTransform_ProcessMessage(d->transform, MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
  IMFTransform_ProcessMessage(d->transform, MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
  *status = 0;
  return d;
fail:
  *status = (int32_t)hr;
  rw_decoder_destroy(d);
  return NULL;
}

static inline uint8_t Clamp(int v) { return (uint8_t)(v < 0 ? 0 : v > 255 ? 255 : v); }

/// BT.601 limited range, as the host encodes.
static void ToBGRA(RWDecoder *d, const uint8_t *nv12, UINT32 stride) {
  UINT32 w = d->visibleWidth, h = d->visibleHeight;
  size_t needed = (size_t)w * h * 4;
  if (d->bgraSize < needed) {
    free(d->bgra);
    d->bgra = malloc(needed);
    d->bgraSize = needed;
  }
  const uint8_t *chroma = nv12 + (size_t)stride * d->height;
  for (UINT32 y = 0; y < h; y++) {
    const uint8_t *luma = nv12 + (size_t)y * stride;
    const uint8_t *uv = chroma + (size_t)(y / 2) * stride;
    uint8_t *out = d->bgra + (size_t)y * w * 4;
    for (UINT32 x = 0; x < w; x++) {
      int c = 298 * (luma[x] - 16);
      int u = uv[x & ~1u] - 128, v = uv[(x & ~1u) + 1] - 128;
      out[x * 4 + 0] = Clamp((c + 516 * u + 128) >> 8);
      out[x * 4 + 1] = Clamp((c - 100 * u - 208 * v + 128) >> 8);
      out[x * 4 + 2] = Clamp((c + 409 * v + 128) >> 8);
      out[x * 4 + 3] = 255;
    }
  }
}

/// Hands every finished picture to `decoded`; returns how many.
static int Drain(RWDecoder *d, RWDecodedFn decoded, void *context) {
  int pictures = 0;
  for (;;) {
    MFT_OUTPUT_DATA_BUFFER out = {0};
    IMFSample *sample = NULL;
    if (!d->providesSamples) {
      IMFMediaBuffer *buffer = NULL;
      if (FAILED(MFCreateSample(&sample)) || FAILED(MFCreateMemoryBuffer(d->outputSize, &buffer))) return pictures;
      IMFSample_AddBuffer(sample, buffer);
      IMFMediaBuffer_Release(buffer);
      out.pSample = sample;
    }
    DWORD status = 0;
    HRESULT hr = IMFTransform_ProcessOutput(d->transform, 0, 1, &out, &status);
    if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
      // The stream's size became known (or changed): take the new NV12 type and go on.
      ChooseOutput(d);
      if (sample) IMFSample_Release(sample);
      if (out.pEvents) IMFCollection_Release(out.pEvents);
      continue;
    }
    if (FAILED(hr)) {
      if (sample) IMFSample_Release(sample);
      if (out.pEvents) IMFCollection_Release(out.pEvents);
      return pictures;  // MF_E_TRANSFORM_NEED_MORE_INPUT
    }
    IMFSample *result = out.pSample;
    IMFMediaBuffer *contiguous = NULL;
    if (result && SUCCEEDED(IMFSample_ConvertToContiguousBuffer(result, &contiguous))) {
      BYTE *data = NULL;
      DWORD length = 0;
      if (SUCCEEDED(IMFMediaBuffer_Lock(contiguous, &data, NULL, &length))) {
        // A buffer shorter than the type says has the rows packed at the visible width.
        UINT32 stride = length >= d->stride * d->height * 3 / 2 ? d->stride : d->width;
        ToBGRA(d, data, stride);
        LONGLONG time = 0;
        IMFSample_GetSampleTime(result, &time);
        decoded(context, d->bgra, (int32_t)d->visibleWidth, (int32_t)d->visibleHeight, time);
        pictures++;
        IMFMediaBuffer_Unlock(contiguous);
      }
      IMFMediaBuffer_Release(contiguous);
    }
    if (result) IMFSample_Release(result);
    if (out.pEvents) IMFCollection_Release(out.pEvents);
  }
}

int32_t rw_decoder_decode(RWDecoder *d, const uint8_t *annexB, size_t length, int64_t time, RWDecodedFn decoded,
                          void *context) {
  StartThread();
  IMFMediaBuffer *buffer = NULL;
  IMFSample *sample = NULL;
  HRESULT hr = MFCreateMemoryBuffer((DWORD)length, &buffer);
  if (FAILED(hr)) return (int32_t)hr;
  BYTE *data = NULL;
  IMFMediaBuffer_Lock(buffer, &data, NULL, NULL);
  memcpy(data, annexB, length);
  IMFMediaBuffer_Unlock(buffer);
  IMFMediaBuffer_SetCurrentLength(buffer, (DWORD)length);
  hr = MFCreateSample(&sample);
  if (FAILED(hr)) {
    IMFMediaBuffer_Release(buffer);
    return (int32_t)hr;
  }
  IMFSample_AddBuffer(sample, buffer);
  IMFMediaBuffer_Release(buffer);
  IMFSample_SetSampleTime(sample, time);
  hr = IMFTransform_ProcessInput(d->transform, 0, sample, 0);
  if (hr == MF_E_NOTACCEPTING) {
    Drain(d, decoded, context);
    hr = IMFTransform_ProcessInput(d->transform, 0, sample, 0);
  }
  IMFSample_Release(sample);
  Drain(d, decoded, context);
  return FAILED(hr) ? (int32_t)hr : 0;
}

void rw_decoder_flush(RWDecoder *d) {
  IMFTransform_ProcessMessage(d->transform, MFT_MESSAGE_COMMAND_FLUSH, 0);
}

void rw_decoder_destroy(RWDecoder *d) {
  if (!d) return;
  if (d->transform) IMFTransform_Release(d->transform);
  free(d->bgra);
  free(d);
}
#endif
