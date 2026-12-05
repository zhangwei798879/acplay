// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL

#include "video-decoder.h"

#include <jni.h>

#include <media/NdkMediaCodec.h>
#include <media/NdkMediaFormat.h>
#include <android/native_window_jni.h>

#include <string.h>
#include <stdlib.h>

#define INPUT_BUFFER_TIMEOUT_MS 10
// 投递线程里等解码器空位：不再卡收包，可以多等（Moonlight 是一直等）；最多约 300 ms
#define INPUT_BUFFER_ATTEMPTS 30

static void *android_chiaki_video_decoder_output_thread_func(void *user);
static void *input_thread_func(void *user);
static bool feed_codec(AndroidChiakiVideoDecoder *decoder, uint8_t *buf, size_t buf_size);

ChiakiErrorCode android_chiaki_video_decoder_init(AndroidChiakiVideoDecoder *decoder, ChiakiLog *log, int32_t target_width, int32_t target_height, ChiakiCodec codec)
{
	decoder->log = log;
	decoder->codec = NULL;
	decoder->timestamp_cur = 0;
	decoder->target_width = target_width;
	decoder->target_height = target_height;
	decoder->target_codec = codec;
	decoder->shutdown_output = false;
	decoder->queue_head = 0;
	decoder->queue_count = 0;
	decoder->input_shutdown = false;
	decoder->feed_failed = false;
	ChiakiErrorCode err = chiaki_mutex_init(&decoder->codec_mutex, false);
	if(err != CHIAKI_ERR_SUCCESS)
		return err;
	err = chiaki_mutex_init(&decoder->queue_mutex, false);
	if(err != CHIAKI_ERR_SUCCESS)
		goto fail_codec_mutex;
	err = chiaki_cond_init(&decoder->queue_cond);
	if(err != CHIAKI_ERR_SUCCESS)
		goto fail_queue_mutex;
	err = chiaki_thread_create(&decoder->input_thread, input_thread_func, decoder);
	if(err != CHIAKI_ERR_SUCCESS)
		goto fail_cond;
	return CHIAKI_ERR_SUCCESS;
fail_cond:
	chiaki_cond_fini(&decoder->queue_cond);
fail_queue_mutex:
	chiaki_mutex_fini(&decoder->queue_mutex);
fail_codec_mutex:
	chiaki_mutex_fini(&decoder->codec_mutex);
	return err;
}

static void queue_clear(AndroidChiakiVideoDecoder *decoder)
{
	while(decoder->queue_count > 0)
	{
		free(decoder->queue[decoder->queue_head].data);
		decoder->queue_head = (decoder->queue_head + 1) % ANDROID_VIDEO_QUEUE_SIZE;
		decoder->queue_count--;
	}
}

static void *input_thread_func(void *user)
{
	AndroidChiakiVideoDecoder *decoder = user;
	chiaki_mutex_lock(&decoder->queue_mutex);
	while(true)
	{
		while(!decoder->input_shutdown && decoder->queue_count == 0)
			chiaki_cond_wait(&decoder->queue_cond, &decoder->queue_mutex);
		if(decoder->input_shutdown)
			break;
		uint8_t *data = decoder->queue[decoder->queue_head].data;
		size_t size = decoder->queue[decoder->queue_head].size;
		decoder->queue_head = (decoder->queue_head + 1) % ANDROID_VIDEO_QUEUE_SIZE;
		decoder->queue_count--;
		chiaki_mutex_unlock(&decoder->queue_mutex);
		bool fed = feed_codec(decoder, data, size);
		free(data);
		chiaki_mutex_lock(&decoder->queue_mutex);
		if(!fed)
			decoder->feed_failed = true;
	}
	queue_clear(decoder);
	chiaki_mutex_unlock(&decoder->queue_mutex);
	return NULL;
}

static void kill_decoder(AndroidChiakiVideoDecoder *decoder)
{
	chiaki_mutex_lock(&decoder->codec_mutex);
	decoder->shutdown_output = true;
	ssize_t codec_buf_index = AMediaCodec_dequeueInputBuffer(decoder->codec, 1000);
	if(codec_buf_index >= 0)
	{
		CHIAKI_LOGI(decoder->log, "Video Decoder sending EOS buffer");
		AMediaCodec_queueInputBuffer(decoder->codec, (size_t)codec_buf_index, 0, 0, decoder->timestamp_cur++, AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM);
		AMediaCodec_stop(decoder->codec);
		chiaki_mutex_unlock(&decoder->codec_mutex);
		chiaki_thread_join(&decoder->output_thread, NULL);
	}
	else
	{
		CHIAKI_LOGE(decoder->log, "Failed to get input buffer for shutting down Video Decoder!");
		AMediaCodec_stop(decoder->codec);
		chiaki_mutex_unlock(&decoder->codec_mutex);
	}
	AMediaCodec_delete(decoder->codec);
	decoder->codec = NULL;
	decoder->shutdown_output = false;
}

void android_chiaki_video_decoder_fini(AndroidChiakiVideoDecoder *decoder)
{
	chiaki_mutex_lock(&decoder->queue_mutex);
	decoder->input_shutdown = true;
	chiaki_cond_signal(&decoder->queue_cond);
	chiaki_mutex_unlock(&decoder->queue_mutex);
	chiaki_thread_join(&decoder->input_thread, NULL);
	chiaki_cond_fini(&decoder->queue_cond);
	chiaki_mutex_fini(&decoder->queue_mutex);
	if(decoder->codec)
		kill_decoder(decoder);
	chiaki_mutex_fini(&decoder->codec_mutex);
}

void android_chiaki_video_decoder_set_surface(AndroidChiakiVideoDecoder *decoder, JNIEnv *env, jobject surface)
{
	chiaki_mutex_lock(&decoder->codec_mutex);

	if(!surface)
	{
		if(decoder->codec)
		{
			kill_decoder(decoder);
			CHIAKI_LOGI(decoder->log, "Decoder shut down after surface was removed");
		}
		return;
	}

	if(decoder->codec)
	{
#if __ANDROID_API__ >= 24  // ACPlay：NDK 的 API 23 库里没有这个符号（最低支持降到 Android 6 后链接失败），旧系统跳过换画面
		CHIAKI_LOGI(decoder->log, "Video decoder already initialized, swapping surface");
		ANativeWindow *new_window = surface ? ANativeWindow_fromSurface(env, surface) : NULL;
		AMediaCodec_setOutputSurface(decoder->codec, new_window);
		ANativeWindow_release(decoder->window);
		decoder->window = new_window;
#else
		CHIAKI_LOGE(decoder->log, "Video Decoder already initialized");
#endif
		goto beach;
	}

	decoder->window = ANativeWindow_fromSurface(env, surface);

	const char *mime = chiaki_codec_is_h265(decoder->target_codec) ? "video/hevc" : "video/avc";
	CHIAKI_LOGI(decoder->log, "Initializing decoder with mime %s", mime);

	decoder->codec = AMediaCodec_createDecoderByType(mime);
	if(!decoder->codec)
	{
		CHIAKI_LOGE(decoder->log, "Failed to create AMediaCodec for mime type %s", mime);
		goto error_surface;
	}

	// ACPlay：按 Moonlight 安卓版 MediaCodecHelper.setDecoderLowLatencyOptions 的做法开低延迟。
	// 从最全的一组参数试起，解码器拒绝就去掉一层再试；不认识的 vendor 参数解码器一般直接忽略。
	// 盒子（RK3399 / 晶晨 S905）不开低延迟时会攒帧，输入缓冲被占满，收包线程跟着卡住丢帧（11-12 店里实测）
	AMediaFormat *format = NULL;
	media_status_t r = AMEDIA_ERROR_UNKNOWN;
	for(int try_number = 0; try_number <= 3; try_number++)
	{
		format = AMediaFormat_new();
		AMediaFormat_setString(format, AMEDIAFORMAT_KEY_MIME, mime);
		AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_WIDTH, decoder->target_width);
		AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_HEIGHT, decoder->target_height);
		if(try_number < 1)
		{
			AMediaFormat_setInt32(format, "low-latency", 1);                  // Android 11+ 标准参数
			// 各家芯片自己的低延迟开关（高通 / 麒麟 / 三星 / 晶晨）
			AMediaFormat_setInt32(format, "vendor.qti-ext-dec-picture-order.enable", 1);
			AMediaFormat_setInt32(format, "vendor.qti-ext-dec-low-latency.enable", 1);
			AMediaFormat_setInt32(format, "vendor.hisi-ext-low-latency-video-dec.video-scene-for-low-latency-req", 1);
			AMediaFormat_setInt32(format, "vendor.hisi-ext-low-latency-video-dec.video-scene-for-low-latency-rdy", -1);
			AMediaFormat_setInt32(format, "vendor.rtc-ext-dec-low-latency.enable", 1);
			AMediaFormat_setInt32(format, "vendor.low-latency.enable", 1);
		}
		if(try_number < 2)
			AMediaFormat_setInt32(format, "vdec-lowlatency", 1);              // 联发科 / 晶晨
		if(try_number < 3)
			AMediaFormat_setInt32(format, "priority", 0);                     // 实时优先级
		r = AMediaCodec_configure(decoder->codec, format, decoder->window, NULL, 0);
		AMediaFormat_delete(format);
		if(r == AMEDIA_OK)
		{
			CHIAKI_LOGI(decoder->log, "AMediaCodec configured with low latency option set %d", try_number);
			break;
		}
		CHIAKI_LOGW(decoder->log, "AMediaCodec_configure() failed with option set %d: %d", try_number, (int)r);
		// configure 失败后解码器进入未初始化状态，需要重建再试
		AMediaCodec_delete(decoder->codec);
		decoder->codec = AMediaCodec_createDecoderByType(mime);
		if(!decoder->codec)
			goto error_surface;
	}
	if(r != AMEDIA_OK)
	{
		CHIAKI_LOGE(decoder->log, "AMediaCodec_configure() failed with all option sets");
		goto error_codec;
	}

	r = AMediaCodec_start(decoder->codec);
	if(r != AMEDIA_OK)
	{
		CHIAKI_LOGE(decoder->log, "AMediaCodec_start() failed: %d", (int)r);
		goto error_codec;
	}

	ChiakiErrorCode err = chiaki_thread_create(&decoder->output_thread, android_chiaki_video_decoder_output_thread_func, decoder);
	if(err != CHIAKI_ERR_SUCCESS)
	{
		CHIAKI_LOGE(decoder->log, "Failed to create output thread for AMediaCodec");
		goto error_codec;
	}

	goto beach;

error_codec:
	AMediaCodec_delete(decoder->codec);
	decoder->codec = NULL;

error_surface:
	ANativeWindow_release(decoder->window);
	decoder->window = NULL;

beach:
	chiaki_mutex_unlock(&decoder->codec_mutex);
}

static bool feed_codec(AndroidChiakiVideoDecoder *decoder, uint8_t *buf, size_t buf_size)
{
	bool r = true;
	chiaki_mutex_lock(&decoder->codec_mutex);

	if(!decoder->codec)
	{
		CHIAKI_LOGE(decoder->log, "Received video data, but decoder is not initialized!");
		goto beach;
	}

	while(buf_size > 0)
	{
		// 解码器暂时没空位：在投递线程里等（不影响收包）；每轮之间放开锁，切换画面窗口时不卡
		ssize_t codec_buf_index = -1;
		for(int attempt = 0; attempt < INPUT_BUFFER_ATTEMPTS && codec_buf_index < 0 && decoder->codec; attempt++)
		{
			codec_buf_index = AMediaCodec_dequeueInputBuffer(decoder->codec, INPUT_BUFFER_TIMEOUT_MS * 1000);
			if(codec_buf_index < 0)
			{
				chiaki_mutex_unlock(&decoder->codec_mutex);
				chiaki_mutex_lock(&decoder->codec_mutex);
			}
		}
		if(!decoder->codec)
			goto beach;
		if(codec_buf_index < 0)
		{
			CHIAKI_LOGE(decoder->log, "Failed to get input buffer");
			r = false;
			goto beach;
		}

		size_t codec_buf_size;
		uint8_t *codec_buf = AMediaCodec_getInputBuffer(decoder->codec, (size_t)codec_buf_index, &codec_buf_size);
		size_t codec_sample_size = buf_size;
		if(codec_sample_size > codec_buf_size)
		{
			//CHIAKI_LOGD(decoder->log, "Sample is bigger than buffer, splitting");
			codec_sample_size = codec_buf_size;
		}
		memcpy(codec_buf, buf, codec_sample_size);
		media_status_t r = AMediaCodec_queueInputBuffer(decoder->codec, (size_t)codec_buf_index, 0, codec_sample_size, decoder->timestamp_cur++, 0); // timestamp just raised by 1 for maximum realtime
		if(r != AMEDIA_OK)
		{
			CHIAKI_LOGE(decoder->log, "AMediaCodec_queueInputBuffer() failed: %d", (int)r);
		}
		buf += codec_sample_size;
		buf_size -= codec_sample_size;

	}

beach:
	chiaki_mutex_unlock(&decoder->codec_mutex);
	return r;
}

bool android_chiaki_video_decoder_video_sample(uint8_t *buf, size_t buf_size, int32_t frames_lost, bool frame_recovered, void *user)
{
	AndroidChiakiVideoDecoder *decoder = user;
	uint8_t *copy = malloc(buf_size);
	if(!copy)
		return false;
	memcpy(copy, buf, buf_size);
	chiaki_mutex_lock(&decoder->queue_mutex);
	bool ok = !decoder->feed_failed;
	decoder->feed_failed = false;
	if(decoder->queue_count >= ANDROID_VIDEO_QUEUE_SIZE)
	{
		// 积压太多（解码器长时间不动）：扔掉旧帧，返回失败让主机发关键帧重新开始
		CHIAKI_LOGE(decoder->log, "Video queue full, dropping %zu frames", decoder->queue_count);
		queue_clear(decoder);
		ok = false;
	}
	size_t tail = (decoder->queue_head + decoder->queue_count) % ANDROID_VIDEO_QUEUE_SIZE;
	decoder->queue[tail].data = copy;
	decoder->queue[tail].size = buf_size;
	decoder->queue_count++;
	chiaki_cond_signal(&decoder->queue_cond);
	chiaki_mutex_unlock(&decoder->queue_mutex);
	return ok;
}

static void *android_chiaki_video_decoder_output_thread_func(void *user)
{
	AndroidChiakiVideoDecoder *decoder = user;

	while(1)
	{
		AMediaCodecBufferInfo info;
		ssize_t status = AMediaCodec_dequeueOutputBuffer(decoder->codec, &info, -1);
		if(status >= 0)
		{
			AMediaCodec_releaseOutputBuffer(decoder->codec, (size_t)status, info.size != 0);
			if(info.flags & AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM)
			{
				CHIAKI_LOGI(decoder->log, "AMediaCodec reported EOS");
				break;
			}
		}
		else
		{
			chiaki_mutex_lock(&decoder->codec_mutex);
			bool shutdown = decoder->shutdown_output;
			chiaki_mutex_unlock(&decoder->codec_mutex);
			if(shutdown)
			{
				CHIAKI_LOGI(decoder->log, "Video Decoder Output Thread detected shutdown after reported error");
				break;
			}
		}
	}

	CHIAKI_LOGI(decoder->log, "Video Decoder Output Thread exiting");

	return NULL;
}