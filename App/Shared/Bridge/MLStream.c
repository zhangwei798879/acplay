#include "MLStream.h"

#include <moonlight/Limelight.h>
#include <stdlib.h>
#include <string.h>

// Opus 解码复用 ChiakiCore 里已经编进去的 libopus（只声明用到的几个函数）
typedef struct OpusMSDecoder OpusMSDecoder;
OpusMSDecoder *opus_multistream_decoder_create(int32_t Fs, int channels, int streams, int coupled_streams,
	const unsigned char *mapping, int *error);
int opus_multistream_decode(OpusMSDecoder *st, const unsigned char *data, int32_t len, int16_t *pcm,
	int frame_size, int decode_fec);
void opus_multistream_decoder_destroy(OpusMSDecoder *st);

// moonlight-common-c 的回调没有上下文参数，只能用全局状态（同一时间只有一个会话）
static MLStreamCallbacks g_cb;
static uint8_t *g_frame;
static size_t g_frame_cap;
static OpusMSDecoder *g_opus;
static int16_t *g_pcm;
static int g_channels, g_samples_per_frame;
static uint64_t g_bytes;
static uint32_t g_frames_lost;
static int g_last_frame;

static int dr_submit(PDECODE_UNIT unit)
{
	size_t total = 0;
	for(PLENTRY e = unit->bufferList; e; e = e->next)
		total += (size_t)e->length;
	if(total > g_frame_cap)
	{
		uint8_t *bigger = realloc(g_frame, total);
		if(!bigger)
			return DR_NEED_IDR;
		g_frame = bigger;
		g_frame_cap = total;
	}
	size_t offset = 0;
	for(PLENTRY e = unit->bufferList; e; e = e->next)
	{
		memcpy(g_frame + offset, e->data, (size_t)e->length);
		offset += (size_t)e->length;
	}
	// 统计在 moonlight 的解码线程里累加，状态条每秒取一次；读写都是对齐的整数，丢一次计数无所谓
	g_bytes += total;
	if(g_last_frame > 0 && unit->frameNumber > g_last_frame + 1)
		g_frames_lost += (uint32_t)(unit->frameNumber - g_last_frame - 1);
	g_last_frame = unit->frameNumber;
	if(g_cb.video)
		g_cb.video(g_frame, total, unit->frameType == FRAME_TYPE_IDR, g_cb.ctx);
	return DR_OK;
}

static int ar_init(int audio_configuration, const POPUS_MULTISTREAM_CONFIGURATION opus, void *context, int flags)
{
	(void)audio_configuration; (void)context; (void)flags;
	int error = 0;
	g_opus = opus_multistream_decoder_create(opus->sampleRate, opus->channelCount, opus->streams,
		opus->coupledStreams, opus->mapping, &error);
	if(!g_opus)
		return -1;
	g_channels = opus->channelCount;
	g_samples_per_frame = opus->samplesPerFrame;
	g_pcm = malloc(sizeof(int16_t) * (size_t)g_channels * (size_t)g_samples_per_frame);
	if(g_cb.audio_settings)
		g_cb.audio_settings((uint32_t)g_channels, (uint32_t)opus->sampleRate, g_cb.ctx);
	return 0;
}

static void ar_cleanup(void)
{
	if(g_opus)
		opus_multistream_decoder_destroy(g_opus);
	g_opus = NULL;
	free(g_pcm);
	g_pcm = NULL;
}

static void ar_sample(char *data, int length)
{
	if(!g_opus || !g_pcm)
		return;
	// data 为 NULL 表示丢包，交给 Opus 做丢包补偿
	int frames = opus_multistream_decode(g_opus, (const unsigned char *)data, length, g_pcm, g_samples_per_frame, 0);
	if(frames > 0 && g_cb.audio_frame)
		g_cb.audio_frame(g_pcm, (size_t)frames, g_cb.ctx);
}

static void cl_started(void) { if(g_cb.event) g_cb.event(ML_EVENT_CONNECTED, 0, 0, 0, 0, g_cb.ctx); }
static void cl_terminated(int error) { if(g_cb.event) g_cb.event(ML_EVENT_TERMINATED, error, 0, 0, 0, g_cb.ctx); }
static void cl_stage_failed(int stage, int error) { if(g_cb.event) g_cb.event(ML_EVENT_STAGE_FAILED, stage, error, 0, 0, g_cb.ctx); }

static void cl_rumble(unsigned short controller, unsigned short low, unsigned short high)
{
	if(controller == 0 && g_cb.event)
		g_cb.event(ML_EVENT_RUMBLE, 0, 0, low, high, g_cb.ctx);
}

static void cl_status(int status)
{
	if(g_cb.event)
		g_cb.event(status == CONN_STATUS_POOR ? ML_EVENT_POOR_NETWORK : ML_EVENT_NETWORK_OK, 0, 0, 0, 0, g_cb.ctx);
}

int ml_stream_start(const MLStreamConfig *config, const MLStreamCallbacks *callbacks)
{
	g_cb = *callbacks;
	g_bytes = 0;
	g_frames_lost = 0;
	g_last_frame = 0;

	SERVER_INFORMATION server;
	LiInitializeServerInformation(&server);
	server.address = config->address;
	server.serverInfoAppVersion = config->app_version;
	server.serverInfoGfeVersion = config->gfe_version;
	server.rtspSessionUrl = config->rtsp_session_url;
	server.serverCodecModeSupport = config->server_codec_mode_support;

	STREAM_CONFIGURATION stream;
	LiInitializeStreamConfiguration(&stream);
	stream.width = config->width;
	stream.height = config->height;
	stream.fps = config->fps;
	stream.bitrate = config->bitrate_kbps;
	stream.packetSize = 1392;
	stream.streamingRemotely = STREAM_CFG_AUTO;
	stream.audioConfiguration = AUDIO_CONFIGURATION_STEREO;
	stream.supportedVideoFormats = VIDEO_FORMAT_H264 | (config->hevc ? VIDEO_FORMAT_H265 : 0);
	stream.encryptionFlags = ENCFLG_ALL;   // 与 moonlight-ios 一致
	memcpy(stream.remoteInputAesKey, config->ri_key, 16);
	memset(stream.remoteInputAesIv, 0, 16);
	int32_t key_id_be = (int32_t)__builtin_bswap32((uint32_t)config->ri_key_id);
	memcpy(stream.remoteInputAesIv, &key_id_be, sizeof(key_id_be));

	DECODER_RENDERER_CALLBACKS dr;
	LiInitializeVideoCallbacks(&dr);
	dr.submitDecodeUnit = dr_submit;
	dr.capabilities = CAPABILITY_DIRECT_SUBMIT;

	AUDIO_RENDERER_CALLBACKS ar;
	LiInitializeAudioCallbacks(&ar);
	ar.init = ar_init;
	ar.cleanup = ar_cleanup;
	ar.decodeAndPlaySample = ar_sample;
	ar.capabilities = CAPABILITY_DIRECT_SUBMIT;

	CONNECTION_LISTENER_CALLBACKS cl;
	LiInitializeConnectionCallbacks(&cl);
	cl.connectionStarted = cl_started;
	cl.connectionTerminated = cl_terminated;
	cl.stageFailed = cl_stage_failed;
	cl.rumble = cl_rumble;
	cl.connectionStatusUpdate = cl_status;

	return LiStartConnection(&server, &stream, &cl, &dr, &ar, NULL, 0, NULL, 0);
}

void ml_stream_request_idr(void)
{
	LiRequestIdrFrame();
}

void ml_stream_stop(void)
{
	LiStopConnection();
	free(g_frame);
	g_frame = NULL;
	g_frame_cap = 0;
	memset(&g_cb, 0, sizeof(g_cb));
}

void ml_stream_stats(MLStreamStats *out)
{
	memset(out, 0, sizeof(*out));
	out->bytes = g_bytes;
	out->frames_lost = g_frames_lost;
	g_bytes = 0;
	g_frames_lost = 0;
	LiGetEstimatedRttInfo(&out->rtt_ms, &out->rtt_variance_ms);
}

void ml_stream_mouse_move(int16_t dx, int16_t dy)
{
	if(dx || dy)
		LiSendMouseMoveEvent(dx, dy);
}

void ml_stream_mouse_position(int16_t x, int16_t y, int16_t ref_w, int16_t ref_h)
{
	LiSendMousePositionEvent(x, y, ref_w, ref_h);
}

void ml_stream_mouse_button(bool down, int button)
{
	LiSendMouseButtonEvent(down ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE, button);
}

void ml_stream_scroll(int16_t vertical, int16_t horizontal)
{
	if(vertical)
		LiSendHighResScrollEvent(vertical);
	if(horizontal)
		LiSendHighResHScrollEvent(horizontal);
}

void ml_stream_key(uint16_t vk, bool down, uint8_t modifiers)
{
	// 与 moonlight-qt 一致：键码带 0x80 高位标记，表示是 Windows 虚拟键码
	LiSendKeyboardEvent((short)(0x8000 | vk), down ? KEY_ACTION_DOWN : KEY_ACTION_UP, (char)modifiers);
}

void ml_stream_text(const char *utf8, unsigned int length)
{
	if(length)
		LiSendUtf8TextEvent(utf8, length);
}

void ml_stream_controller(uint32_t buttons, uint8_t left_trigger, uint8_t right_trigger,
	int16_t left_x, int16_t left_y, int16_t right_x, int16_t right_y)
{
	LiSendMultiControllerEvent(0, 0x1, (int)buttons, left_trigger, right_trigger, left_x, left_y, right_x, right_y);
}
