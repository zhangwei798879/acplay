// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL

#ifndef CHIAKI_JNI_VIDEO_DECODER_H
#define CHIAKI_JNI_VIDEO_DECODER_H

#include <jni.h>

#include <chiaki/thread.h>
#include <chiaki/log.h>

typedef struct AMediaCodec AMediaCodec;
typedef struct ANativeWindow ANativeWindow;

#define ANDROID_VIDEO_QUEUE_SIZE 16

typedef struct android_chiaki_video_decoder_t
{
	ChiakiLog *log;
	ChiakiMutex codec_mutex;
	AMediaCodec *codec;
	ANativeWindow *window;
	uint64_t timestamp_cur;
	ChiakiThread output_thread;
	bool shutdown_output;
	int32_t target_width;
	int32_t target_height;
	ChiakiCodec target_codec;

	// ACPlay：收包线程只把帧放进队列，由单独的投递线程喂给解码器；
	// 弱盒子（T4 / N1）上解码器偶尔没空位，原来收包线程跟着等，内核 UDP 缓冲溢出、丢包（11-14 T4 实测）
	ChiakiMutex queue_mutex;
	ChiakiCond queue_cond;
	struct { uint8_t *data; size_t size; } queue[ANDROID_VIDEO_QUEUE_SIZE];
	size_t queue_head;
	size_t queue_count;
	bool input_shutdown;
	bool feed_failed; // 投递线程喂失败了：下一帧回调返回 false，让 chiaki 报丢帧、请求关键帧
	ChiakiThread input_thread;
} AndroidChiakiVideoDecoder;

ChiakiErrorCode android_chiaki_video_decoder_init(AndroidChiakiVideoDecoder *decoder, ChiakiLog *log, int32_t target_width, int32_t target_height, ChiakiCodec codec);
void android_chiaki_video_decoder_fini(AndroidChiakiVideoDecoder *decoder);
void android_chiaki_video_decoder_set_surface(AndroidChiakiVideoDecoder *decoder, JNIEnv *env, jobject surface);
bool android_chiaki_video_decoder_video_sample(uint8_t *buf, size_t buf_size, int32_t frames_lost, bool frame_recovered, void *user);

#endif