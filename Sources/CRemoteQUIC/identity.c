// The device identity on Linux (PEM files) and Android (a PKCS #12 the app keeps encrypted): a self-signed P-256
// certificate, as the Windows host keeps one in the user's certificate store and the Apple apps in the keychain. The
// other side pairs with its fingerprint.
#ifdef __linux__
#include "CRemoteQUIC.h"
#include "openssl_names.h"
#include <fcntl.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/pkcs12.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int AddExtension(X509 *cert, int nid, const char *value) {
  X509V3_CTX context;
  X509V3_set_ctx_nodb(&context);
  X509V3_set_ctx(&context, cert, cert, NULL, NULL, 0);
  X509_EXTENSION *extension = X509V3_EXT_conf_nid(NULL, &context, nid, value);
  if (!extension) return 0;
  int ok = X509_add_ext(cert, extension, -1);
  X509_EXTENSION_free(extension);
  return ok;
}

/// A new key and its certificate; 0 on success.
static int32_t Create(const char *commonName, EVP_PKEY **outKey, X509 **outCert) {
  EVP_PKEY *key = EVP_EC_gen("P-256");
  X509 *cert = key ? X509_new() : NULL;
  if (!cert) goto failed;
  X509_set_version(cert, 2);
  unsigned char serial[16];
  FILE *random = fopen("/dev/urandom", "rb");
  if (!random || fread(serial, 1, sizeof(serial), random) != sizeof(serial)) {
    if (random) fclose(random);
    goto failed;
  }
  fclose(random);
  serial[0] &= 0x7F;
  BIGNUM *number = BN_bin2bn(serial, sizeof(serial), NULL);
  BN_to_ASN1_INTEGER(number, X509_get_serialNumber(cert));
  BN_free(number);
  X509_gmtime_adj(X509_getm_notBefore(cert), -60 * 60 * 24);
  X509_gmtime_adj(X509_getm_notAfter(cert), 60L * 60 * 24 * 365 * 30);
  X509_set_pubkey(cert, key);
  X509_NAME *name = X509_get_subject_name(cert);
  X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_UTF8, (const unsigned char *)commonName, -1, -1, 0);
  X509_set_issuer_name(cert, name);
  AddExtension(cert, NID_basic_constraints, "critical,CA:FALSE");
  AddExtension(cert, NID_key_usage, "critical,digitalSignature");
  AddExtension(cert, NID_ext_key_usage, "serverAuth,clientAuth");
  if (!X509_sign(cert, key, EVP_sha256())) goto failed;
  *outKey = key;
  *outCert = cert;
  return 0;
failed:
  X509_free(cert);
  EVP_PKEY_free(key);
  return -1;
}

int32_t rl_identity_create(const char *certificateFile, const char *keyFile, const char *commonName) {
  EVP_PKEY *key = NULL;
  X509 *cert = NULL;
  if (Create(commonName, &key, &cert) != 0) return -1;
  int32_t result = -1;
  FILE *out = NULL;
  int fd = open(keyFile, O_WRONLY | O_CREAT | O_TRUNC, 0600);
  if (fd < 0 || !(out = fdopen(fd, "w"))) goto done;
  if (!PEM_write_PrivateKey(out, key, NULL, NULL, 0, NULL, NULL)) goto done;
  fclose(out);
  out = fopen(certificateFile, "w");
  if (!out || !PEM_write_X509(out, cert)) goto done;
  result = 0;
done:
  if (out) fclose(out);
  X509_free(cert);
  EVP_PKEY_free(key);
  return result;
}

/// `bytes` copied out of OpenSSL's allocator, and freed there.
static uint8_t *Take(unsigned char *bytes, int count, size_t *length) {
  uint8_t *copy = count > 0 ? malloc((size_t)count) : NULL;
  if (copy) {
    memcpy(copy, bytes, (size_t)count);
    *length = (size_t)count;
  }
  if (count > 0) OPENSSL_free(bytes);
  return copy;
}

uint8_t *rl_identity_create_pkcs12(const char *commonName, size_t *length) {
  EVP_PKEY *key = NULL;
  X509 *cert = NULL;
  if (Create(commonName, &key, &cert) != 0) return NULL;
  // Neither encrypted (-1) nor authenticated by a password it doesn't have beyond the format's own checksum.
  PKCS12 *store = PKCS12_create("", commonName, key, cert, NULL, -1, -1, 1, 1, 0);
  X509_free(cert);
  EVP_PKEY_free(key);
  unsigned char *der = NULL;
  int count = store ? i2d_PKCS12(store, &der) : 0;
  PKCS12_free(store);
  return Take(der, count, length);
}

/// The key (when asked for) and the certificate of `credential`, to free; 0 if either can't be read.
static int Load(const RLCredential *credential, EVP_PKEY **key, X509 **cert) {
  if (credential->pkcs12) {
    const unsigned char *bytes = credential->pkcs12;
    PKCS12 *store = d2i_PKCS12(NULL, &bytes, (long)credential->pkcs12Length);
    EVP_PKEY *foundKey = NULL;
    X509 *foundCert = NULL;
    int ok = store && PKCS12_parse(store, "", &foundKey, &foundCert, NULL) == 1;
    PKCS12_free(store);
    if (key) *key = foundKey; else EVP_PKEY_free(foundKey);
    if (cert) *cert = foundCert; else X509_free(foundCert);
    return ok;
  }
  if (key) {
    FILE *in = fopen(credential->keyFile, "r");
    if (!in) return 0;
    *key = PEM_read_PrivateKey(in, NULL, NULL, NULL);
    fclose(in);
    if (!*key) return 0;
  }
  if (cert) {
    FILE *in = fopen(credential->certificateFile, "r");
    if (!in) return 0;
    *cert = PEM_read_X509(in, NULL, NULL, NULL);
    fclose(in);
    if (!*cert) return 0;
  }
  return 1;
}

uint8_t *rl_identity_der(const RLCredential *credential, size_t *length) {
  X509 *cert = NULL;
  if (!Load(credential, NULL, &cert)) return NULL;
  unsigned char *der = NULL;
  int count = i2d_X509(cert, &der);
  X509_free(cert);
  return Take(der, count, length);
}

uint8_t *rl_identity_sign(const RLCredential *credential, const uint8_t *message, size_t messageLength, size_t *length) {
  EVP_PKEY *key = NULL;
  if (!Load(credential, &key, NULL)) return NULL;
  uint8_t *signature = NULL;
  EVP_MD_CTX *context = EVP_MD_CTX_new();
  size_t size = 0;
  if (context && EVP_DigestSignInit(context, NULL, EVP_sha256(), NULL, key) == 1
    && EVP_DigestSign(context, NULL, &size, message, messageLength) == 1) {
    signature = malloc(size);
    if (EVP_DigestSign(context, signature, &size, message, messageLength) == 1) {
      *length = size;
    } else {
      free(signature);
      signature = NULL;
    }
  }
  EVP_MD_CTX_free(context);
  EVP_PKEY_free(key);
  return signature;
}

int32_t rl_identity_verify(
  const RLCredential *credential, const uint8_t *message, size_t messageLength, const uint8_t *signature,
  size_t signatureLength) {
  X509 *cert = NULL;
  if (!Load(credential, NULL, &cert)) return 0;
  EVP_PKEY *key = X509_get_pubkey(cert);
  int32_t valid = 0;
  EVP_MD_CTX *context = EVP_MD_CTX_new();
  if (key && context && EVP_DigestVerifyInit(context, NULL, EVP_sha256(), NULL, key) == 1) {
    valid = EVP_DigestVerify(context, signature, signatureLength, message, messageLength) == 1;
  }
  EVP_MD_CTX_free(context);
  EVP_PKEY_free(key);
  X509_free(cert);
  return valid;
}

void rl_identity_free(void *pointer) { free(pointer); }
#endif
