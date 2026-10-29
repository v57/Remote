// H.264 for the Windows host through Media Foundation's encoder MFT, set up for low latency: constant bitrate, no
// reordering, a keyframe only when asked.
#ifdef _WIN32
#include <windows.h>
#include "CRemoteWindows.h"
#include <initguid.h>
#include <strmif.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mftransform.h>
#include <stdlib.h>
#include <string.h>

// codecapi.h's GUID macros need ks.h's C++ declarations, so the few properties used here are written down.
DEFINE_GUID(CODECAPI_AVEncCommonRateControlMode, 0x1c0608e9, 0x370c, 0x4710, 0x8a, 0x58, 0xcb, 0x61, 0x81, 0xc4, 0x24, 0x23);
DEFINE_GUID(CODECAPI_AVEncCommonMeanBitRate, 0xf7222374, 0x2144, 0x4815, 0xb5, 0x50, 0xa3, 0x7f, 0x8e, 0x12, 0xee, 0x52);
DEFINE_GUID(CODECAPI_AVLowLatencyMode, 0x9c27891a, 0xed7a, 0x40e1, 0x88, 0xe8, 0xb2, 0x27, 0x27, 0xa0, 0x24, 0xee);
DEFINE_GUID(CODECAPI_AVEncVideoForceKeyFrame, 0x398c1b98, 0x8353, 0x475a, 0x9e, 0xf2, 0x8f, 0x26, 0x5d, 0x26, 0x03, 0x45);
DEFINE_GUID(CODECAPI_AVEncMPVGOPSize, 0x95f31b26, 0x95a4, 0x41aa, 0x93, 0x03, 0x24, 0x6a, 0x7f, 0xc6, 0xee, 0xf1);
DEFINE_GUID(CODECAPI_AVEncMPVDefaultBPictureCount, 0x8d390aac, 0xdc5c, 0x4200, 0xb5, 0x7f, 0x81, 0x4d, 0x04, 0xba, 0xba, 0xb2);
enum { eAVEncCommonRateControlMode_CBR = 0, eAVEncH264VProfile_Main = 77 };

struct RWEncoder {
  IMFTransform *transform;
  ICodecAPI *codec;
  int32_t width, height, fps;
  int providesSamples;
  DWORD outputSize;
  /// A frame the encoder hands over in pieces (MFT_OUTPUT_DATA_BUFFER_INCOMPLETE), joined before it goes out.
  BYTE *pending;
  DWORD pendingLength, pendingCapacity;
};

static void InitializeThread(void) {
  static volatile LONG started = 0;
  CoInitializeEx(NULL, COINIT_MULTITHREADED);
  if (InterlockedCompareExchange(&started, 1, 0) == 0) MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET);
}

static void SetSize(IMFMediaType *type, REFGUID key, UINT32 high, UINT32 low) {
  IMFMediaType_SetUINT64(type, key, ((UINT64)high << 32) | low);
}

static HRESULT SetValue(ICodecAPI *codec, const GUID *key, VARTYPE kind, UINT32 value) {
  if (!codec) return E_NOINTERFACE;
  VARIANT v;
  VariantInit(&v);
  v.vt = kind;
  if (kind == VT_BOOL) {
    v.boolVal = value ? VARIANT_TRUE : VARIANT_FALSE;
  } else {
    v.ulVal = value;
  }
  return ICodecAPI_SetValue(codec, key, &v);
}

static HRESULT SetOutputType(RWEncoder *e, int32_t bitrate) {
  IMFMediaType *type = NULL;
  HRESULT hr = MFCreateMediaType(&type);
  if (FAILED(hr)) return hr;
  IMFMediaType_SetGUID(type, &MF_MT_MAJOR_TYPE, &MFMediaType_Video);
  IMFMediaType_SetGUID(type, &MF_MT_SUBTYPE, &MFVideoFormat_H264);
  IMFMediaType_SetUINT32(type, &MF_MT_AVG_BITRATE, (UINT32)bitrate);
  SetSize(type, &MF_MT_FRAME_SIZE, (UINT32)e->width, (UINT32)e->height);
  SetSize(type, &MF_MT_FRAME_RATE, (UINT32)e->fps, 1);
  SetSize(type, &MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
  IMFMediaType_SetUINT32(type, &MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
  IMFMediaType_SetUINT32(type, &MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Main);
  hr = IMFTransform_SetOutputType(e->transform, 0, type, 0);
  IMFMediaType_Release(type);
  return hr;
}

RWEncoder *rw_encoder_create(int32_t width, int32_t height, int32_t fps, int32_t bitrate, int32_t *hardware,
                             int32_t *status) {
  InitializeThread();
  *hardware = 0;
  MFT_REGISTER_TYPE_INFO input = {MFMediaType_Video, MFVideoFormat_NV12};
  MFT_REGISTER_TYPE_INFO output = {MFMediaType_Video, MFVideoFormat_H264};
  IMFActivate **activates = NULL;
  UINT32 count = 0;
  // Synchronous MFTs only (the software encoder in a VM; hardware ones are asynchronous and event driven).
  HRESULT hr = MFTEnumEx(MFT_CATEGORY_VIDEO_ENCODER, MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_LOCALMFT |
                                                           MFT_ENUM_FLAG_SORTANDFILTER,
                         &input, &output, &activates, &count);
  if (FAILED(hr) || count == 0) {
    *status = FAILED(hr) ? (int32_t)hr : (int32_t)MF_E_TOPO_CODEC_NOT_FOUND;
    return NULL;
  }
  RWEncoder *e = calloc(1, sizeof(RWEncoder));
  e->width = width;
  e->height = height;
  e->fps = fps > 0 ? fps : 30;
  hr = IMFActivate_ActivateObject(activates[0], &IID_IMFTransform, (void **)&e->transform);
  for (UINT32 i = 0; i < count; i++) IMFActivate_Release(activates[i]);
  CoTaskMemFree(activates);
  if (FAILED(hr)) goto fail;
  IMFTransform_QueryInterface(e->transform, &IID_ICodecAPI, (void **)&e->codec);
  SetValue(e->codec, &CODECAPI_AVLowLatencyMode, VT_BOOL, 1);
  SetValue(e->codec, &CODECAPI_AVEncCommonRateControlMode, VT_UI4, eAVEncCommonRateControlMode_CBR);
  SetValue(e->codec, &CODECAPI_AVEncCommonMeanBitRate, VT_UI4, (UINT32)bitrate);
  SetValue(e->codec, &CODECAPI_AVEncMPVGOPSize, VT_UI4, (UINT32)(e->fps * 600));
  SetValue(e->codec, &CODECAPI_AVEncMPVDefaultBPictureCount, VT_UI4, 0);
  hr = SetOutputType(e, bitrate);
  if (FAILED(hr)) goto fail;
  IMFMediaType *in = NULL;
  hr = MFCreateMediaType(&in);
  if (FAILED(hr)) goto fail;
  IMFMediaType_SetGUID(in, &MF_MT_MAJOR_TYPE, &MFMediaType_Video);
  IMFMediaType_SetGUID(in, &MF_MT_SUBTYPE, &MFVideoFormat_NV12);
  SetSize(in, &MF_MT_FRAME_SIZE, (UINT32)width, (UINT32)height);
  SetSize(in, &MF_MT_FRAME_RATE, (UINT32)e->fps, 1);
  SetSize(in, &MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
  IMFMediaType_SetUINT32(in, &MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
  hr = IMFTransform_SetInputType(e->transform, 0, in, 0);
  IMFMediaType_Release(in);
  if (FAILED(hr)) goto fail;
  MFT_OUTPUT_STREAM_INFO info = {0};
  IMFTransform_GetOutputStreamInfo(e->transform, 0, &info);
  e->providesSamples = (info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES)) != 0;
  // cbSize is a hint (512 KB for the software encoder), which a keyframe of a busy desktop outgrows: room for a raw
  // picture, so a frame comes in one piece (Drain still joins pieces).
  DWORD picture = (DWORD)(width * height * 3 / 2);
  e->outputSize = info.cbSize > picture ? info.cbSize : picture;
  IMFTransform_ProcessMessage(e->transform, MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
  IMFTransform_ProcessMessage(e->transform, MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
  *status = 0;
  return e;
fail:
  *status = (int32_t)hr;
  rw_encoder_destroy(e);
  return NULL;
}

/// Hands every finished frame to `encoded`.
static void Drain(RWEncoder *e, RWEncodedFn encoded, void *context) {
  for (;;) {
    MFT_OUTPUT_DATA_BUFFER out = {0};
    IMFSample *sample = NULL;
    if (!e->providesSamples) {
      IMFMediaBuffer *buffer = NULL;
      if (FAILED(MFCreateSample(&sample)) || FAILED(MFCreateMemoryBuffer(e->outputSize, &buffer))) return;
      IMFSample_AddBuffer(sample, buffer);
      IMFMediaBuffer_Release(buffer);
      out.pSample = sample;
    }
    DWORD status = 0;
    HRESULT hr = IMFTransform_ProcessOutput(e->transform, 0, 1, &out, &status);
    if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
      // The encoder settled its output type: take the one it offers and go on.
      IMFMediaType *type = NULL;
      if (SUCCEEDED(IMFTransform_GetOutputAvailableType(e->transform, 0, 0, &type))) {
        IMFTransform_SetOutputType(e->transform, 0, type, 0);
        IMFMediaType_Release(type);
      }
      if (sample) IMFSample_Release(sample);
      if (out.pEvents) IMFCollection_Release(out.pEvents);
      continue;
    }
    if (FAILED(hr)) {
      if (sample) IMFSample_Release(sample);
      if (out.pEvents) IMFCollection_Release(out.pEvents);
      return;  // MF_E_TRANSFORM_NEED_MORE_INPUT: nothing more for now
    }
    IMFSample *result = out.pSample;
    IMFMediaBuffer *contiguous = NULL;
    if (result && SUCCEEDED(IMFSample_ConvertToContiguousBuffer(result, &contiguous))) {
      BYTE *data = NULL;
      DWORD length = 0;
      if (SUCCEEDED(IMFMediaBuffer_Lock(contiguous, &data, NULL, &length))) {
        if ((out.dwStatus & MFT_OUTPUT_DATA_BUFFER_INCOMPLETE) || e->pendingLength) {
          // Part of a frame: kept until its last piece.
          if (e->pendingLength + length > e->pendingCapacity) {
            DWORD capacity = (e->pendingLength + length) * 2;
            BYTE *grown = realloc(e->pending, capacity);
            if (grown) {
              e->pending = grown;
              e->pendingCapacity = capacity;
            }
          }
          if (e->pendingLength + length <= e->pendingCapacity) {
            memcpy(e->pending + e->pendingLength, data, length);
            e->pendingLength += length;
          }
        }
        if (!(out.dwStatus & MFT_OUTPUT_DATA_BUFFER_INCOMPLETE)) {
          UINT32 clean = 0;
          IMFSample_GetUINT32(result, &MFSampleExtension_CleanPoint, &clean);
          LONGLONG time = 0;
          IMFSample_GetSampleTime(result, &time);
          if (e->pendingLength) {
            encoded(context, e->pending, e->pendingLength, (int32_t)clean, time);
            e->pendingLength = 0;
          } else {
            encoded(context, data, length, (int32_t)clean, time);
          }
        }
        IMFMediaBuffer_Unlock(contiguous);
      }
      IMFMediaBuffer_Release(contiguous);
    }
    if (result) IMFSample_Release(result);
    if (out.pEvents) IMFCollection_Release(out.pEvents);
  }
}

int32_t rw_encoder_encode(RWEncoder *e, const uint8_t *nv12, int64_t time, int32_t keyframe, RWEncodedFn encoded,
                          void *context) {
  InitializeThread();
  DWORD size = (DWORD)(e->width * e->height * 3 / 2);
  IMFMediaBuffer *buffer = NULL;
  IMFSample *sample = NULL;
  HRESULT hr = MFCreateMemoryBuffer(size, &buffer);
  if (FAILED(hr)) return (int32_t)hr;
  BYTE *data = NULL;
  IMFMediaBuffer_Lock(buffer, &data, NULL, NULL);
  memcpy(data, nv12, size);
  IMFMediaBuffer_Unlock(buffer);
  IMFMediaBuffer_SetCurrentLength(buffer, size);
  hr = MFCreateSample(&sample);
  if (FAILED(hr)) {
    IMFMediaBuffer_Release(buffer);
    return (int32_t)hr;
  }
  IMFSample_AddBuffer(sample, buffer);
  IMFMediaBuffer_Release(buffer);
  IMFSample_SetSampleTime(sample, time);
  IMFSample_SetSampleDuration(sample, 10000000LL / e->fps);
  if (keyframe) SetValue(e->codec, &CODECAPI_AVEncVideoForceKeyFrame, VT_UI4, 1);
  hr = IMFTransform_ProcessInput(e->transform, 0, sample, 0);
  if (hr == MF_E_NOTACCEPTING) {
    Drain(e, encoded, context);
    hr = IMFTransform_ProcessInput(e->transform, 0, sample, 0);
  }
  IMFSample_Release(sample);
  Drain(e, encoded, context);
  return FAILED(hr) ? (int32_t)hr : 0;
}

void rw_encoder_set_bitrate(RWEncoder *e, int32_t bitrate) {
  SetValue(e->codec, &CODECAPI_AVEncCommonMeanBitRate, VT_UI4, (UINT32)bitrate);
}

void rw_encoder_destroy(RWEncoder *e) {
  if (!e) return;
  if (e->codec) ICodecAPI_Release(e->codec);
  if (e->transform) IMFTransform_Release(e->transform);
  free(e->pending);
  free(e);
}
#endif
