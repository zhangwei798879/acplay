// ACPlay 隧道（V0 远程直连）的安卓 JNI 接口。实现和苹果共用 App/Shared/Bridge/APTunnelImpl.h（不复制），
// HMAC 用 chiaki 已链接的 OpenSSL。Kotlin 侧见 com.anyplay.core.TunnelNative。
#include <jni.h>
#include "APTunnelImpl.h"

#define TN(name) Java_com_anyplay_core_TunnelNative_##name

static jstring tn_str(JNIEnv *env, const char *s) { return (*env)->NewStringUTF(env, s ? s : ""); }

// 返回 [句柄, 公网端口]，公网 IP 写进 out[0]（String[1]）；失败句柄为 0，原因写进 out[0]
JNIEXPORT jlongArray JNICALL TN(open)(JNIEnv *env, jclass cls, jobjectArray out)
{
	char ip[64] = { 0 }, err[128] = { 0 };
	int port = 0;
	APTunnel *t = ap_tunnel_open(ip, sizeof(ip), &port, err, sizeof(err));
	(*env)->SetObjectArrayElement(env, out, 0, tn_str(env, t ? ip : err));
	jlong vals[2] = { (jlong)(intptr_t)t, port };
	jlongArray r = (*env)->NewLongArray(env, 2);
	(*env)->SetLongArrayRegion(env, r, 0, 2, vals);
	return r;
}

// 失败返回原因，成功返回 null
JNIEXPORT jstring JNICALL TN(connect)(JNIEnv *env, jclass cls, jlong h, jstring host, jint port, jboolean punch, jstring token, jstring console)
{
	const char *chost = (*env)->GetStringUTFChars(env, host, NULL);
	const char *ctoken = (*env)->GetStringUTFChars(env, token, NULL);
	const char *cconsole = (*env)->GetStringUTFChars(env, console, NULL);
	char err[128] = { 0 };
	bool ok = ap_tunnel_connect((APTunnel *)(intptr_t)h, chost, port, punch, ctoken, cconsole, err, sizeof(err));
	(*env)->ReleaseStringUTFChars(env, host, chost);
	(*env)->ReleaseStringUTFChars(env, token, ctoken);
	(*env)->ReleaseStringUTFChars(env, console, cconsole);
	return ok ? NULL : tn_str(env, err);
}

JNIEXPORT void JNICALL TN(stop)(JNIEnv *env, jclass cls, jlong h)
{
	ap_tunnel_stop((APTunnel *)(intptr_t)h);
}

JNIEXPORT jint JNICALL TN(idleMs)(JNIEnv *env, jclass cls, jlong h)
{
	return ap_tunnel_idle_ms((APTunnel *)(intptr_t)h);
}

// 返回 HTTP 状态码（失败 -1），回应 JSON 写进 out[0]
JNIEXPORT jint JNICALL TN(api)(JNIEnv *env, jclass cls, jlong h, jint method, jstring path, jstring body, jint timeoutMs, jobjectArray out)
{
	const char *cpath = (*env)->GetStringUTFChars(env, path, NULL);
	const char *cbody = body ? (*env)->GetStringUTFChars(env, body, NULL) : NULL;
	char buf[2048] = { 0 };
	int code = ap_tunnel_api((APTunnel *)(intptr_t)h, method, cpath, cbody, buf, sizeof(buf), timeoutMs);
	(*env)->ReleaseStringUTFChars(env, path, cpath);
	if(cbody)
		(*env)->ReleaseStringUTFChars(env, body, cbody);
	(*env)->SetObjectArrayElement(env, out, 0, tn_str(env, buf));
	return code;
}

// 断线重连：新端口查公网地址；返回端口（失败 -1），IP 写进 out[0]
JNIEXPORT jint JNICALL TN(restun)(JNIEnv *env, jclass cls, jlong h, jobjectArray out)
{
	char ip[64] = { 0 };
	int port = 0;
	if(!ap_tunnel_restun((APTunnel *)(intptr_t)h, ip, sizeof(ip), &port))
		return -1;
	(*env)->SetObjectArrayElement(env, out, 0, tn_str(env, ip));
	return port;
}

JNIEXPORT jboolean JNICALL TN(repunch)(JNIEnv *env, jclass cls, jlong h)
{
	return ap_tunnel_repunch((APTunnel *)(intptr_t)h);
}
