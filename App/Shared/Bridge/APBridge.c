#include "APBridge.h"

#include <ChiakiCore.h>

#include <arpa/inet.h>
#include <netinet/in.h>
#include <pthread.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/socket.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

// ---------------------------------------------------------------- 日志

static APLogCallback g_log_cb = NULL;
static void *g_log_ctx = NULL;
static ChiakiLog g_log;

static void log_forward(ChiakiLogLevel level, const char *msg, void *user)
{
	(void)user;
	if(g_log_cb)
		g_log_cb((int)level, msg, g_log_ctx);
}

void ap_lib_init(void)
{
	static bool done = false;
	if(done)
		return;
	done = true;
	// 系统收回网络后，chiaki 往已断开的 socket 发包会触发 SIGPIPE，默认会直接杀掉 App（Apple TV 实测 signal 13）。
	// 忽略它，让 send 返回 EPIPE，由 chiaki 按断线处理
	signal(SIGPIPE, SIG_IGN);
	chiaki_lib_init();
	chiaki_log_init(&g_log, CHIAKI_LOG_INFO | CHIAKI_LOG_WARNING | CHIAKI_LOG_ERROR, log_forward, NULL);
}

void ap_set_log_callback(APLogCallback cb, void *ctx)
{
	g_log_cb = cb;
	g_log_ctx = ctx;
}

// ---------------------------------------------------------------- 发现

typedef struct
{
	pthread_mutex_t mutex;
	pthread_cond_t cond;
	APDiscoveryResult *out;
} DiscoveryWait;

static void copy_str(char *dst, size_t dst_size, const char *src)
{
	if(!src)
		src = "";
	strncpy(dst, src, dst_size - 1);
	dst[dst_size - 1] = '\0';
}

static void fill_result(APDiscoveryResult *out, ChiakiDiscoveryHost *host)
{
	out->found = true;
	out->standby = host->state == CHIAKI_DISCOVERY_HOST_STATE_STANDBY;
	out->ps5 = chiaki_discovery_host_is_ps5(host);
	out->target = (int)chiaki_discovery_host_system_version_target(host);
	copy_str(out->name, sizeof(out->name), host->host_name);
	copy_str(out->firmware, sizeof(out->firmware), host->system_version);
	copy_str(out->host_id, sizeof(out->host_id), host->host_id);
	copy_str(out->address, sizeof(out->address), host->host_addr);
	copy_str(out->running_title_id, sizeof(out->running_title_id), host->running_app_titleid);
	copy_str(out->running_title_name, sizeof(out->running_title_name), host->running_app_name);
}

static void discovery_cb(ChiakiDiscoveryHost *host, void *user)
{
	DiscoveryWait *wait = user;
	pthread_mutex_lock(&wait->mutex);
	if(!wait->out->found)
	{
		fill_result(wait->out, host);
		pthread_cond_signal(&wait->cond);
	}
	pthread_mutex_unlock(&wait->mutex);
}

bool ap_discover(const char *host, bool ps5, int timeout_ms, APDiscoveryResult *out)
{
	memset(out, 0, sizeof(*out));
	ChiakiDiscovery discovery;
	if(chiaki_discovery_init(&discovery, &g_log, AF_INET) != CHIAKI_ERR_SUCCESS)
		return false;

	DiscoveryWait wait = { PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER, out };
	ChiakiDiscoveryThread thread;
	if(chiaki_discovery_thread_start(&thread, &discovery, discovery_cb, &wait) != CHIAKI_ERR_SUCCESS)
	{
		chiaki_discovery_fini(&discovery);
		return false;
	}

	struct sockaddr_in addr = { 0 };
	addr.sin_family = AF_INET;
	addr.sin_port = htons(ps5 ? CHIAKI_DISCOVERY_PORT_PS5 : CHIAKI_DISCOVERY_PORT_PS4);
	inet_pton(AF_INET, host, &addr.sin_addr);

	ChiakiDiscoveryPacket packet = { 0 };
	packet.cmd = CHIAKI_DISCOVERY_CMD_SRCH;
	packet.protocol_version = ps5 ? CHIAKI_DISCOVERY_PROTOCOL_VERSION_PS5 : CHIAKI_DISCOVERY_PROTOCOL_VERSION_PS4;

	// 每 500ms 重发一次，直到收到回应或超时
	pthread_mutex_lock(&wait.mutex);
	for(int waited = 0; !out->found && waited < timeout_ms; waited += 500)
	{
		pthread_mutex_unlock(&wait.mutex);
		chiaki_discovery_send(&discovery, &packet, (struct sockaddr *)&addr, sizeof(addr));
		pthread_mutex_lock(&wait.mutex);
		struct timespec ts;
		clock_gettime(CLOCK_REALTIME, &ts);
		ts.tv_nsec += 500 * 1000 * 1000;
		if(ts.tv_nsec >= 1000000000) { ts.tv_sec++; ts.tv_nsec -= 1000000000; }
		if(!out->found)
			pthread_cond_timedwait(&wait.cond, &wait.mutex, &ts);
	}
	bool found = out->found;
	pthread_mutex_unlock(&wait.mutex);

	chiaki_discovery_thread_stop(&thread);
	chiaki_discovery_fini(&discovery);
	return found;
}

static double now_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

typedef struct
{
	pthread_mutex_t mutex;
	pthread_cond_t cond;
	bool replied;
} PingWait;

static void ping_cb(ChiakiDiscoveryHost *host, void *user)
{
	(void)host;
	PingWait *wait = user;
	pthread_mutex_lock(&wait->mutex);
	wait->replied = true;
	pthread_cond_signal(&wait->cond);
	pthread_mutex_unlock(&wait->mutex);
}

bool ap_ping(const char *host, bool ps5, int count, int timeout_ms, double *rtt_ms)
{
	ChiakiDiscovery discovery;
	if(chiaki_discovery_init(&discovery, &g_log, AF_INET) != CHIAKI_ERR_SUCCESS)
		return false;
	PingWait wait = { PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER, false };
	ChiakiDiscoveryThread thread;
	if(chiaki_discovery_thread_start(&thread, &discovery, ping_cb, &wait) != CHIAKI_ERR_SUCCESS)
	{
		chiaki_discovery_fini(&discovery);
		return false;
	}

	struct sockaddr_in addr = { 0 };
	addr.sin_family = AF_INET;
	addr.sin_port = htons(ps5 ? CHIAKI_DISCOVERY_PORT_PS5 : CHIAKI_DISCOVERY_PORT_PS4);
	inet_pton(AF_INET, host, &addr.sin_addr);
	ChiakiDiscoveryPacket packet = { 0 };
	packet.cmd = CHIAKI_DISCOVERY_CMD_SRCH;
	packet.protocol_version = ps5 ? CHIAKI_DISCOVERY_PROTOCOL_VERSION_PS5 : CHIAKI_DISCOVERY_PROTOCOL_VERSION_PS4;

	// 回应里没有序号，所以一次只发一个，等到回应或超时再发下一个
	for(int i = 0; i < count; i++)
	{
		pthread_mutex_lock(&wait.mutex);
		wait.replied = false;
		pthread_mutex_unlock(&wait.mutex);

		double sent = now_ms();
		chiaki_discovery_send(&discovery, &packet, (struct sockaddr *)&addr, sizeof(addr));

		struct timespec deadline;
		clock_gettime(CLOCK_REALTIME, &deadline);
		deadline.tv_nsec += (long)timeout_ms * 1000000L;
		deadline.tv_sec += deadline.tv_nsec / 1000000000L;
		deadline.tv_nsec %= 1000000000L;

		pthread_mutex_lock(&wait.mutex);
		while(!wait.replied)
			if(pthread_cond_timedwait(&wait.cond, &wait.mutex, &deadline) != 0)
				break;
		bool replied = wait.replied;
		pthread_mutex_unlock(&wait.mutex);
		rtt_ms[i] = replied ? now_ms() - sent : -1;
		if(replied)
			usleep(20 * 1000);   // 间隔一点，避免测的是突发
	}

	chiaki_discovery_thread_stop(&thread);
	chiaki_discovery_fini(&discovery);
	return true;
}

typedef struct
{
	APScanCallback cb;
	void *ctx;
} ScanContext;

static void scan_cb(ChiakiDiscoveryHost *host, void *user)
{
	ScanContext *scan = user;
	APDiscoveryResult result;
	memset(&result, 0, sizeof(result));
	fill_result(&result, host);
	scan->cb(&result, scan->ctx);
}

bool ap_discover_scan(const char *const *hosts, int count, int rounds, int interval_ms,
	APScanCallback cb, void *ctx)
{
	ChiakiDiscovery discovery;
	if(chiaki_discovery_init(&discovery, &g_log, AF_INET) != CHIAKI_ERR_SUCCESS)
		return false;
	ScanContext scan = { cb, ctx };
	ChiakiDiscoveryThread thread;
	if(chiaki_discovery_thread_start(&thread, &discovery, scan_cb, &scan) != CHIAKI_ERR_SUCCESS)
	{
		chiaki_discovery_fini(&discovery);
		return false;
	}

	ChiakiDiscoveryPacket ps4 = { 0 }, ps5 = { 0 };
	ps4.cmd = ps5.cmd = CHIAKI_DISCOVERY_CMD_SRCH;
	ps4.protocol_version = CHIAKI_DISCOVERY_PROTOCOL_VERSION_PS4;
	ps5.protocol_version = CHIAKI_DISCOVERY_PROTOCOL_VERSION_PS5;

	for(int round = 0; round < rounds; round++)
	{
		for(int i = 0; i < count; i++)
		{
			struct sockaddr_in addr = { 0 };
			addr.sin_family = AF_INET;
			if(inet_pton(AF_INET, hosts[i], &addr.sin_addr) != 1)
				continue;
			addr.sin_port = htons(CHIAKI_DISCOVERY_PORT_PS4);
			chiaki_discovery_send(&discovery, &ps4, (struct sockaddr *)&addr, sizeof(addr));
			addr.sin_port = htons(CHIAKI_DISCOVERY_PORT_PS5);
			chiaki_discovery_send(&discovery, &ps5, (struct sockaddr *)&addr, sizeof(addr));
		}
		usleep((useconds_t)interval_ms * 1000);
	}

	chiaki_discovery_thread_stop(&thread);
	chiaki_discovery_fini(&discovery);
	return true;
}

// ---------------------------------------------------------------- 注册

struct APRegist
{
	ChiakiRegist regist;
	char *host;
	APRegistCallback cb;
	void *ctx;
};

static void regist_cb(ChiakiRegistEvent *event, void *user)
{
	APRegist *r = user;
	APRegisteredHost host;
	memset(&host, 0, sizeof(host));
	int result = 1;
	switch(event->type)
	{
		case CHIAKI_REGIST_EVENT_TYPE_FINISHED_SUCCESS:
		{
			ChiakiRegisteredHost *h = event->registered_host;
			result = 0;
			host.target = (int)h->target;
			memcpy(host.regist_key, h->rp_regist_key, sizeof(host.regist_key));
			memcpy(host.rp_key, h->rp_key, sizeof(host.rp_key));
			memcpy(host.server_mac, h->server_mac, sizeof(host.server_mac));
			copy_str(host.nickname, sizeof(host.nickname), h->server_nickname);
			break;
		}
		case CHIAKI_REGIST_EVENT_TYPE_FINISHED_CANCELED:
			result = 2;
			break;
		default:
			result = 1;
			break;
	}
	r->cb(result, result == 0 ? &host : NULL, r->ctx);
}

APRegist *ap_regist_start(const char *host, int target, const uint8_t account_id[8], uint32_t pin,
	APRegistCallback cb, void *ctx)
{
	APRegist *r = calloc(1, sizeof(APRegist));
	if(!r)
		return NULL;
	r->host = strdup(host);
	r->cb = cb;
	r->ctx = ctx;

	ChiakiRegistInfo info;
	memset(&info, 0, sizeof(info));
	info.target = (ChiakiTarget)target;
	info.host = r->host;
	info.broadcast = false;
	info.psn_online_id = NULL;
	memcpy(info.psn_account_id, account_id, CHIAKI_PSN_ACCOUNT_ID_SIZE);
	info.pin = pin;
	info.console_pin = 0;
	info.holepunch_info = NULL;
	info.rudp = NULL;

	if(chiaki_regist_start(&r->regist, &g_log, &info, regist_cb, r) != CHIAKI_ERR_SUCCESS)
	{
		free(r->host);
		free(r);
		return NULL;
	}
	return r;
}

void ap_regist_free(APRegist *regist)
{
	if(!regist)
		return;
	chiaki_regist_stop(&regist->regist);
	chiaki_regist_fini(&regist->regist);
	free(regist->host);
	free(regist);
}

// ---------------------------------------------------------------- 唤醒

bool ap_wakeup(const char *host, const char regist_key[16], bool ps5)
{
	// 与上游 GUI 一致：regist key 截到第一个 \0，按十六进制解析，最多 8 个字符
	char key[17] = { 0 };
	memcpy(key, regist_key, 16);
	size_t len = strlen(key);
	if(len == 0 || len > 8)
		return false;
	char *end = NULL;
	uint64_t credential = strtoull(key, &end, 16);
	if(!end || *end != '\0')
		return false;
	return chiaki_discovery_wakeup(&g_log, NULL, host, credential, ps5) == CHIAKI_ERR_SUCCESS;
}

// ---------------------------------------------------------------- 会话

struct APSession
{
	ChiakiSession session;
	uint64_t stats_bytes;   // 状态条自算码率用（ap_bitrate）
	uint64_t stats_ms;
	ChiakiOpusDecoder opus;
	ChiakiControllerState controller;
	int8_t touch_id;
	char *host;
	APSessionCallbacks cb;
	// 触觉音频 → 震动：每 HAPTICS_PACKETS 个包取最大值发一次
	int haptics_packets;
	uint8_t haptics_left, haptics_right;
	bool haptics_active;
};

#define HAPTICS_PACKETS 3          // chiaki-ng: RUMBLE_HAPTICS_PACKETS_PER_RUMBLE
#define HAPTICS_MIN_STRENGTH 100   // chiaki-ng: HAPTIC_RUMBLE_MIN_STRENGTH

// 平均幅度（0–65535）→ 0–255；低于门限算 0，过了门限至少给 1，免得被当成停止
static uint8_t haptics_level(uint64_t avg)
{
	if(avg <= HAPTICS_MIN_STRENGTH)
		return 0;
	avg >>= 8;
	return avg == 0 ? 1 : (avg > 255 ? 255 : (uint8_t)avg);
}

void ap_haptics_strength(const int16_t *pcm, size_t frames, uint8_t *left, uint8_t *right)
{
	*left = *right = 0;
	if(!pcm || frames == 0)
		return;
	uint64_t suml = 0, sumr = 0;
	for(size_t i = 0; i < frames; i++)
	{
		int32_t l = pcm[2 * i], r = pcm[2 * i + 1];
		suml += (uint64_t)(l < 0 ? -l : l) * 2;
		sumr += (uint64_t)(r < 0 ? -r : r) * 2;
	}
	*left = haptics_level(suml / frames);
	*right = haptics_level(sumr / frames);
}

static void haptics_cb(uint8_t *buf, size_t buf_size, void *user)
{
	APSession *s = user;
	if(!s->cb.event || buf_size == 0 || buf_size % (2 * sizeof(int16_t)) != 0)
		return;
	uint8_t l, r;
	ap_haptics_strength((const int16_t *)buf, buf_size / (2 * sizeof(int16_t)), &l, &r);
	if(l > s->haptics_left) s->haptics_left = l;
	if(r > s->haptics_right) s->haptics_right = r;
	if(++s->haptics_packets < HAPTICS_PACKETS)
		return;
	l = s->haptics_left; r = s->haptics_right;
	s->haptics_packets = 0;
	s->haptics_left = s->haptics_right = 0;
	bool active = l > 0 || r > 0;
	if(active || s->haptics_active)
		s->cb.event(AP_EVENT_HAPTICS, NULL, false, l, r, s->cb.ctx);
	s->haptics_active = active;
}

static bool video_cb(uint8_t *buf, size_t buf_size, int32_t frames_lost, bool frame_recovered, void *user)
{
	APSession *s = user;
	if(s->cb.video)
		s->cb.video(buf, buf_size, frames_lost, frame_recovered, s->cb.ctx);
	return true;
}

static void audio_settings_cb(uint32_t channels, uint32_t rate, void *user)
{
	APSession *s = user;
	if(s->cb.audio_settings)
		s->cb.audio_settings(channels, rate, s->cb.ctx);
}

static void audio_frame_cb(int16_t *buf, size_t samples_count, void *user)
{
	APSession *s = user;
	if(s->cb.audio_frame)
		s->cb.audio_frame(buf, samples_count, s->cb.ctx);
}

static uint8_t quit_reason(ChiakiQuitReason reason)
{
	switch(reason)
	{
		case CHIAKI_QUIT_REASON_STOPPED: return AP_QUIT_STOPPED;
		case CHIAKI_QUIT_REASON_SESSION_REQUEST_UNKNOWN: return AP_QUIT_REQUEST_REJECTED;
		case CHIAKI_QUIT_REASON_SESSION_REQUEST_CONNECTION_REFUSED: return AP_QUIT_REFUSED;
		case CHIAKI_QUIT_REASON_SESSION_REQUEST_RP_IN_USE: return AP_QUIT_IN_USE;
		case CHIAKI_QUIT_REASON_SESSION_REQUEST_RP_CRASH: return AP_QUIT_RP_CRASH;
		case CHIAKI_QUIT_REASON_SESSION_REQUEST_RP_VERSION_MISMATCH: return AP_QUIT_VERSION_MISMATCH;
		case CHIAKI_QUIT_REASON_CTRL_UNKNOWN:
		case CHIAKI_QUIT_REASON_CTRL_CONNECT_FAILED:
		case CHIAKI_QUIT_REASON_CTRL_CONNECTION_REFUSED: return AP_QUIT_CONNECT_FAILED;
		case CHIAKI_QUIT_REASON_STREAM_CONNECTION_UNKNOWN: return AP_QUIT_STREAM_LOST;
		case CHIAKI_QUIT_REASON_STREAM_CONNECTION_REMOTE_DISCONNECTED: return AP_QUIT_REMOTE_DISCONNECTED;
		case CHIAKI_QUIT_REASON_STREAM_CONNECTION_REMOTE_SHUTDOWN: return AP_QUIT_REMOTE_SHUTDOWN;
		default: return AP_QUIT_UNKNOWN;
	}
}

static void event_cb(ChiakiEvent *event, void *user)
{
	APSession *s = user;
	if(!s->cb.event)
		return;
	switch(event->type)
	{
		case CHIAKI_EVENT_CONNECTED:
			s->cb.event(AP_EVENT_CONNECTED, NULL, false, 0, 0, s->cb.ctx);
			break;
		case CHIAKI_EVENT_QUIT:
			s->cb.event(AP_EVENT_QUIT,
				event->quit.reason_str ? event->quit.reason_str : chiaki_quit_reason_string(event->quit.reason),
				chiaki_quit_reason_is_error(event->quit.reason), quit_reason(event->quit.reason), 0, s->cb.ctx);
			break;
		case CHIAKI_EVENT_RUMBLE:
			s->cb.event(AP_EVENT_RUMBLE, NULL, false, event->rumble.left, event->rumble.right, s->cb.ctx);
			break;
		case CHIAKI_EVENT_LOGIN_PIN_REQUEST:
			s->cb.event(AP_EVENT_LOGIN_PIN_REQUEST, NULL, event->login_pin_request.pin_incorrect, 0, 0, s->cb.ctx);
			break;
		default:
			break;
	}
}

APSession *ap_session_start(const APSessionConfig *config, const APSessionCallbacks *callbacks)
{
	APSession *s = calloc(1, sizeof(APSession));
	if(!s)
		return NULL;
	s->host = strdup(config->host);
	s->cb = *callbacks;
	s->touch_id = -1;
	chiaki_controller_state_set_idle(&s->controller);

	ChiakiConnectInfo info;
	memset(&info, 0, sizeof(info));
	info.ps5 = config->ps5;
	info.host = s->host;
	memcpy(info.regist_key, config->regist_key, sizeof(info.regist_key));
	memcpy(info.morning, config->rp_key, sizeof(info.morning));
	chiaki_connect_video_profile_preset(&info.video_profile,
		config->height >= 1080 ? CHIAKI_VIDEO_RESOLUTION_PRESET_1080p : CHIAKI_VIDEO_RESOLUTION_PRESET_720p,
		config->fps >= 60 ? CHIAKI_VIDEO_FPS_PRESET_60 : CHIAKI_VIDEO_FPS_PRESET_30);
	// PS4 只有 H.264
	info.video_profile.codec = (config->ps5 && config->h265) ? CHIAKI_CODEC_H265 : CHIAKI_CODEC_H264;
	info.video_profile_auto_downgrade = true;
	info.enable_keyboard = false;
	// PS5 只在 DualSense 模式下把触觉反馈（多数 PS5 游戏的震动）经触觉音频发过来，chiaki-ng 也总是打开
	info.enable_dualsense = config->ps5;
	info.auto_regist = false;
	info.holepunch_session = NULL;
	info.rudp_sock = NULL;
	memcpy(info.psn_account_id, config->account_id, sizeof(info.psn_account_id));
	info.packet_loss_max = 0.05;
	info.enable_idr_on_fec_failure = true;

	if(chiaki_session_init(&s->session, &info, &g_log) != CHIAKI_ERR_SUCCESS)
	{
		free(s->host);
		free(s);
		return NULL;
	}

	chiaki_opus_decoder_init(&s->opus, &g_log);
	chiaki_opus_decoder_set_cb(&s->opus, audio_settings_cb, audio_frame_cb, s);
	ChiakiAudioSink sink;
	chiaki_opus_decoder_get_sink(&s->opus, &sink);
	chiaki_session_set_audio_sink(&s->session, &sink);
	chiaki_session_set_video_sample_cb(&s->session, video_cb, s);
	chiaki_session_set_event_cb(&s->session, event_cb, s);
	if(config->ps5)
	{
		ChiakiAudioSink haptics = { 0 };
		haptics.user = s;
		haptics.frame_cb = haptics_cb;
		chiaki_session_set_haptics_sink(&s->session, &haptics);
	}

	if(chiaki_session_start(&s->session) != CHIAKI_ERR_SUCCESS)
	{
		chiaki_session_fini(&s->session);
		chiaki_opus_decoder_fini(&s->opus);
		free(s->host);
		free(s);
		return NULL;
	}
	return s;
}

void ap_session_stop(APSession *s)
{
	if(!s)
		return;
	chiaki_session_stop(&s->session);
	chiaki_session_join(&s->session);
	chiaki_session_fini(&s->session);
	chiaki_opus_decoder_fini(&s->opus);
	free(s->host);
	free(s);
}

void ap_session_goto_bed(APSession *s)
{
	if(s)
		chiaki_session_goto_bed(&s->session);
}

void ap_session_request_idr(APSession *s)
{
	if(s)
		chiaki_session_request_idr(&s->session);
}

void ap_session_set_controller(APSession *s, const APControllerState *in)
{
	if(!s)
		return;
	ChiakiControllerState *st = &s->controller;
	st->buttons = in->buttons;
	st->l2_state = in->l2;
	st->r2_state = in->r2;
	st->left_x = in->left_x;
	st->left_y = in->left_y;
	st->right_x = in->right_x;
	st->right_y = in->right_y;
	st->gyro_x = in->gyro_x; st->gyro_y = in->gyro_y; st->gyro_z = in->gyro_z;
	st->accel_x = in->accel_x; st->accel_y = in->accel_y; st->accel_z = in->accel_z;
	st->orient_x = in->orient_x; st->orient_y = in->orient_y; st->orient_z = in->orient_z; st->orient_w = in->orient_w;

	if(in->touch_down)
	{
		if(s->touch_id < 0)
			s->touch_id = chiaki_controller_state_start_touch(st, in->touch_x, in->touch_y);
		else
			chiaki_controller_state_set_touch_pos(st, (uint8_t)s->touch_id, in->touch_x, in->touch_y);
	}
	else if(s->touch_id >= 0)
	{
		chiaki_controller_state_stop_touch(st, (uint8_t)s->touch_id);
		s->touch_id = -1;
	}
	chiaki_session_set_controller_state(&s->session, st);
}

// ACPlay：chiaki 只在收到主机的"连接质量"报告时才更新 measured_bitrate，PS4 不发这个报告，
// 状态条码率一直是 0（店里 Tab S8+ 实测 11-16）。没有报告时按收到的视频字节数自己算：
// 两次读取之间新增的字节 / 间隔。只读计数不清零，不影响拥塞控制。
static double ap_bitrate(ChiakiSession *session, uint64_t *last_bytes, uint64_t *last_ms)
{
	if(session->stream_connection.measured_bitrate > 0)
		return session->stream_connection.measured_bitrate;
	ChiakiVideoReceiver *receiver = session->stream_connection.video_receiver;
	if(!receiver)
		return 0;
	uint64_t bytes = receiver->frame_processor.stream_stats.bytes;
	uint64_t now = chiaki_time_now_monotonic_ms();
	double mbps = 0;
	if(*last_ms && now > *last_ms && bytes >= *last_bytes)
		mbps = (double)(bytes - *last_bytes) * 8.0 / ((double)(now - *last_ms) * 1000.0);
	*last_bytes = bytes;
	*last_ms = now;
	return mbps;
}

void ap_session_stats(APSession *s, bool reset, APSessionStats *out)
{
	memset(out, 0, sizeof(*out));
	if(!s)
		return;
	out->measured_bitrate_mbps = ap_bitrate(&s->session, &s->stats_bytes, &s->stats_ms);
	out->rtt_ms = s->session.rtt_us / 1000.0;
	// 不再调 chiaki_packet_stats_get(reset)：拥塞控制线程每 200 ms 也在读并清零同一组计数，
	// 我们一抢，它报给主机的丢包就偏低（主机不降码率），我们读到的也只是零碎样本（安卓华为实测 4%～27% 乱跳）
	(void)reset;
	out->packet_loss = s->session.stream_connection.congestion_control.packet_loss;
}

bool ap_tcp_ping(const char *host, uint16_t port, int count, int timeout_ms, double *rtt_ms)
{
	struct sockaddr_in addr = { 0 };
	addr.sin_family = AF_INET;
	addr.sin_port = htons(port);
	if(inet_pton(AF_INET, host, &addr.sin_addr) != 1)
		return false;
	for(int i = 0; i < count; i++)
	{
		rtt_ms[i] = -1;
		int fd = socket(AF_INET, SOCK_STREAM, 0);
		if(fd < 0)
			return false;
		int on = 1;
		setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
		fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
		double start = now_ms();
		int r = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
		if(r == 0)
			rtt_ms[i] = now_ms() - start;
		else if(errno == ECONNREFUSED)
			rtt_ms[i] = now_ms() - start;
		else if(errno == EINPROGRESS)
		{
			struct pollfd pfd = { fd, POLLOUT, 0 };
			if(poll(&pfd, 1, timeout_ms) > 0)
			{
				int err = 0;
				socklen_t len = sizeof(err);
				getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len);
				if(err == 0 || err == ECONNREFUSED)   // 握手完成或被 RST 拒绝都说明包到了主机又回来了
					rtt_ms[i] = now_ms() - start;
			}
		}
		close(fd);
		usleep(20 * 1000);
	}
	return true;
}

// 隧道客户端实现（和安卓共用一份）
#include "APTunnelImpl.h"
