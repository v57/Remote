// The Linux host's device identity: a self-signed P-256 certificate in PEM files, as the Windows host keeps one in the
// user's certificate store and the Apple apps in the keychain. Viewers pair with its fingerprint.
#ifdef __linux__
#include "CRemoteLinux.h"
#include <fcntl.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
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

int32_t rl_identity_create(const char *certificateFile, const char *keyFile, const char *commonName) {
  EVP_PKEY *key = EVP_EC_gen("P-256");
  if (!key) return -1;
  X509 *cert = X509_new();
  int32_t result = -1;
  FILE *out = NULL;
  if (!cert) goto done;
  X509_set_version(cert, 2);
  unsigned char serial[16];
  FILE *random = fopen("/dev/urandom", "rb");
  if (!random || fread(serial, 1, sizeof(serial), random) != sizeof(serial)) {
    if (random) fclose(random);
    goto done;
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
  if (!X509_sign(cert, key, EVP_sha256())) goto done;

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

uint8_t *rl_identity_der(const char *certificateFile, size_t *length) {
  FILE *in = fopen(certificateFile, "r");
  if (!in) return NULL;
  X509 *cert = PEM_read_X509(in, NULL, NULL, NULL);
  fclose(in);
  if (!cert) return NULL;
  unsigned char *der = NULL;
  int count = i2d_X509(cert, &der);
  X509_free(cert);
  if (count <= 0) return NULL;
  uint8_t *copy = malloc((size_t)count);
  memcpy(copy, der, (size_t)count);
  OPENSSL_free(der);
  *length = (size_t)count;
  return copy;
}

uint8_t *rl_identity_sign(const char *keyFile, const uint8_t *message, size_t messageLength, size_t *length) {
  FILE *in = fopen(keyFile, "r");
  if (!in) return NULL;
  EVP_PKEY *key = PEM_read_PrivateKey(in, NULL, NULL, NULL);
  fclose(in);
  if (!key) return NULL;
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
  const char *certificateFile, const uint8_t *message, size_t messageLength, const uint8_t *signature,
  size_t signatureLength) {
  FILE *in = fopen(certificateFile, "r");
  if (!in) return 0;
  X509 *cert = PEM_read_X509(in, NULL, NULL, NULL);
  fclose(in);
  if (!cert) return 0;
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

void rl_free(void *pointer) { free(pointer); }
#endif
