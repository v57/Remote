// QUIC for the Windows host through msquic, speaking what Remote's Apple side speaks over Network.framework: ALPN
// "v57remote", TLS 1.3 with a self-signed certificate on each side (any accepted; the session pins fingerprints),
// one bidirectional stream for control messages and DATAGRAM frames for video.
#ifdef _WIN32
#include <windows.h>
#include "CRemoteWindows.h"
#include "msquic.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wincrypt.h>
#include <bcrypt.h>
#include <ncrypt.h>

static const QUIC_API_TABLE *MsQuic;
static HQUIC Registration;

typedef QUIC_STATUS(QUIC_API *MsQuicOpenVersionFn)(uint32_t, const void **);

int32_t rw_quic_open(const wchar_t *dllPath) {
  if (MsQuic) return 0;
  HMODULE module = LoadLibraryW(dllPath ? dllPath : L"msquic.dll");
  if (!module) return (int32_t)HRESULT_FROM_WIN32(GetLastError());
  MsQuicOpenVersionFn open = (MsQuicOpenVersionFn)GetProcAddress(module, "MsQuicOpenVersion");
  if (!open) return (int32_t)HRESULT_FROM_WIN32(GetLastError());
  QUIC_STATUS status = open(QUIC_API_VERSION_2, (const void **)&MsQuic);
  if (QUIC_FAILED(status)) return (int32_t)status;
  QUIC_REGISTRATION_CONFIG config = {"remote", QUIC_EXECUTION_PROFILE_LOW_LATENCY};
  status = MsQuic->RegistrationOpen(&config, &Registration);
  return QUIC_FAILED(status) ? (int32_t)status : 0;
}

// MARK: Connections

struct RWConn {
  HQUIC connection;
  HQUIC stream;
  HQUIC configuration;
  int server;
  volatile LONG closed;
  CRITICAL_SECTION lock;
  RWConnCallbacks callbacks;
  void *context;
  uint8_t *certificate;
  size_t certificateLength;
  char name[256];
  char reason[160];
};

static QUIC_STATUS QUIC_API StreamCallback(HQUIC stream, void *context, QUIC_STREAM_EVENT *event);
typedef struct RWPeerStream RWPeerStream;
struct RWPeerStream {
  RWConn *conn;
  uint8_t head[4];
  uint32_t count;
  int role;  // 0 unknown, 1 control, 2 ignored
};

static QUIC_STATUS QUIC_API PeerStreamCallback(HQUIC stream, void *context, QUIC_STREAM_EVENT *event);

static void Deliver(RWConn *c, int kind, const uint8_t *data, size_t length) {
  EnterCriticalSection(&c->lock);
  RWConnCallbacks callbacks = c->callbacks;
  void *context = c->context;
  LeaveCriticalSection(&c->lock);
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

static void KeepCertificate(RWConn *c, QUIC_CERTIFICATE *certificate) {
  // Schannel hands over a CERT_CONTEXT.
  const CERT_CONTEXT *cert = (const CERT_CONTEXT *)certificate;
  if (!cert || !cert->pbCertEncoded) return;
  free(c->certificate);
  c->certificate = malloc(cert->cbCertEncoded);
  memcpy(c->certificate, cert->pbCertEncoded, cert->cbCertEncoded);
  c->certificateLength = cert->cbCertEncoded;
  CertGetNameStringA(cert, CERT_NAME_SIMPLE_DISPLAY_TYPE, 0, NULL, c->name, sizeof(c->name));
}

static QUIC_STATUS QUIC_API ConnectionCallback(HQUIC connection, void *context, QUIC_CONNECTION_EVENT *event) {
  RWConn *c = (RWConn *)context;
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
      RWPeerStream *peer = calloc(1, sizeof(RWPeerStream));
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
    InterlockedExchange(&c->closed, 1);
    Deliver(c, 3, NULL, 0);
    if (!event->SHUTDOWN_COMPLETE.AppCloseInProgress) MsQuic->ConnectionClose(connection);
    // The RWConn stays allocated: Swift may still hold it (sends then see `closed`).
    break;
  default:
    break;
  }
  return QUIC_STATUS_SUCCESS;
}

static QUIC_STATUS QUIC_API StreamCallback(HQUIC stream, void *context, QUIC_STREAM_EVENT *event) {
  RWConn *c = (RWConn *)context;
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
    if (!event->SHUTDOWN_COMPLETE.AppCloseInProgress) MsQuic->StreamClose(stream);
    break;
  default:
    break;
  }
  return QUIC_STATUS_SUCCESS;
}

static QUIC_STATUS QUIC_API PeerStreamCallback(HQUIC stream, void *context, QUIC_STREAM_EVENT *event) {
  RWPeerStream *peer = (RWPeerStream *)context;
  RWConn *c = peer->conn;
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
        if (memcmp(peer->head, "RMS1", 4) == 0 && !c->stream) {
          peer->role = 1;
          c->stream = stream;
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
    if (!event->SHUTDOWN_COMPLETE.AppCloseInProgress) MsQuic->StreamClose(stream);
    free(peer);
    break;
  default:
    break;
  }
  return QUIC_STATUS_SUCCESS;
}

static RWConn *NewConn(HQUIC connection, HQUIC configuration, int server) {
  RWConn *c = calloc(1, sizeof(RWConn));
  c->connection = connection;
  c->configuration = configuration;
  c->server = server;
  InitializeCriticalSection(&c->lock);
  return c;
}

void rw_conn_set_callbacks(RWConn *c, RWConnCallbacks callbacks, void *context) {
  EnterCriticalSection(&c->lock);
  c->callbacks = callbacks;
  c->context = context;
  LeaveCriticalSection(&c->lock);
}

/// One allocation holding the QUIC_BUFFER and a copy of the bytes, freed when msquic is done with it.
static QUIC_BUFFER *CopyBuffer(const uint8_t *data, size_t length) {
  QUIC_BUFFER *buffer = malloc(sizeof(QUIC_BUFFER) + length);
  buffer->Length = (uint32_t)length;
  buffer->Buffer = (uint8_t *)(buffer + 1);
  memcpy(buffer->Buffer, data, length);
  return buffer;
}

int32_t rw_conn_send_stream(RWConn *c, const uint8_t *data, size_t length) {
  if (c->closed) return -1;
  if (!c->stream) {
    // The side that speaks first opens the control stream (a viewer on Windows).
    QUIC_STATUS status = MsQuic->StreamOpen(c->connection, QUIC_STREAM_OPEN_FLAG_NONE, StreamCallback, c, &c->stream);
    if (QUIC_FAILED(status)) return (int32_t)status;
    status = MsQuic->StreamStart(c->stream, QUIC_STREAM_START_FLAG_NONE);
    if (QUIC_FAILED(status)) return (int32_t)status;
  }
  QUIC_BUFFER *buffer = CopyBuffer(data, length);
  QUIC_STATUS status = MsQuic->StreamSend(c->stream, buffer, 1, QUIC_SEND_FLAG_NONE, buffer);
  if (QUIC_FAILED(status)) free(buffer);
  return QUIC_FAILED(status) ? (int32_t)status : 0;
}

int32_t rw_conn_send_datagram(RWConn *c, const uint8_t *data, size_t length) {
  if (c->closed) return -1;
  QUIC_BUFFER *buffer = CopyBuffer(data, length);
  QUIC_STATUS status = MsQuic->DatagramSend(c->connection, buffer, 1, QUIC_SEND_FLAG_NONE, buffer);
  if (QUIC_FAILED(status)) free(buffer);
  return QUIC_FAILED(status) ? (int32_t)status : 0;
}

void rw_conn_close(RWConn *c) {
  if (c->closed) return;
  MsQuic->ConnectionShutdown(c->connection, QUIC_CONNECTION_SHUTDOWN_FLAG_NONE, 0);
}

// MARK: Configuration

static HQUIC OpenConfiguration(const char *alpn, const void *certificate, int server, int32_t *status) {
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
  credential.Type = QUIC_CREDENTIAL_TYPE_CERTIFICATE_CONTEXT;
  credential.CertificateContext = (QUIC_CERTIFICATE *)certificate;
  credential.Flags = QUIC_CREDENTIAL_FLAG_INDICATE_CERTIFICATE_RECEIVED | QUIC_CREDENTIAL_FLAG_NO_CERTIFICATE_VALIDATION;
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

struct RWListener {
  HQUIC listener;
  HQUIC configuration;
  void (*accept)(void *, RWConn *);
  void *context;
};

static QUIC_STATUS QUIC_API ListenerCallback(HQUIC listener, void *context, QUIC_LISTENER_EVENT *event) {
  RWListener *l = (RWListener *)context;
  if (event->Type != QUIC_LISTENER_EVENT_NEW_CONNECTION) return QUIC_STATUS_SUCCESS;
  HQUIC connection = event->NEW_CONNECTION.Connection;
  RWConn *c = NewConn(connection, l->configuration, 1);
  MsQuic->SetCallbackHandler(connection, (void *)ConnectionCallback, c);
  l->accept(l->context, c);
  return MsQuic->ConnectionSetConfiguration(connection, l->configuration);
}

RWListener *rw_quic_listen(uint16_t port, const char *alpn, const void *certificate,
                           void (*accept)(void *, RWConn *), void *listenerContext, int32_t *status) {
  if (!MsQuic) {
    *status = -1;
    return NULL;
  }
  HQUIC configuration = OpenConfiguration(alpn, certificate, 1, status);
  if (!configuration) return NULL;
  RWListener *l = calloc(1, sizeof(RWListener));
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

void rw_quic_listener_close(RWListener *l) {
  if (!l) return;
  MsQuic->ListenerClose(l->listener);
}

RWConn *rw_quic_connect(const char *host, uint16_t port, const char *alpn, const void *certificate, int32_t *status) {
  if (!MsQuic) {
    *status = -1;
    return NULL;
  }
  HQUIC configuration = OpenConfiguration(alpn, certificate, 0, status);
  if (!configuration) return NULL;
  HQUIC connection = NULL;
  RWConn *c = NewConn(NULL, configuration, 0);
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

// MARK: Identity

const void *rw_identity_find(const wchar_t *friendlyName) {
  HCERTSTORE store = CertOpenStore(CERT_STORE_PROV_SYSTEM_W, 0, 0, CERT_SYSTEM_STORE_CURRENT_USER, L"MY");
  if (!store) return NULL;
  const CERT_CONTEXT *found = NULL;
  const CERT_CONTEXT *cert = NULL;
  while ((cert = CertEnumCertificatesInStore(store, cert)) != NULL) {
    wchar_t name[256];
    DWORD size = sizeof(name);
    if (!CertGetCertificateContextProperty(cert, CERT_FRIENDLY_NAME_PROP_ID, name, &size)) continue;
    if (wcscmp(name, friendlyName) != 0) continue;
    DWORD keySize = 0;
    if (!CertGetCertificateContextProperty(cert, CERT_KEY_PROV_INFO_PROP_ID, NULL, &keySize)) continue;
    found = CertDuplicateCertificateContext(cert);
    break;
  }
  if (cert) CertFreeCertificateContext(cert);
  // The store stays open: msquic reaches the private key through the context.
  return found;
}

const uint8_t *rw_identity_der(const void *certificate, size_t *length) {
  const CERT_CONTEXT *cert = (const CERT_CONTEXT *)certificate;
  *length = cert->cbCertEncoded;
  return cert->pbCertEncoded;
}

void rw_identity_free(const void *certificate) { CertFreeCertificateContext((const CERT_CONTEXT *)certificate); }

static int SHA256Of(const uint8_t *message, size_t length, uint8_t digest[32]) {
  return BCRYPT_SUCCESS(
    BCryptHash(BCRYPT_SHA256_ALG_HANDLE, NULL, 0, (PUCHAR)message, (ULONG)length, digest, 32));
}

int32_t rw_identity_sign(
  const void *certificate, const uint8_t *message, size_t messageLength, uint8_t *signature, size_t capacity,
  size_t *length) {
  uint8_t digest[32];
  if (!SHA256Of(message, messageLength, digest)) return -1;
  HCRYPTPROV_OR_NCRYPT_KEY_HANDLE key = 0;
  DWORD spec = 0;
  BOOL owned = FALSE;
  if (!CryptAcquireCertificatePrivateKey(
        (const CERT_CONTEXT *)certificate, CRYPT_ACQUIRE_ONLY_NCRYPT_KEY_FLAG | CRYPT_ACQUIRE_SILENT_FLAG, NULL, &key,
        &spec, &owned))
    return -2;
  DWORD written = 0;
  SECURITY_STATUS status = NCryptSignHash(key, NULL, digest, 32, signature, (DWORD)capacity, &written, NCRYPT_SILENT_FLAG);
  if (owned) NCryptFreeObject(key);
  if (status != ERROR_SUCCESS) return (int32_t)status;
  *length = written;
  return 0;
}

int32_t rw_identity_verify(
  const void *certificate, const uint8_t *message, size_t messageLength, const uint8_t *signature,
  size_t signatureLength) {
  uint8_t digest[32];
  if (!SHA256Of(message, messageLength, digest)) return 0;
  BCRYPT_KEY_HANDLE key = NULL;
  const CERT_CONTEXT *cert = (const CERT_CONTEXT *)certificate;
  if (!CryptImportPublicKeyInfoEx2(X509_ASN_ENCODING, &cert->pCertInfo->SubjectPublicKeyInfo, 0, NULL, &key)) return 0;
  NTSTATUS status = BCryptVerifySignature(key, NULL, digest, 32, (PUCHAR)signature, (ULONG)signatureLength, 0);
  BCryptDestroyKey(key);
  return BCRYPT_SUCCESS(status) ? 1 : 0;
}

void rw_free(void *pointer) { free(pointer); }
#endif
