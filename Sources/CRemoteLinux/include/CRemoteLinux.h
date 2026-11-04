// Linux pieces of the Remote host in C: QUIC through msquic (libmsquic.so.2, Microsoft's package), a device identity
// made with OpenSSL, H.264 through x264, and an X11 desktop: capture with XGetImage/XShm, input with XTest and the
// window list from the window manager's EWMH properties.
#pragma once
#include <stdint.h>
#include <stddef.h>

#ifdef __linux__

#ifdef __cplusplus
extern "C" {
#endif

// MARK: QUIC (libmsquic.so.2)

typedef struct RLConn RLConn;
typedef struct RLListener RLListener;

/// Events of one connection, called on msquic's threads. `context` is what `rl_conn_set_callbacks` set.
typedef struct RLConnCallbacks {
  /// The handshake finished; `certificate` is the peer's certificate (DER), `name` its subject's common name.
  void (*ready)(void *context, const uint8_t *certificate, size_t certificateLength, const char *name);
  /// Bytes on the control stream.
  void (*stream)(void *context, const uint8_t *data, size_t length);
  void (*datagram)(void *context, const uint8_t *data, size_t length);
  /// The connection ended; `reason` is NULL when it closed cleanly.
  void (*closed)(void *context, const char *reason);
} RLConnCallbacks;

/// Loads msquic from `path` (NULL: libmsquic.so.2 on the library path). Returns 0, or a QUIC status.
int32_t rl_quic_open(const char *path);

/// Listens on `port` (all addresses) for ALPN `alpn`, presenting the PEM certificate and key at these paths and
/// requiring (and accepting) any client certificate. New connections come to `accept`.
RLListener *rl_quic_listen(uint16_t port, const char *alpn, const char *certificateFile, const char *keyFile,
                           void (*accept)(void *listenerContext, RLConn *connection), void *listenerContext,
                           int32_t *status);
void rl_quic_listener_close(RLListener *listener);

/// Connects to `host:port`, presenting this device's certificate.
RLConn *rl_quic_connect(const char *host, uint16_t port, const char *alpn, const char *certificateFile,
                        const char *keyFile, int32_t *status);

/// Sets the callbacks and their context; events before this are held and delivered then.
void rl_conn_set_callbacks(RLConn *connection, RLConnCallbacks callbacks, void *context);
/// Sends on the control stream (opened by whichever side spoke first). Copies `data`.
int32_t rl_conn_send_stream(RLConn *connection, const uint8_t *data, size_t length);
/// Sends one datagram. Copies `data`.
int32_t rl_conn_send_datagram(RLConn *connection, const uint8_t *data, size_t length);
/// Closes the connection; `closed` follows.
void rl_conn_close(RLConn *connection);

// MARK: Identity (a self-signed P-256 certificate in PEM files)

/// Makes a self-signed P-256 certificate for `commonName`, valid 30 years for TLS server and client use, and writes
/// it and its key (mode 0600) as PEM. Returns 0 on success.
int32_t rl_identity_create(const char *certificateFile, const char *keyFile, const char *commonName);
/// The certificate's DER bytes, to free with `rl_free`; NULL if the file isn't a certificate.
uint8_t *rl_identity_der(const char *certificateFile, size_t *length);
/// Signs `message` (ECDSA over SHA-256) with the key in `keyFile`. The signature is to free with `rl_free`; NULL on failure.
uint8_t *rl_identity_sign(const char *keyFile, const uint8_t *message, size_t messageLength, size_t *length);
/// 1 if `signature` is the certificate's key signing `message`, else 0.
int32_t rl_identity_verify(
  const char *certificateFile, const uint8_t *message, size_t messageLength, const uint8_t *signature,
  size_t signatureLength);

// MARK: H.264 (x264)

typedef struct RLEncoder RLEncoder;

/// Called with each encoded frame: Annex B bytes, whether it's a keyframe, and its time.
typedef void (*RLEncodedFn)(void *context, const uint8_t *data, size_t length, int32_t keyframe, int64_t time);

/// A low-latency H.264 encoder for NV12 frames of this size.
RLEncoder *rl_encoder_create(int32_t width, int32_t height, int32_t fps, int32_t bitrate, int32_t *status);
/// Encodes one NV12 frame (width × height luma, then interleaved CbCr); output comes to `encoded` before it returns.
int32_t rl_encoder_encode(RLEncoder *encoder, const uint8_t *nv12, int64_t time, int32_t keyframe,
                          RLEncodedFn encoded, void *context);
void rl_encoder_set_bitrate(RLEncoder *encoder, int32_t bitrate);
void rl_encoder_destroy(RLEncoder *encoder);

// MARK: X11 desktop

typedef struct RLDisplay RLDisplay;

/// Opens the X display (`name` NULL: $DISPLAY). One per thread that uses it.
RLDisplay *rl_display_open(const char *name);
void rl_display_close(RLDisplay *display);
/// The root window's size.
void rl_display_size(RLDisplay *display, int32_t *width, int32_t *height);

/// A window's pixels (XComposite keeps covered windows' contents), or the whole screen when `window` is 0, as BGRA,
/// `stride` bytes a row; a GTK window's invisible shadow (_GTK_FRAME_EXTENTS) is cropped off. Fills `x`, `y` (where
/// that is on the screen), `width`, `height` and `stride`; returns a buffer to free with `rl_free`, or NULL.
uint8_t *rl_capture(RLDisplay *display, uint64_t window, int32_t *x, int32_t *y, int32_t *width, int32_t *height,
                    int32_t *stride);

/// The default output's sound (its monitor, through libpulse-simple loaded at run time): 48 kHz stereo float in
/// 10 ms chunks, on a thread of its own. NULL when there's no PulseAudio or PipeWire server.
typedef struct RLAudio RLAudio;
typedef void (*RLAudioFn)(void *context, const float *samples, int32_t frames, int32_t channels, int32_t rate);
RLAudio *rl_audio_start(RLAudioFn callback, void *context);
void rl_audio_stop(RLAudio *audio);

/// The visible part of a window on the screen (without a GTK shadow); 0 if it's gone.
int32_t rl_window_bounds(RLDisplay *display, uint64_t window, int32_t *x, int32_t *y, int32_t *width,
                         int32_t *height);

/// Resizes a window so its visible part is `width`×`height` pixels; 1 once it is, 0 when it didn't change in a second.
int32_t rl_window_resize(RLDisplay *display, uint64_t window, int32_t width, int32_t height);

/// The window manager's client windows (_NET_CLIENT_LIST, bottom to top as stacked), normal ones that aren't
/// minimized. Fills `count`; free the list with `rl_free`.
uint64_t *rl_windows(RLDisplay *display, int32_t *count);
/// A window's title (UTF-8, _NET_WM_NAME or WM_NAME) into `buffer`; its process (_NET_WM_PID), or 0.
int32_t rl_window_info(RLDisplay *display, uint64_t window, char *title, size_t titleSize);
/// Asks the window manager to raise and focus `window` (_NET_ACTIVE_WINDOW), and waits until it has.
void rl_window_activate(RLDisplay *display, uint64_t window);

/// Moves the pointer to screen pixels.
void rl_pointer_move(RLDisplay *display, int32_t x, int32_t y);
/// Presses or releases X button `button` (1 left, 2 middle, 3 right, 4–7 wheel).
void rl_pointer_button(RLDisplay *display, int32_t button, int32_t down);
/// Presses or releases the key with this keysym.
void rl_key(RLDisplay *display, uint32_t keysym, int32_t down);
/// Types one Unicode character: as its key (with Shift or AltGr when the layout needs it) or, when the layout has
/// none, through a spare keycode remapped for the moment.
void rl_type_character(RLDisplay *display, uint32_t codepoint);
void rl_flush(RLDisplay *display);

// MARK: Video decoding (libavcodec), for the viewer

typedef struct RLDecoder RLDecoder;
/// A decoded picture as top-down BGRA, `width * 4` bytes a row, valid during the call.
typedef void (*RLDecodedFn)(void *context, const uint8_t *bgra, int32_t width, int32_t height, int64_t time);
/// An H.264 decoder, or HEVC when `hevc` is 1.
RLDecoder *rl_decoder_create(int32_t hevc, int32_t *status);
/// One access unit in Annex B; pictures come out through `decoded` before it returns.
int32_t rl_decoder_decode(RLDecoder *decoder, const uint8_t *annexB, size_t length, int64_t time, RLDecodedFn decoded,
                          void *context);
void rl_decoder_flush(RLDecoder *decoder);
void rl_decoder_destroy(RLDecoder *decoder);

// MARK: Viewer window (X11)

typedef struct RLViewer RLViewer;

typedef enum RLViewerEventType {
  RLViewerEventMove = 1,
  RLViewerEventButton,
  RLViewerEventKey,
  RLViewerEventFocusLost,
  RLViewerEventClose,
} RLViewerEventType;

typedef struct RLViewerEvent {
  RLViewerEventType type;
  /// The pointer, 0...1 of the picture.
  float x, y;
  /// X button: 1 left, 2 middle, 3 right, 4–7 wheel.
  int32_t button;
  int32_t down;
  /// The key's unshifted keysym.
  uint32_t keysym;
  /// Held modifiers: 1 Shift, 2 Control, 4 Alt, 8 Super, 16 Caps Lock.
  int32_t modifiers;
  /// What a key press types (UTF-8), if anything.
  char text[32];
} RLViewerEvent;

/// Opens a window on $DISPLAY.
RLViewer *rl_viewer_open(const char *title, int32_t width, int32_t height);
void rl_viewer_set_title(RLViewer *viewer, const char *title);
/// Shows a picture (top-down BGRA, `width * 4` bytes a row); copies it. Any thread.
void rl_viewer_present(RLViewer *viewer, const uint8_t *bgra, int32_t width, int32_t height);
/// Waits for the next input event, drawing pictures and handling resizes meanwhile. Returns 1.
int32_t rl_viewer_next_event(RLViewer *viewer, RLViewerEvent *event);
void rl_viewer_close(RLViewer *viewer);

// MARK: Pixels

/// BGRA (top-down, `stride` bytes a row) of `sourceWidth`×`sourceHeight` → NV12 of `width`×`height` (even, scaled
/// down when smaller), BT.601 limited range.
void rl_bgra_to_nv12(const uint8_t *bgra, int32_t stride, int32_t sourceWidth, int32_t sourceHeight, uint8_t *nv12,
                     int32_t width, int32_t height);

/// Line-buffers stdout, so a log file or pipe gets each line as it's printed.
void rl_line_buffer_stdout(void);

void rl_free(void *pointer);

#ifdef __cplusplus
}
#endif
#endif
