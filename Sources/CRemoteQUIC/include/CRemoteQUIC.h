// QUIC through msquic for Linux (libmsquic.so.2, Microsoft's package, loaded at run time) and Android (built in:
// Scripts/build-msquic-android.sh), and the device identity it presents, made with OpenSSL.
#pragma once
#include <stdint.h>
#include <stddef.h>

#ifdef __linux__

#ifdef __cplusplus
extern "C" {
#endif

/// This device's certificate and key: PEM files (Linux), or a PKCS #12 in memory with no password (Android, where the
/// app keeps it encrypted).
typedef struct RLCredential {
  const char *certificateFile;
  const char *keyFile;
  const uint8_t *pkcs12;
  size_t pkcs12Length;
} RLCredential;

// MARK: QUIC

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

/// Loads msquic from `path` (NULL: libmsquic.so.2 on the library path; Android has it built in). Returns 0, or a QUIC
/// status.
int32_t rl_quic_open(const char *path);

/// Listens on `port` (all addresses) for ALPN `alpn`, presenting this certificate and requiring (and accepting) any
/// client certificate. New connections come to `accept`.
RLListener *rl_quic_listen(uint16_t port, const char *alpn, const RLCredential *credential,
                           void (*accept)(void *listenerContext, RLConn *connection), void *listenerContext,
                           int32_t *status);
void rl_quic_listener_close(RLListener *listener);

/// Connects to `host:port`, presenting this device's certificate.
RLConn *rl_quic_connect(const char *host, uint16_t port, const char *alpn, const RLCredential *credential,
                        int32_t *status);

/// Sets the callbacks and their context; events before this are held and delivered then.
void rl_conn_set_callbacks(RLConn *connection, RLConnCallbacks callbacks, void *context);
/// Sends on the control stream (opened by whichever side spoke first). Copies `data`.
int32_t rl_conn_send_stream(RLConn *connection, const uint8_t *data, size_t length);
/// Sends one datagram. Copies `data`.
int32_t rl_conn_send_datagram(RLConn *connection, const uint8_t *data, size_t length);
/// Closes the connection; `closed` follows.
void rl_conn_close(RLConn *connection);

// MARK: Identity (a self-signed P-256 certificate)

/// Makes a self-signed P-256 certificate for `commonName`, valid 30 years for TLS server and client use, and writes
/// it and its key (mode 0600) as PEM. Returns 0 on success.
int32_t rl_identity_create(const char *certificateFile, const char *keyFile, const char *commonName);
/// The same as a PKCS #12 with neither password nor encryption, for a caller that encrypts it. To free with
/// `rl_identity_free`; NULL on failure.
uint8_t *rl_identity_create_pkcs12(const char *commonName, size_t *length);
/// The certificate's DER bytes, to free with `rl_identity_free`; NULL if there is no certificate there.
uint8_t *rl_identity_der(const RLCredential *credential, size_t *length);
/// Signs `message` (ECDSA over SHA-256) with the key. To free with `rl_identity_free`; NULL on failure.
uint8_t *rl_identity_sign(const RLCredential *credential, const uint8_t *message, size_t messageLength, size_t *length);
/// 1 if `signature` is the certificate's key signing `message`, else 0.
int32_t rl_identity_verify(
  const RLCredential *credential, const uint8_t *message, size_t messageLength, const uint8_t *signature,
  size_t signatureLength);
void rl_identity_free(void *pointer);

#ifdef __cplusplus
}
#endif
#endif
