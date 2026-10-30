// The Windows host's sound for the agent tools: what the default output plays, through WASAPI loopback, converted
// to float and handed on in the chunks the device delivers.
#ifdef _WIN32
#define COBJMACROS
#include <windows.h>
#include <audioclient.h>
#include <mmdeviceapi.h>
#include <mmreg.h>
#include <stdlib.h>
#include <string.h>
#include "CRemoteWindows.h"

static const GUID CLSIDDeviceEnumerator = {0xBCDE0395, 0xE52F, 0x467C, {0x8E, 0x3D, 0xC4, 0x57, 0x92, 0x91, 0x69, 0x2E}};
static const GUID IIDDeviceEnumerator = {0xA95664D2, 0x9614, 0x4F35, {0xA7, 0x46, 0xDE, 0x8D, 0xB6, 0x36, 0x17, 0xE6}};
static const GUID IIDAudioClient = {0x1CB9AD4C, 0xDBFA, 0x4C32, {0xB1, 0x78, 0xC2, 0xF5, 0x68, 0xA7, 0x03, 0xB2}};
static const GUID IIDCaptureClient = {0xC8ADBD64, 0xE71E, 0x48A0, {0xA4, 0xDE, 0x18, 0x5C, 0x39, 0x5C, 0xD3, 0x17}};
static const GUID SubtypeFloat = {0x00000003, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71}};

struct RWAudio {
  RWAudioFn callback;
  void *context;
  volatile LONG running;
  HANDLE thread;
  HANDLE ready;
  int32_t started;
};

static DWORD WINAPI audio_loop(LPVOID argument) {
  RWAudio *audio = argument;
  CoInitializeEx(NULL, COINIT_MULTITHREADED);
  IMMDeviceEnumerator *enumerator = NULL;
  IMMDevice *device = NULL;
  IAudioClient *client = NULL;
  IAudioCaptureClient *capture = NULL;
  WAVEFORMATEX *format = NULL;
  float *converted = NULL;
  if (FAILED(CoCreateInstance(&CLSIDDeviceEnumerator, NULL, CLSCTX_ALL, &IIDDeviceEnumerator, (void **)&enumerator)))
    goto done;
  if (FAILED(IMMDeviceEnumerator_GetDefaultAudioEndpoint(enumerator, eRender, eConsole, &device))) goto done;
  if (FAILED(IMMDevice_Activate(device, &IIDAudioClient, CLSCTX_ALL, NULL, (void **)&client))) goto done;
  if (FAILED(IAudioClient_GetMixFormat(client, &format))) goto done;
  int isFloat = format->wFormatTag == WAVE_FORMAT_IEEE_FLOAT ||
                (format->wFormatTag == WAVE_FORMAT_EXTENSIBLE &&
                 IsEqualGUID(&((WAVEFORMATEXTENSIBLE *)format)->SubFormat, &SubtypeFloat));
  int bits = format->wBitsPerSample;
  if (!(isFloat && bits == 32) && !(!isFloat && (bits == 16 || bits == 32))) goto done;
  // 100 ms of buffer, read every 5 ms.
  if (FAILED(IAudioClient_Initialize(client, AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_LOOPBACK, 1000000, 0,
                                     format, NULL)))
    goto done;
  if (FAILED(IAudioClient_GetService(client, &IIDCaptureClient, (void **)&capture))) goto done;
  if (FAILED(IAudioClient_Start(client))) goto done;
  int channels = format->nChannels;
  int rate = (int)format->nSamplesPerSec;
  converted = malloc(sizeof(float) * (size_t)rate * channels);  // a second at most per packet
  audio->started = 1;
  SetEvent(audio->ready);
  while (audio->running) {
    Sleep(5);
    UINT32 packet = 0;
    while (SUCCEEDED(IAudioCaptureClient_GetNextPacketSize(capture, &packet)) && packet > 0) {
      BYTE *data = NULL;
      UINT32 frames = 0;
      DWORD flags = 0;
      if (FAILED(IAudioCaptureClient_GetBuffer(capture, &data, &frames, &flags, NULL, NULL))) break;
      UINT32 n = frames > (UINT32)rate ? (UINT32)rate : frames;
      size_t count = (size_t)n * channels;
      if (flags & AUDCLNT_BUFFERFLAGS_SILENT) {
        for (size_t i = 0; i < count; i++) converted[i] = 0;
      } else if (isFloat) {
        memcpy(converted, data, count * sizeof(float));
      } else if (bits == 16) {
        for (size_t i = 0; i < count; i++) converted[i] = ((int16_t *)data)[i] / 32768.0f;
      } else {
        for (size_t i = 0; i < count; i++) converted[i] = ((int32_t *)data)[i] / 2147483648.0f;
      }
      IAudioCaptureClient_ReleaseBuffer(capture, frames);
      if (n > 0) audio->callback(audio->context, converted, (int32_t)n, channels, rate);
    }
  }
  IAudioClient_Stop(client);
done:
  SetEvent(audio->ready);
  free(converted);
  if (format) CoTaskMemFree(format);
  if (capture) IAudioCaptureClient_Release(capture);
  if (client) IAudioClient_Release(client);
  if (device) IMMDevice_Release(device);
  if (enumerator) IMMDeviceEnumerator_Release(enumerator);
  CoUninitialize();
  return 0;
}

RWAudio *rw_audio_start(RWAudioFn callback, void *context) {
  RWAudio *audio = calloc(1, sizeof(RWAudio));
  audio->callback = callback;
  audio->context = context;
  audio->running = 1;
  audio->ready = CreateEventW(NULL, TRUE, FALSE, NULL);
  audio->thread = CreateThread(NULL, 0, audio_loop, audio, 0, NULL);
  if (!audio->thread) {
    CloseHandle(audio->ready);
    free(audio);
    return NULL;
  }
  WaitForSingleObject(audio->ready, 3000);
  if (!audio->started) {
    rw_audio_stop(audio);
    return NULL;
  }
  return audio;
}

void rw_audio_stop(RWAudio *audio) {
  if (!audio) return;
  InterlockedExchange(&audio->running, 0);
  WaitForSingleObject(audio->thread, INFINITE);
  CloseHandle(audio->thread);
  CloseHandle(audio->ready);
  free(audio);
}
#endif
