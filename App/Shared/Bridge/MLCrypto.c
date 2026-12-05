#include "MLCrypto.h"

#include <openssl/bio.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/pkcs12.h>
#include <openssl/rsa.h>
#include <openssl/sha.h>
#include <openssl/x509.h>
#include <stdlib.h>
#include <string.h>

static char *bio_to_string(BIO *bio)
{
	char *data = NULL;
	long len = BIO_get_mem_data(bio, &data);
	char *copy = malloc((size_t)len + 1);
	if(!copy)
		return NULL;
	memcpy(copy, data, (size_t)len);
	copy[len] = '\0';
	return copy;
}

static X509 *read_cert(const char *pem)
{
	BIO *bio = BIO_new_mem_buf(pem, -1);
	X509 *cert = bio ? PEM_read_bio_X509(bio, NULL, NULL, NULL) : NULL;
	BIO_free(bio);
	return cert;
}

static EVP_PKEY *read_key(const char *pem)
{
	BIO *bio = BIO_new_mem_buf(pem, -1);
	EVP_PKEY *key = bio ? PEM_read_bio_PrivateKey(bio, NULL, NULL, NULL) : NULL;
	BIO_free(bio);
	return key;
}

bool ml_generate_identity(char **cert_pem, char **key_pem)
{
	*cert_pem = NULL;
	*key_pem = NULL;
	EVP_PKEY *key = EVP_RSA_gen(2048);
	X509 *cert = X509_new();
	bool ok = false;
	if(!key || !cert)
		goto done;

	X509_set_version(cert, 2);
	ASN1_INTEGER_set(X509_get_serialNumber(cert), 0);
	X509_gmtime_adj(X509_getm_notBefore(cert), 0);
	X509_gmtime_adj(X509_getm_notAfter(cert), 60L * 60 * 24 * 365 * 20);
	X509_set_pubkey(cert, key);
	X509_NAME *name = X509_get_subject_name(cert);
	X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC, (const unsigned char *)"AnyPlay", -1, -1, 0);
	X509_set_issuer_name(cert, name);
	if(!X509_sign(cert, key, EVP_sha256()))
		goto done;

	BIO *cbio = BIO_new(BIO_s_mem()), *kbio = BIO_new(BIO_s_mem());
	if(cbio && kbio && PEM_write_bio_X509(cbio, cert) && PEM_write_bio_PrivateKey(kbio, key, NULL, NULL, 0, NULL, NULL))
	{
		*cert_pem = bio_to_string(cbio);
		*key_pem = bio_to_string(kbio);
		ok = *cert_pem && *key_pem;
	}
	BIO_free(cbio);
	BIO_free(kbio);
done:
	X509_free(cert);
	EVP_PKEY_free(key);
	return ok;
}

bool ml_make_pkcs12(const char *cert_pem, const char *key_pem, const char *password, uint8_t **der, size_t *der_len)
{
	*der = NULL;
	*der_len = 0;
	X509 *cert = read_cert(cert_pem);
	EVP_PKEY *key = read_key(key_pem);
	bool ok = false;
	if(cert && key)
	{
		// 系统的 SecPKCS12Import 对新算法支持不全，用传统的 3DES + SHA1，与 moonlight-ios 一致
		PKCS12 *p12 = PKCS12_create(password, "AnyPlay", key, cert, NULL,
			NID_pbe_WithSHA1And3_Key_TripleDES_CBC, NID_pbe_WithSHA1And3_Key_TripleDES_CBC, 2048, -1, 0);
		if(p12)
		{
			PKCS12_set_mac(p12, password, -1, NULL, 0, 1, EVP_sha1());
			int len = i2d_PKCS12(p12, NULL);
			if(len > 0 && (*der = malloc((size_t)len)))
			{
				uint8_t *p = *der;
				i2d_PKCS12(p12, &p);
				*der_len = (size_t)len;
				ok = true;
			}
			PKCS12_free(p12);
		}
	}
	X509_free(cert);
	EVP_PKEY_free(key);
	return ok;
}

void ml_free(void *p)
{
	free(p);
}

void ml_sha256(const uint8_t *data, size_t len, uint8_t out[32])
{
	SHA256(data, len, out);
}

void ml_sha1(const uint8_t *data, size_t len, uint8_t out[20])
{
	SHA1(data, len, out);
}

bool ml_aes128_ecb(bool encrypt, const uint8_t key[16], const uint8_t *in, size_t len, uint8_t *out)
{
	if(len % 16 != 0)
		return false;
	EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
	int written = 0, final = 0;
	bool ok = ctx
		&& EVP_CipherInit_ex(ctx, EVP_aes_128_ecb(), NULL, key, NULL, encrypt ? 1 : 0)
		&& EVP_CIPHER_CTX_set_padding(ctx, 0)
		&& EVP_CipherUpdate(ctx, out, &written, in, (int)len)
		&& EVP_CipherFinal_ex(ctx, out + written, &final);
	EVP_CIPHER_CTX_free(ctx);
	return ok && (size_t)(written + final) == len;
}

bool ml_sign_sha256(const char *key_pem, const uint8_t *data, size_t len, uint8_t *out, size_t *out_len)
{
	EVP_PKEY *key = read_key(key_pem);
	EVP_MD_CTX *ctx = EVP_MD_CTX_new();
	size_t sig_len = 512;
	bool ok = key && ctx
		&& EVP_DigestSignInit(ctx, NULL, EVP_sha256(), NULL, key)
		&& EVP_DigestSign(ctx, out, &sig_len, data, len);
	*out_len = ok ? sig_len : 0;
	EVP_MD_CTX_free(ctx);
	EVP_PKEY_free(key);
	return ok;
}

bool ml_verify_sha256(const char *cert_pem, const uint8_t *data, size_t len, const uint8_t *sig, size_t sig_len)
{
	X509 *cert = read_cert(cert_pem);
	EVP_PKEY *key = cert ? X509_get_pubkey(cert) : NULL;
	EVP_MD_CTX *ctx = EVP_MD_CTX_new();
	bool ok = key && ctx
		&& EVP_DigestVerifyInit(ctx, NULL, EVP_sha256(), NULL, key)
		&& EVP_DigestVerify(ctx, sig, sig_len, data, len) == 1;
	EVP_MD_CTX_free(ctx);
	EVP_PKEY_free(key);
	X509_free(cert);
	return ok;
}

bool ml_cert_signature(const char *cert_pem, uint8_t *out, size_t *out_len)
{
	X509 *cert = read_cert(cert_pem);
	if(!cert)
		return false;
	const ASN1_BIT_STRING *sig = NULL;
	X509_get0_signature(&sig, NULL, cert);
	bool ok = sig && sig->length <= 512;
	if(ok)
	{
		memcpy(out, sig->data, (size_t)sig->length);
		*out_len = (size_t)sig->length;
	}
	X509_free(cert);
	return ok;
}

bool ml_pem_to_der(const char *cert_pem, uint8_t **der, size_t *der_len)
{
	*der = NULL;
	*der_len = 0;
	X509 *cert = read_cert(cert_pem);
	if(!cert)
		return false;
	int len = i2d_X509(cert, NULL);
	bool ok = len > 0 && (*der = malloc((size_t)len));
	if(ok)
	{
		uint8_t *p = *der;
		i2d_X509(cert, &p);
		*der_len = (size_t)len;
	}
	X509_free(cert);
	return ok;
}
