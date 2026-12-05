// Swift ↔ chiaki-ng 桥接层。把 chiaki 的结构体、线程回调收拢成少量 C 接口，
// Swift 侧只处理普通类型和 void *ctx。所有回调都在 chiaki 的内部线程上触发。
#ifndef AP_BRIDGE_H
#define AP_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

void ap_lib_init(void);

// ---- 日志 ----
typedef void (*APLogCallback)(int level, const char *msg, void *ctx);
void ap_set_log_callback(APLogCallback cb, void *ctx);

// ---- 单播发现（手动输入 IP 时取主机状态与固件版本）----
typedef struct
{
	bool found;
	bool standby;
	bool ps5;
	int target;             // ChiakiTarget
	char name[64];
	char firmware[32];
	char host_id[32];
	char address[64];       // 回应来源地址
	char running_title_id[16];   // 正在运行的游戏，如 CUSA07408；没有则为空
	char running_title_name[128];
} APDiscoveryResult;

// 阻塞最多 timeout_ms；ps5 决定发现端口与协议版本
bool ap_discover(const char *host, bool ps5, int timeout_ms, APDiscoveryResult *out);

// ---- 网络体检：逐个发 SRCH 测往返时间 ----
// rtt_ms[i] 为第 i 次的往返毫秒数，没收到回应为 -1。阻塞约 count × timeout_ms 以内。
bool ap_ping(const char *host, bool ps5, int count, int timeout_ms, double *rtt_ms);
// 用 TCP 握手测往返（连上或被拒都算有回应，超时记 -1）。PS5 的发现回应会故意晚 100–200 ms，测不准，改用这个
bool ap_tcp_ping(const char *host, uint16_t port, int count, int timeout_ms, double *rtt_ms);

// ---- 网段扫描（首页自动发现）----
// 每收到一个回应调用一次，在 chiaki 发现线程里；同一主机可能回调多次
typedef void (*APScanCallback)(const APDiscoveryResult *result, void *ctx);

// 向 hosts 里每个地址的 PS4、PS5 发现端口单播 SRCH，共 rounds 轮、间隔 interval_ms，
// 最后一轮后再等 interval_ms 收回应。阻塞，后台线程调用。
// 用单播而不是广播：广播在 iOS 上需要 Apple 特批的 multicast 权限（docs/STAGE2_PLAN.md）
bool ap_discover_scan(const char *const *hosts, int count, int rounds, int interval_ms,
	APScanCallback cb, void *ctx);

// ---- 注册（配对）----
typedef struct
{
	int target;
	char regist_key[16];    // rp_regist_key，不足部分补 \0
	uint8_t rp_key[16];     // 连接时作为 morning
	uint8_t server_mac[6];
	char nickname[32];
} APRegisteredHost;

// result: 0 成功，1 失败，2 取消
typedef void (*APRegistCallback)(int result, const APRegisteredHost *host, void *ctx);

typedef struct APRegist APRegist;
// account_id 为 8 字节（Account ID 的 base64 解码结果）
APRegist *ap_regist_start(const char *host, int target, const uint8_t account_id[8], uint32_t pin,
	APRegistCallback cb, void *ctx);
void ap_regist_free(APRegist *regist);

// ---- 唤醒 ----
bool ap_wakeup(const char *host, const char regist_key[16], bool ps5);

// ---- 串流会话 ----
enum
{
	AP_EVENT_CONNECTED = 1,
	AP_EVENT_QUIT = 2,
	AP_EVENT_RUMBLE = 3,
	AP_EVENT_LOGIN_PIN_REQUEST = 4,
	// PS5：由 DualSense 触觉音频换算的震动强度（left/right 0–255），约每 30 ms 一次，变为 0 时发一次 0
	AP_EVENT_HAPTICS = 5
};

// 断开原因（与 chiaki 解耦，界面据此给中文提示）
enum
{
	AP_QUIT_STOPPED = 0,             // 用户主动退出
	AP_QUIT_UNKNOWN = 1,
	AP_QUIT_REQUEST_REJECTED = 2,    // 会话请求被拒（多为配对失效）
	AP_QUIT_REFUSED = 3,             // 主机拒绝连接（遥控游玩未开启等）
	AP_QUIT_IN_USE = 4,              // 其他设备正在遥控游玩
	AP_QUIT_RP_CRASH = 5,
	AP_QUIT_VERSION_MISMATCH = 6,
	AP_QUIT_CONNECT_FAILED = 7,      // 连不上主机
	AP_QUIT_STREAM_LOST = 8,         // 串流中断（网络）
	AP_QUIT_REMOTE_DISCONNECTED = 9,
	AP_QUIT_REMOTE_SHUTDOWN = 10     // 主机关机或待机
};

typedef struct
{
	void (*video)(const uint8_t *buf, size_t size, int32_t frames_lost, bool recovered, void *ctx);
	void (*audio_settings)(uint32_t channels, uint32_t rate, void *ctx);
	void (*audio_frame)(const int16_t *pcm, size_t frames, void *ctx);
	// AP_EVENT_*；QUIT 时 text 为原始原因（只进日志），is_error 表示异常断开，left 为 AP_QUIT_*；
	// RUMBLE 时 left/right 为强度
	void (*event)(int type, const char *text, bool is_error, uint8_t left, uint8_t right, void *ctx);
	void *ctx;
} APSessionCallbacks;

typedef struct
{
	const char *host;
	bool ps5;
	char regist_key[16];
	uint8_t rp_key[16];
	uint8_t account_id[8];
	int height;             // 720 / 1080
	int fps;                // 30 / 60
	bool h265;
} APSessionConfig;

typedef struct APSession APSession;
// 触觉音频（双声道 int16）换算成左右震动强度 0–255，算法同 chiaki-ng 的 rumble haptics（Normal 档）
void ap_haptics_strength(const int16_t *pcm, size_t frames, uint8_t *left, uint8_t *right);
APSession *ap_session_start(const APSessionConfig *config, const APSessionCallbacks *callbacks);
void ap_session_stop(APSession *session);   // 停止并释放
void ap_session_goto_bed(APSession *session);
// 请主机尽快发一个关键帧（解码器重建后用）。只能在会话存续期间调用
void ap_session_request_idr(APSession *session);

typedef struct
{
	uint32_t buttons;       // ChiakiControllerButton 位
	uint8_t l2, r2;
	int16_t left_x, left_y, right_x, right_y;
	bool touch_down;
	uint16_t touch_x, touch_y;  // 0..1919 / 0..941
	float gyro_x, gyro_y, gyro_z;
	float accel_x, accel_y, accel_z;
	float orient_x, orient_y, orient_z, orient_w;
} APControllerState;

void ap_session_set_controller(APSession *session, const APControllerState *state);

typedef struct
{
	double measured_bitrate_mbps;
	double rtt_ms;              // 开局时测的往返时间（chiaki senkusha），会话中不更新
	uint64_t packets_received;
	uint64_t packets_lost;
	double packet_loss;         // 0…1，拥塞控制每 200 ms 算好的丢包率（PS 串流时用这个；上面两个计数不再填）
} APSessionStats;

// reset 为 true 时统计窗口清零（每秒取一次即为每秒丢包）
void ap_session_stats(APSession *session, bool reset, APSessionStats *out);

// ---- 隧道（V0 远程直连）：见 APTunnel.h ----
#include "APTunnel.h"

#ifdef __cplusplus
}
#endif

#endif
