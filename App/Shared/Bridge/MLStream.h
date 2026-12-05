// PC 串流会话（moonlight-common-c）的薄封装。回调形式与 APBridge 的 PS 会话保持一致，
// 这样 Swift 侧的解码、音频、手柄都能复用。moonlight-common-c 同一时间只支持一个会话。
#ifndef ML_STREAM_H
#define ML_STREAM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum
{
	ML_EVENT_CONNECTED = 1,
	ML_EVENT_TERMINATED = 2,   // code：moonlight 的错误码，0 表示正常结束
	ML_EVENT_RUMBLE = 3,       // low / high：马达强度 0–65535
	ML_EVENT_STAGE_FAILED = 4, // code：失败的阶段；extra：错误码
	ML_EVENT_POOR_NETWORK = 5,
	ML_EVENT_NETWORK_OK = 6,
};

typedef struct
{
	const char *address;
	const char *app_version;     // serverinfo 的 appversion
	const char *gfe_version;     // serverinfo 的 GfeVersion
	const char *rtsp_session_url;   // launch 返回的 sessionUrl0，可为 NULL
	int server_codec_mode_support;
	int width, height, fps;
	int bitrate_kbps;
	bool hevc;
	uint8_t ri_key[16];          // 与 launch 请求里的 rikey 相同
	int32_t ri_key_id;
} MLStreamConfig;

typedef struct
{
	// Annex B 码流（含起始码），一帧拼成一块
	void (*video)(const uint8_t *buf, size_t size, bool idr, void *ctx);
	void (*audio_settings)(uint32_t channels, uint32_t rate, void *ctx);
	void (*audio_frame)(const int16_t *pcm, size_t frames, void *ctx);
	void (*event)(int type, int code, int extra, uint16_t low, uint16_t high, void *ctx);
	void *ctx;
} MLStreamCallbacks;

// 阻塞到连接建立或失败（moonlight 的设计），后台线程调用。返回 0 表示成功
int ml_stream_start(const MLStreamConfig *config, const MLStreamCallbacks *callbacks);
void ml_stream_stop(void);
// 请电脑尽快发一个关键帧（解码器重建后用）
void ml_stream_request_idr(void);

// 状态条用的统计：自上次调用以来收到的字节数、按帧号断档算出的丢帧数，以及往返延迟估算
typedef struct
{
	uint64_t bytes;
	uint32_t frames_lost;
	uint32_t rtt_ms;
	uint32_t rtt_variance_ms;
} MLStreamStats;

void ml_stream_stats(MLStreamStats *out);

// 键鼠（Mac 键盘鼠标、iPhone/iPad 触控板手势）。都可以在任意线程调用
enum
{
	ML_MOUSE_LEFT = 1,
	ML_MOUSE_MIDDLE = 2,
	ML_MOUSE_RIGHT = 3,
};
enum
{
	ML_MOD_SHIFT = 0x01,
	ML_MOD_CTRL = 0x02,
	ML_MOD_ALT = 0x04,
	ML_MOD_META = 0x08,
};

void ml_stream_mouse_move(int16_t dx, int16_t dy);
// 绝对位置：x、y 是在 ref_w × ref_h 这块画面里的坐标，电脑端按比例换算到自己的屏幕
void ml_stream_mouse_position(int16_t x, int16_t y, int16_t ref_w, int16_t ref_h);
void ml_stream_mouse_button(bool down, int button);
// 120 为滚轮一格；正数向上 / 向右
void ml_stream_scroll(int16_t vertical, int16_t horizontal);
// vk：Windows 虚拟键码；modifiers：ML_MOD_*
void ml_stream_key(uint16_t vk, bool down, uint8_t modifiers);
// 直接发一段文字（UTF-8，可以是中文），电脑端按 Unicode 输入；屏幕键盘用
void ml_stream_text(const char *utf8, unsigned int length);

// buttons 用 moonlight 的按键位（A_FLAG 等），见 Swift 侧映射
void ml_stream_controller(uint32_t buttons, uint8_t left_trigger, uint8_t right_trigger,
	int16_t left_x, int16_t left_y, int16_t right_x, int16_t right_y);

#ifdef __cplusplus
}
#endif

#endif
