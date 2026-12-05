// ChiakiCore 冒烟测试：确认 xcframework 能链接，并在 macOS 上实际跑通几个核心功能。
// 覆盖：库初始化、Base64、加密随机数（mbedtls）、ECDH 密钥协商（配对/会话握手用）、
// 局域网发现 socket 的创建与释放。
#include <ChiakiCore.h> // 必须用伞形头文件，见 build-apple.sh 里的说明

#include <stdio.h>
#include <string.h>
#include <sys/socket.h>

static int failures = 0;

#define CHECK(cond, name) do { \
	if(cond) printf("PASS %s\n", name); \
	else { printf("FAIL %s\n", name); failures++; } \
} while(0)

int main(void)
{
	CHECK(chiaki_lib_init() == CHIAKI_ERR_SUCCESS, "chiaki_lib_init");

	const uint8_t raw[] = { 0x00, 0x01, 0xfe, 0xff, 'A', 'n', 'y' };
	char b64[32];
	uint8_t back[32];
	size_t back_size = sizeof(back);
	bool b64_ok = chiaki_base64_encode(raw, sizeof(raw), b64, sizeof(b64)) == CHIAKI_ERR_SUCCESS
		&& chiaki_base64_decode(b64, strlen(b64), back, &back_size) == CHIAKI_ERR_SUCCESS
		&& back_size == sizeof(raw) && memcmp(raw, back, sizeof(raw)) == 0;
	CHECK(b64_ok, "base64 round trip");

	uint8_t rnd[32] = { 0 }, zero[32] = { 0 };
	CHECK(chiaki_random_bytes_crypt(rnd, sizeof(rnd)) == CHIAKI_ERR_SUCCESS
		&& memcmp(rnd, zero, sizeof(rnd)) != 0, "random_bytes_crypt");

	// 两端各自生成密钥，交换公钥和签名后派生出的共享密钥必须一致
	uint8_t handshake_key[16];
	chiaki_random_bytes_crypt(handshake_key, sizeof(handshake_key));
	ChiakiECDH a, b;
	uint8_t pub_a[128], sig_a[128], pub_b[128], sig_b[128], sec_a[32], sec_b[32];
	size_t pub_a_size = sizeof(pub_a), sig_a_size = sizeof(sig_a);
	size_t pub_b_size = sizeof(pub_b), sig_b_size = sizeof(sig_b);
	bool ecdh_ok = chiaki_ecdh_init(&a) == CHIAKI_ERR_SUCCESS
		&& chiaki_ecdh_init(&b) == CHIAKI_ERR_SUCCESS
		&& chiaki_ecdh_get_local_pub_key(&a, pub_a, &pub_a_size, handshake_key, sig_a, &sig_a_size) == CHIAKI_ERR_SUCCESS
		&& chiaki_ecdh_get_local_pub_key(&b, pub_b, &pub_b_size, handshake_key, sig_b, &sig_b_size) == CHIAKI_ERR_SUCCESS
		&& chiaki_ecdh_derive_secret(&a, sec_a, pub_b, pub_b_size, handshake_key, sig_b, sig_b_size) == CHIAKI_ERR_SUCCESS
		&& chiaki_ecdh_derive_secret(&b, sec_b, pub_a, pub_a_size, handshake_key, sig_a, sig_a_size) == CHIAKI_ERR_SUCCESS
		&& memcmp(sec_a, sec_b, sizeof(sec_a)) == 0;
	chiaki_ecdh_fini(&a);
	chiaki_ecdh_fini(&b);
	CHECK(ecdh_ok, "ecdh shared secret");

	ChiakiLog log;
	chiaki_log_init(&log, CHIAKI_LOG_ERROR, chiaki_log_cb_print, NULL);
	ChiakiDiscovery discovery;
	ChiakiErrorCode err = chiaki_discovery_init(&discovery, &log, AF_INET);
	CHECK(err == CHIAKI_ERR_SUCCESS, "discovery socket init");
	if(err == CHIAKI_ERR_SUCCESS)
		chiaki_discovery_fini(&discovery);

	printf(failures ? "SMOKE FAILED (%d)\n" : "SMOKE OK\n", failures);
	return failures ? 1 : 0;
}
