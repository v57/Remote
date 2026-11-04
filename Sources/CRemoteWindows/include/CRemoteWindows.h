// Windows pieces of the Remote host in C, where the Windows APIs (COM, msquic's unions and buffer lifetimes) are
// plain: QUIC through msquic, H.264 through Media Foundation, window and screen capture through GDI.
#pragma once
#include <stdint.h>
#include <stddef.h>

#ifdef _WIN32
#include <wchar.h>

#ifdef __cplusplus
extern "C" {
#endif

// MARK: QUIC (msquic.dll, the copy .NET ships)

typedef struct RWConn RWConn;
typedef struct RWListener RWListener;

/// Events of one connection, called on msquic's threads. `context` is what `rw_conn_set_context` set.
typedef struct RWConnCallbacks {
  /// The handshake finished; `certificate` is the peer's certificate (DER), `name` its subject's common name.
  void (*ready)(void *context, const uint8_t *certificate, size_t certificateLength, const char *name);
  /// Bytes on the connection's first bidirectional stream (the control stream).
  void (*stream)(void *context, const uint8_t *data, size_t length);
  void (*datagram)(void *context, const uint8_t *data, size_t length);
  /// The connection ended; `reason` is NULL when it closed cleanly.
  void (*closed)(void *context, const char *reason);
} RWConnCallbacks;

/// Loads msquic. Returns 0 on success, or an HRESULT-style status.
int32_t rw_quic_open(const wchar_t *dllPath);

/// Listens on `port` (all addresses) for ALPN `alpn` with this device's certificate (a context from
/// `rw_identity_find`), requiring and accepting any client certificate. New connections come to `accept`.
RWListener *rw_quic_listen(uint16_t port, const char *alpn, const void *certificate,
                           void (*accept)(void *listenerContext, RWConn *connection), void *listenerContext,
                           int32_t *status);
void rw_quic_listener_close(RWListener *listener);

/// Connects to `host:port` (a viewer on Windows), presenting this device's certificate.
RWConn *rw_quic_connect(const char *host, uint16_t port, const char *alpn, const void *certificate,
                        int32_t *status);

/// Sets the callbacks and their context; events before this are held and delivered then.
void rw_conn_set_callbacks(RWConn *connection, RWConnCallbacks callbacks, void *context);
/// Sends on the control stream (opened by whichever side spoke first). Copies `data`.
int32_t rw_conn_send_stream(RWConn *connection, const uint8_t *data, size_t length);
/// Sends one datagram. Copies `data`. Datagrams over the path's limit are dropped.
int32_t rw_conn_send_datagram(RWConn *connection, const uint8_t *data, size_t length);
/// Closes the connection; `closed` follows. Frees it once msquic is done with it.
void rw_conn_close(RWConn *connection);

// MARK: Identity (a self-signed certificate in the user's certificate store)

/// The certificate whose friendly name is `friendlyName` in CurrentUser\My, with a private key; NULL if none.
/// Release it with `rw_identity_free`.
const void *rw_identity_find(const wchar_t *friendlyName);
/// The certificate's DER bytes (valid while the context lives).
const uint8_t *rw_identity_der(const void *certificate, size_t *length);
void rw_identity_free(const void *certificate);
/// Signs `message` (ECDSA over SHA-256) with the certificate's private key: the signature goes into `signature`, of
/// room `capacity`. Returns 0 on success.
int32_t rw_identity_sign(
  const void *certificate, const uint8_t *message, size_t messageLength, uint8_t *signature, size_t capacity,
  size_t *length);
/// 1 if `signature` is the certificate's key signing `message`, else 0.
int32_t rw_identity_verify(
  const void *certificate, const uint8_t *message, size_t messageLength, const uint8_t *signature,
  size_t signatureLength);

// MARK: H.264 (Media Foundation's encoder MFT)

typedef struct RWEncoder RWEncoder;

/// Called with each encoded frame: Annex B bytes, whether it's a keyframe, and its time (100 ns units).
typedef void (*RWEncodedFn)(void *context, const uint8_t *data, size_t length, int32_t keyframe, int64_t time);

/// A low-latency H.264 encoder for NV12 frames of this size. `hardware` reports whether a hardware MFT was found.
RWEncoder *rw_encoder_create(int32_t width, int32_t height, int32_t fps, int32_t bitrate, int32_t *hardware,
                             int32_t *status);
/// Encodes one NV12 frame (width × height luma, then interleaved CbCr); output comes to `encoded`, maybe later.
int32_t rw_encoder_encode(RWEncoder *encoder, const uint8_t *nv12, int64_t time, int32_t keyframe,
                          RWEncodedFn encoded, void *context);
void rw_encoder_set_bitrate(RWEncoder *encoder, int32_t bitrate);
void rw_encoder_destroy(RWEncoder *encoder);

// MARK: Video decoding (Media Foundation H.264), for the viewer

typedef struct RWDecoder RWDecoder;
/// A decoded picture as top-down BGRA, `width * 4` bytes a row, valid during the call.
typedef void (*RWDecodedFn)(void *context, const uint8_t *bgra, int32_t width, int32_t height, int64_t time);
RWDecoder *rw_decoder_create(int32_t *status);
/// One access unit in Annex B (start codes); pictures come out through `decoded` before it returns.
int32_t rw_decoder_decode(RWDecoder *decoder, const uint8_t *annexB, size_t length, int64_t time, RWDecodedFn decoded,
                          void *context);
void rw_decoder_flush(RWDecoder *decoder);
void rw_decoder_destroy(RWDecoder *decoder);

// MARK: Pixels and capture (GDI)

/// BGRA (top-down, `stride` bytes a row) of `sourceWidth`×`sourceHeight` → NV12 of `width`×`height` (even, scaled
/// down with a box filter when smaller), BT.601 limited range.
void rw_bgra_to_nv12(const uint8_t *bgra, int32_t stride, int32_t sourceWidth, int32_t sourceHeight, uint8_t *nv12,
                     int32_t width, int32_t height);

/// A window's pixels (PrintWindow with PW_RENDERFULLCONTENT: covered windows too), or the whole virtual screen
/// when `window` is NULL. Fills `width`, `height` and `stride`; returns a buffer to free with `rw_free`, or NULL.
uint8_t *rw_capture(void *window, int32_t *width, int32_t *height, int32_t *stride);
/// The visible part of a window in screen pixels (without the invisible resize borders); 0 if it's gone.
int32_t rw_window_bounds(void *window, int32_t *x, int32_t *y, int32_t *width, int32_t *height);
/// Resizes a window so its visible part is `width`×`height` pixels; 1 when it is, 0 when the app kept another size.
int32_t rw_window_resize(void *window, int32_t width, int32_t height);
void rw_free(void *pointer);

// MARK: Sound (WASAPI loopback)

/// What the default output plays, as float, on a thread of its own: chunks as the device delivers them (about every
/// 5 ms). NULL when there's no output device or it can't be opened.
typedef struct RWAudio RWAudio;
typedef void (*RWAudioFn)(void *context, const float *samples, int32_t frames, int32_t channels, int32_t rate);
RWAudio *rw_audio_start(RWAudioFn callback, void *context);
void rw_audio_stop(RWAudio *audio);

#ifdef __cplusplus
}
#endif
#endif
