// PC 串流（Moonlight / Sunshine）配对用的加密工具，基于 MoonlightCore 里的 OpenSSL。
// 协议步骤与 moonlight-ios PairManager 一致：客户端自签证书 → PIN 加盐派生 AES 密钥 → 三轮挑战 → 互验签名。
#ifndef ML_CRYPTO_H
#define ML_CRYPTO_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// 生成客户端身份：RSA-2048、SHA-256 自签证书，有效期 20 年。
// cert_pem / key_pem 是以 \0 结尾的字符串，用 ml_free 释放。
bool ml_generate_identity(char **cert_pem, char **key_pem);

// 证书 + 私钥打包成 PKCS#12（DER），给系统 TLS 做客户端证书。用 ml_free 释放 *der。
bool ml_make_pkcs12(const char *cert_pem, const char *key_pem, const char *password, uint8_t **der, size_t *der_len);

void ml_free(void *p);

void ml_sha256(const uint8_t *data, size_t len, uint8_t out[32]);
void ml_sha1(const uint8_t *data, size_t len, uint8_t out[20]);

// AES-128-ECB，无填充；len 必须是 16 的倍数
bool ml_aes128_ecb(bool encrypt, const uint8_t key[16], const uint8_t *in, size_t len, uint8_t *out);

// 用私钥做 SHA-256 RSA 签名；out 至少 512 字节，*out_len 为签名长度
bool ml_sign_sha256(const char *key_pem, const uint8_t *data, size_t len, uint8_t *out, size_t *out_len);

// 用证书里的公钥验证 SHA-256 RSA 签名
bool ml_verify_sha256(const char *cert_pem, const uint8_t *data, size_t len, const uint8_t *sig, size_t sig_len);

// 取出证书本身的签名字节（配对挑战的哈希输入要用）；out 至少 512 字节
bool ml_cert_signature(const char *cert_pem, uint8_t *out, size_t *out_len);

// PEM 证书转 DER（固定服务器证书用）；用 ml_free 释放 *der
bool ml_pem_to_der(const char *cert_pem, uint8_t **der, size_t *der_len);

#ifdef __cplusplus
}
#endif

#endif
