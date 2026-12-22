// OpenSSL's functions as Android's build of it names them: Scripts/build-msquic-android.sh gives every OpenSSL symbol a
// rossl_ prefix, since Swift's FoundationNetworking brings BoringSSL, with the same names and other layouts. Included
// before OpenSSL's headers. A function missing here fails the link on Android; add it.
#pragma once
#ifdef __ANDROID__
#define BN_bin2bn rossl_BN_bin2bn
#define BN_free rossl_BN_free
#define BN_to_ASN1_INTEGER rossl_BN_to_ASN1_INTEGER
#define CRYPTO_free rossl_CRYPTO_free
#define EVP_DigestSign rossl_EVP_DigestSign
#define EVP_DigestSignInit rossl_EVP_DigestSignInit
#define EVP_DigestVerify rossl_EVP_DigestVerify
#define EVP_DigestVerifyInit rossl_EVP_DigestVerifyInit
#define EVP_PKEY_Q_keygen rossl_EVP_PKEY_Q_keygen
#define EVP_MD_CTX_free rossl_EVP_MD_CTX_free
#define EVP_MD_CTX_new rossl_EVP_MD_CTX_new
#define EVP_PKEY_free rossl_EVP_PKEY_free
#define EVP_sha256 rossl_EVP_sha256
#define PEM_read_PrivateKey rossl_PEM_read_PrivateKey
#define PEM_read_X509 rossl_PEM_read_X509
#define PEM_write_PrivateKey rossl_PEM_write_PrivateKey
#define PEM_write_X509 rossl_PEM_write_X509
#define PKCS12_create rossl_PKCS12_create
#define PKCS12_free rossl_PKCS12_free
#define PKCS12_parse rossl_PKCS12_parse
#define X509V3_EXT_conf_nid rossl_X509V3_EXT_conf_nid
#define X509V3_set_ctx rossl_X509V3_set_ctx
#define X509_EXTENSION_free rossl_X509_EXTENSION_free
#define X509_NAME_add_entry_by_txt rossl_X509_NAME_add_entry_by_txt
#define X509_NAME_get_text_by_NID rossl_X509_NAME_get_text_by_NID
#define X509_add_ext rossl_X509_add_ext
#define X509_free rossl_X509_free
#define X509_get_pubkey rossl_X509_get_pubkey
#define X509_get_serialNumber rossl_X509_get_serialNumber
#define X509_get_subject_name rossl_X509_get_subject_name
#define X509_getm_notAfter rossl_X509_getm_notAfter
#define X509_getm_notBefore rossl_X509_getm_notBefore
#define X509_gmtime_adj rossl_X509_gmtime_adj
#define X509_new rossl_X509_new
#define X509_set_issuer_name rossl_X509_set_issuer_name
#define X509_set_pubkey rossl_X509_set_pubkey
#define X509_set_version rossl_X509_set_version
#define X509_sign rossl_X509_sign
#define d2i_PKCS12 rossl_d2i_PKCS12
#define d2i_X509 rossl_d2i_X509
#define i2d_PKCS12 rossl_i2d_PKCS12
#define i2d_X509 rossl_i2d_X509
#endif
