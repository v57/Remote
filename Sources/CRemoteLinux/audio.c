// The Linux host's sound for the agent tools: what the default output plays, recorded from its monitor through
// libpulse-simple (PulseAudio, or PipeWire's pulse server), loaded at run time so the host runs without it.
#ifdef __linux__
#include "CRemoteLinux.h"
#include <dlfcn.h>
#include <pthread.h>
#include <stdlib.h>

typedef struct {
  int format;
  uint32_t rate;
  uint8_t channels;
} PASampleSpec;
typedef struct {
  uint32_t maxlength, tlength, prebuf, minreq, fragsize;
} PABufferAttr;
enum { PA_STREAM_RECORD = 2, PA_SAMPLE_FLOAT32LE = 5 };

typedef void *(*PANew)(const char *server, const char *name, int direction, const char *device,
                       const char *streamName, const PASampleSpec *spec, const void *map, const PABufferAttr *attr,
                       int *error);
typedef int (*PARead)(void *simple, void *data, size_t bytes, int *error);
typedef void (*PAFree)(void *simple);

struct RLAudio {
  void *simple;
  PARead read;
  PAFree free;
  RLAudioFn callback;
  void *context;
  volatile int running;
  pthread_t thread;
};

static void *audio_loop(void *argument) {
  RLAudio *audio = argument;
  float samples[480 * 2];  // 10 ms of 48 kHz stereo
  int error = 0;
  while (audio->running) {
    if (audio->read(audio->simple, samples, sizeof(samples), &error) < 0) break;
    if (audio->running) audio->callback(audio->context, samples, 480, 2, 48000);
  }
  return NULL;
}

RLAudio *rl_audio_start(RLAudioFn callback, void *context) {
  static void *module;
  if (!module) module = dlopen("libpulse-simple.so.0", RTLD_NOW | RTLD_LOCAL);
  if (!module) return NULL;
  PANew create = (PANew)dlsym(module, "pa_simple_new");
  PARead read = (PARead)dlsym(module, "pa_simple_read");
  PAFree release = (PAFree)dlsym(module, "pa_simple_free");
  if (!create || !read || !release) return NULL;
  PASampleSpec spec = {PA_SAMPLE_FLOAT32LE, 48000, 2};
  PABufferAttr attr = {(uint32_t)-1, (uint32_t)-1, (uint32_t)-1, (uint32_t)-1, 480 * 2 * 4};
  int error = 0;
  void *simple = create(NULL, "Remote", PA_STREAM_RECORD, "@DEFAULT_MONITOR@", "inspection", &spec, NULL, &attr,
                        &error);
  if (!simple) return NULL;
  RLAudio *audio = calloc(1, sizeof(RLAudio));
  audio->simple = simple;
  audio->read = read;
  audio->free = release;
  audio->callback = callback;
  audio->context = context;
  audio->running = 1;
  if (pthread_create(&audio->thread, NULL, audio_loop, audio) != 0) {
    release(simple);
    free(audio);
    return NULL;
  }
  return audio;
}

void rl_audio_stop(RLAudio *audio) {
  if (!audio) return;
  audio->running = 0;
  pthread_join(audio->thread, NULL);  // a read returns within 10 ms: the monitor always delivers, silence too
  audio->free(audio->simple);
  free(audio);
}
#endif
