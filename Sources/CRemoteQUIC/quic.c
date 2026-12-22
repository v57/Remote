// QUIC through msquic on Linux and Android, speaking what Remote's Apple side speaks over Network.framework: ALPN
// "v57remote", TLS 1.3 with a self-signed certificate on each side (any accepted; the session pins fingerprints),
// one bidirectional stream for control messages and DATAGRAM frames for video.
// The certificates come and go as DER (QUIC_CREDENTIAL_FLAG_USE_PORTABLE_CERTIFICATES), named through OpenSSL.
#ifdef __linux__
#define _GNU_SOURCE
#include "CRemoteQUIC.h"
#include "msquic/msquic.h"
#include "openssl_names.h"
#include <dlfcn.h>
#include <openssl/x509.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const QUIC_API_TABLE *MsQuic;
static HQUIC Registration;

#ifndef __ANDROID__
typedef QUIC_STATUS(QUIC_API *MsQuicOpenVersionFn)(uint32_t, const void **);
#endif

int32_t rl_quic_open(const char *path) {
  if (MsQuic) return 0;
#ifdef __ANDROID__
  QUIC_STATUS status = MsQuicOpenVersion(QUIC_API_VERSION_2, (const void **)&MsQuic);
#else
  void *module = dlopen(path ? path : "libmsquic.so.2", RTLD_NOW | RTLD_LOCAL);
  if (!module) {
    fprintf(stderr, "Remote: %s\n", dlerror());
    return -2;
  }
  MsQuicOpenVersionFn open = (MsQuicOpenVersionFn)dlsym(module, "MsQuicOpenVersion");
  if (!open) return -3;
  QUIC_STATUS status = open(QUIC_API_VERSION_2, (const void **)&MsQuic);
#endif
  if (QUIC_FAILED(status)) return (int32_t)status;
  QUIC_REGISTRATION_CONFIG config = {"remote", QUIC_EXECUTION_PROFILE_LOW_LATENCY};
  status = MsQuic->RegistrationOpen(&config, &Registration);
  return QUIC_FAILED(status) ? (int32_t)status : 0;
}

// MARK: Connections

struct RLConn {
  HQUIC connection;
  HQUIC stream;
  HQUIC configuration;
  int server;
  /// Guards `stream`, `streamEnded` and `closed`, and is held while a handle is used: msquic frees the handles on its own
  /// threads once a stream or the connection is over.
  pthread_mutex_t handles;
  int streamEnded;
  int closed;
  /// Guards the callbacks.
  pthread_mutex_t lock;
  RLConnCallbacks callbacks;
  void *context;
  uint8_t *certificate;
  size_t certificateLength;
  char name[256];
  char reason[160];
};

static QUIC_STATUS QUIC_API StreamCallback(HQUIC stream, void *context, QUIC_STREAM_EVENT *event);
typedef struct RLPeerStream RLPeerStream;
struct RLPeerStream {
  RLConn *conn;
  uint8_t head[4];
  uint32_t count;
  int role;  // 0 unknown, 1 control, 2 ignored
};

static QUIC_STATUS QUIC_API PeerStreamCallback(HQUIC stream, void *context, QUIC_STREAM_EVENT *event);

static void Deliver(RLConn *c, int kind, const uint8_t *data, size_t length) {
  pthread_mutex_lock(&c->lock);
  RLConnCallbacks callbacks = c->callbacks;
  void *context = c->context;
  pthread_mutex_unlock(&c->lock);
  switch (kind) {
  case 0:
    if (callbacks.ready) callbacks.ready(context, c->certificate, c->certificateLength, c->name);
    break;
  case 1:
    if (callbacks.stream) callbacks.stream(context, data, length);
    break;
  case 2:
    if (callbacks.datagram) callbacks.datagram(context, data, length);
    break;
  case 3:
    if (callbacks.closed) callbacks.closed(context, c->reason[0] ? c->reason : NULL);
    break;
  }
}

static void KeepCertificate(RLConn *c, QUIC_CERTIFICATE *certificate) {
  // Portable certificates: a QUIC_BUFFER of DER.
  const QUIC_BUFFER *der = (const QUIC_BUFFER *)certificate;
  if (!der || !der->Buffer || der->Length == 0) return;
  free(c->certificate);
  c->certificate = malloc(der->Length);
  memcpy(c->certificate, der->Buffer, der->Length);
  c->certificateLength = der->Length;
  const unsigned char *p = der->Buffer;
  X509 *x509 = d2i_X509(NULL, &p, der->Length);
  c->name[0] = 0;
  if (x509) {
    X509_NAME_get_text_by_NID(X509_get_subject_name(x509), NID_commonName, c->name, sizeof(c->name));
    X509_free(x509);
  }
}

static QUIC_STATUS QUIC_API ConnectionCallback(HQUIC connection, void *context, QUIC_CONNECTION_EVENT *event) {
  RLConn *c = (RLConn *)context;
  switch (event->Type) {
  case QUIC_CONNECTION_EVENT_PEER_CERTIFICATE_RECEIVED:
    KeepCertificate(c, event->PEER_CERTIFICATE_RECEIVED.Certificate);
    return QUIC_STATUS_SUCCESS;  // any certificate: the session decides on its fingerprint
  case QUIC_CONNECTION_EVENT_CONNECTED:
    Deliver(c, 0, NULL, 0);
    break;
  case QUIC_CONNECTION_EVENT_PEER_STREAM_STARTED:
    {
      // Network.framework opens more than the control stream (its datagram flow brings one), so a stream is the
      // control stream once its first bytes are the magic; the others are read and dropped.
      RLPeerStream *peer = calloc(1, sizeof(RLPeerStream));
      peer->conn = c;
      MsQuic->SetCallbackHandler(event->PEER_STREAM_STARTED.Stream, (void *)PeerStreamCallback, peer);
    }
    break;
  case QUIC_CONNECTION_EVENT_DATAGRAM_RECEIVED:
    Deliver(c, 2, event->DATAGRAM_RECEIVED.Buffer->Buffer, event->DATAGRAM_RECEIVED.Buffer->Length);
    break;
  case QUIC_CONNECTION_EVENT_DATAGRAM_SEND_STATE_CHANGED:
    if (QUIC_DATAGRAM_SEND_STATE_IS_FINAL(event->DATAGRAM_SEND_STATE_CHANGED.State)) {
      free(event->DATAGRAM_SEND_STATE_CHANGED.ClientContext);
    }
    break;
  case QUIC_CONNECTION_EVENT_SHUTDOWN_INITIATED_BY_TRANSPORT:
    snprintf(c->reason, sizeof(c->reason), "connection failed: 0x%lx (error 0x%llx)",
             (unsigned long)event->SHUTDOWN_INITIATED_BY_TRANSPORT.Status,
             (unsigned long long)event->SHUTDOWN_INITIATED_BY_TRANSPORT.ErrorCode);
    break;
  case QUIC_CONNECTION_EVENT_SHUTDOWN_INITIATED_BY_PEER:
    if (event->SHUTDOWN_INITIATED_BY_PEER.ErrorCode != 0) {
      snprintf(c->reason, sizeof(c->reason), "the peer closed with 0x%llx",
               (unsigned long long)event->SHUTDOWN_INITIATED_BY_PEER.ErrorCode);
    }
    break;
  case QUIC_CONNECTION_EVENT_SHUTDOWN_COMPLETE:
    // Once this has the lock, no send or close is using the handle any more, and none starts.
    pthread_mutex_lock(&c->handles);
    c->closed = 1;
    pthread_mutex_unlock(&c->handles);
    Deliver(c, 3, NULL, 0);
    if (!event->SHUTDOWN_COMPLETE.AppCloseInProgress) MsQuic->ConnectionClose(connection);
    // The RLConn stays allocated: Swift may still hold it (sends then see `closed`).
    break;
  default:
    break;
  }
  return QUIC_STATUS_SUCCESS;
}

/// The control stream is over: msquic frees its handle next, so nothing may send on it.
static void EndStream(RLConn *c, HQUIC stream) {
  pthread_mutex_lock(&c->handles);
  if (c->stream == stream) {
    c->stream = NULL;
    c->streamEnded = 1;
  }
  pthread_mutex_unlock(&c->handles);
}

static QUIC_STATUS QUIC_API StreamCallback(HQUIC stream, void *context, QUIC_STREAM_EVENT *event) {
  RLConn *c = (RLConn *)context;
  switch (event->Type) {
  case QUIC_STREAM_EVENT_RECEIVE:
    for (uint32_t i = 0; i < event->RECEIVE.BufferCount; i++) {
      Deliver(c, 1, event->RECEIVE.Buffers[i].Buffer, event->RECEIVE.Buffers[i].Length);
    }
    break;
  case QUIC_STREAM_EVENT_SEND_COMPLETE:
    free(event->SEND_COMPLETE.ClientContext);
    break;
  case QUIC_STREAM_EVENT_PEER_SEND_SHUTDOWN:
  case QUIC_STREAM_EVENT_PEER_SEND_ABORTED:
    // The control stream ending ends the session, as on the Apple side.
    MsQuic->ConnectionShutdown(c->connection, QUIC_CONNECTION_SHUTDOWN_FLAG_NONE, 0);
    break;
  case QUIC_STREAM_EVENT_SHUTDOWN_COMPLETE:
    EndStream(c, stream);
    if (!event->SHUTDOWN_COMPLETE.AppCloseInProgress) MsQuic->StreamClose(stream);
    break;
  default:
    break;
  }
  return QUIC_STATUS_SUCCESS;
}

static QUIC_STATUS QUIC_API PeerStreamCallback(HQUIC stream, void *context, QUIC_STREAM_EVENT *event) {
  RLPeerStream *peer = (RLPeerStream *)context;
  RLConn *c = peer->conn;
  switch (event->Type) {
  case QUIC_STREAM_EVENT_RECEIVE:
    for (uint32_t i = 0; i < event->RECEIVE.BufferCount; i++) {
      const uint8_t *data = event->RECEIVE.Buffers[i].Buffer;
      uint32_t length = event->RECEIVE.Buffers[i].Length;
      if (peer->role == 0) {
        while (peer->count < 4 && length > 0) {
          peer->head[peer->count++] = *data++;
          length--;
        }
        if (peer->count < 4) continue;
        pthread_mutex_lock(&c->handles);
        int isControl = memcmp(peer->head, "RMS1", 4) == 0 && !c->stream && !c->streamEnded;
        if (isControl) c->stream = stream;
        pthread_mutex_unlock(&c->handles);
        if (isControl) {
          peer->role = 1;
          Deliver(c, 1, peer->head, 4);
        } else {
          peer->role = 2;
        }
      }
      if (peer->role == 1 && length > 0) Deliver(c, 1, data, length);
    }
    break;
  case QUIC_STREAM_EVENT_SEND_COMPLETE:
    free(event->SEND_COMPLETE.ClientContext);
    break;
  case QUIC_STREAM_EVENT_PEER_SEND_SHUTDOWN:
  case QUIC_STREAM_EVENT_PEER_SEND_ABORTED:
    if (peer->role == 1) MsQuic->ConnectionShutdown(c->connection, QUIC_CONNECTION_SHUTDOWN_FLAG_NONE, 0);
    break;
  case QUIC_STREAM_EVENT_SHUTDOWN_COMPLETE:
    EndStream(c, stream);
    if (!event->SHUTDOWN_COMPLETE.AppCloseInProgress) MsQuic->StreamClose(stream);
    free(peer);
    break;
  default:
    break;
  }
  return QUIC_STATUS_SUCCESS;
}

static RLConn *NewConn(HQUIC connection, HQUIC configuration, int server) {
  RLConn *c = calloc(1, sizeof(RLConn));
  c->connection = connection;
  c->configuration = configuration;
  c->server = server;
  pthread_mutex_init(&c->lock, NULL);
  pthread_mutex_init(&c->handles, NULL);
  return c;
}

void rl_conn_set_callbacks(RLConn *c, RLConnCallbacks callbacks, void *context) {
  pthread_mutex_lock(&c->lock);
  c->callbacks = callbacks;
  c->context = context;
  pthread_mutex_unlock(&c->lock);
}

/// One allocation holding the QUIC_BUFFER and a copy of the bytes, freed when msquic is done with it.
static QUIC_BUFFER *CopyBuffer(const uint8_t *data, size_t length) {
  QUIC_BUFFER *buffer = malloc(sizeof(QUIC_BUFFER) + length);
  buffer->Length = (uint32_t)length;
  buffer->Buffer = (uint8_t *)(buffer + 1);
  memcpy(buffer->Buffer, data, length);
  return buffer;
}

/// With `handles` held. msquic only queues these calls, so the callbacks that take the lock don't wait on it for long.
static QUIC_STATUS SendStream(RLConn *c, QUIC_BUFFER *buffer) {
  if (c->closed || c->streamEnded) return QUIC_STATUS_INVALID_STATE;
  if (!c->stream) {
    // The side that speaks first opens the control stream (a viewer on Windows).
    QUIC_STATUS status = MsQuic->StreamOpen(c->connection, QUIC_STREAM_OPEN_FLAG_NONE, StreamCallback, c, &c->stream);
    if (QUIC_FAILED(status)) return status;
    status = MsQuic->StreamStart(c->stream, QUIC_STREAM_START_FLAG_NONE);
    if (QUIC_FAILED(status)) return status;
  }
  return MsQuic->StreamSend(c->stream, buffer, 1, QUIC_SEND_FLAG_NONE, buffer);
}

int32_t rl_conn_send_stream(RLConn *c, const uint8_t *data, size_t length) {
  QUIC_BUFFER *buffer = CopyBuffer(data, length);
  pthread_mutex_lock(&c->handles);
  QUIC_STATUS status = SendStream(c, buffer);
  pthread_mutex_unlock(&c->handles);
  if (QUIC_FAILED(status)) free(buffer);
  return QUIC_FAILED(status) ? (int32_t)status : 0;
}

int32_t rl_conn_send_datagram(RLConn *c, const uint8_t *data, size_t length) {
  QUIC_BUFFER *buffer = CopyBuffer(data, length);
  pthread_mutex_lock(&c->handles);
  QUIC_STATUS status = c->closed ? QUIC_STATUS_INVALID_STATE
                                 : MsQuic->DatagramSend(c->connection, buffer, 1, QUIC_SEND_FLAG_NONE, buffer);
  pthread_mutex_unlock(&c->handles);
  if (QUIC_FAILED(status)) free(buffer);
  return QUIC_FAILED(status) ? (int32_t)status : 0;
}

void rl_conn_close(RLConn *c) {
  pthread_mutex_lock(&c->handles);
  if (!c->closed) MsQuic->ConnectionShutdown(c->connection, QUIC_CONNECTION_SHUTDOWN_FLAG_NONE, 0);
  pthread_mutex_unlock(&c->handles);
}

// MARK: Configuration

static HQUIC OpenConfiguration(const char *alpn, const RLCredential *identity, int server, int32_t *status) {
  QUIC_BUFFER alpnBuffer = {(uint32_t)strlen(alpn), (uint8_t *)alpn};
  QUIC_SETTINGS settings = {0};
  settings.IdleTimeoutMs = 15000;
  settings.IsSet.IdleTimeoutMs = TRUE;
  settings.KeepAliveIntervalMs = 4000;
  settings.IsSet.KeepAliveIntervalMs = TRUE;
  settings.DatagramReceiveEnabled = TRUE;
  settings.IsSet.DatagramReceiveEnabled = TRUE;
  settings.PeerBidiStreamCount = 8;
  settings.IsSet.PeerBidiStreamCount = TRUE;
  settings.PeerUnidiStreamCount = 8;
  settings.IsSet.PeerUnidiStreamCount = TRUE;
  HQUIC configuration = NULL;
  QUIC_STATUS s = MsQuic->ConfigurationOpen(Registration, &alpnBuffer, 1, &settings, sizeof(settings), NULL, &configuration);
  if (QUIC_FAILED(s)) {
    *status = (int32_t)s;
    return NULL;
  }
  QUIC_CREDENTIAL_CONFIG credential = {0};
  QUIC_CERTIFICATE_FILE file = {identity->keyFile, identity->certificateFile};
  QUIC_CERTIFICATE_PKCS12 pkcs12 = {identity->pkcs12, (uint32_t)identity->pkcs12Length, NULL};
  if (identity->pkcs12) {
    credential.Type = QUIC_CREDENTIAL_TYPE_CERTIFICATE_PKCS12;
    credential.CertificatePkcs12 = &pkcs12;
  } else {
    credential.Type = QUIC_CREDENTIAL_TYPE_CERTIFICATE_FILE;
    credential.CertificateFile = &file;
  }
  credential.Flags = QUIC_CREDENTIAL_FLAG_INDICATE_CERTIFICATE_RECEIVED | QUIC_CREDENTIAL_FLAG_NO_CERTIFICATE_VALIDATION |
                     QUIC_CREDENTIAL_FLAG_USE_PORTABLE_CERTIFICATES;
  credential.Flags |= server ? QUIC_CREDENTIAL_FLAG_REQUIRE_CLIENT_AUTHENTICATION : QUIC_CREDENTIAL_FLAG_CLIENT;
  s = MsQuic->ConfigurationLoadCredential(configuration, &credential);
  if (QUIC_FAILED(s)) {
    MsQuic->ConfigurationClose(configuration);
    *status = (int32_t)s;
    return NULL;
  }
  *status = 0;
  return configuration;
}

// MARK: Listener

struct RLListener {
  HQUIC listener;
  HQUIC configuration;
  void (*accept)(void *, RLConn *);
  void *context;
};

static QUIC_STATUS QUIC_API ListenerCallback(HQUIC listener, void *context, QUIC_LISTENER_EVENT *event) {
  RLListener *l = (RLListener *)context;
  if (event->Type != QUIC_LISTENER_EVENT_NEW_CONNECTION) return QUIC_STATUS_SUCCESS;
  HQUIC connection = event->NEW_CONNECTION.Connection;
  RLConn *c = NewConn(connection, l->configuration, 1);
  MsQuic->SetCallbackHandler(connection, (void *)ConnectionCallback, c);
  l->accept(l->context, c);
  return MsQuic->ConnectionSetConfiguration(connection, l->configuration);
}

RLListener *rl_quic_listen(uint16_t port, const char *alpn, const RLCredential *credential,
                           void (*accept)(void *, RLConn *), void *listenerContext, int32_t *status) {
  if (!MsQuic) {
    *status = -1;
    return NULL;
  }
  HQUIC configuration = OpenConfiguration(alpn, credential, 1, status);
  if (!configuration) return NULL;
  RLListener *l = calloc(1, sizeof(RLListener));
  l->configuration = configuration;
  l->accept = accept;
  l->context = listenerContext;
  QUIC_STATUS s = MsQuic->ListenerOpen(Registration, ListenerCallback, l, &l->listener);
  if (QUIC_FAILED(s)) {
    *status = (int32_t)s;
    return NULL;
  }
  QUIC_ADDR address = {0};
  QuicAddrSetFamily(&address, QUIC_ADDRESS_FAMILY_UNSPEC);
  QuicAddrSetPort(&address, port);
  QUIC_BUFFER alpnBuffer = {(uint32_t)strlen(alpn), (uint8_t *)alpn};
  s = MsQuic->ListenerStart(l->listener, &alpnBuffer, 1, &address);
  if (QUIC_FAILED(s)) {
    *status = (int32_t)s;
    MsQuic->ListenerClose(l->listener);
    return NULL;
  }
  *status = 0;
  return l;
}

void rl_quic_listener_close(RLListener *l) {
  if (!l) return;
  MsQuic->ListenerClose(l->listener);
}

RLConn *rl_quic_connect(const char *host, uint16_t port, const char *alpn, const RLCredential *credential,
                        int32_t *status) {
  if (!MsQuic) {
    *status = -1;
    return NULL;
  }
  HQUIC configuration = OpenConfiguration(alpn, credential, 0, status);
  if (!configuration) return NULL;
  HQUIC connection = NULL;
  RLConn *c = NewConn(NULL, configuration, 0);
  QUIC_STATUS s = MsQuic->ConnectionOpen(Registration, ConnectionCallback, c, &connection);
  if (QUIC_FAILED(s)) {
    *status = (int32_t)s;
    return NULL;
  }
  c->connection = connection;
  s = MsQuic->ConnectionStart(connection, configuration, QUIC_ADDRESS_FAMILY_UNSPEC, host, port);
  *status = QUIC_FAILED(s) ? (int32_t)s : 0;
  return QUIC_FAILED(s) ? NULL : c;
}

#endif
