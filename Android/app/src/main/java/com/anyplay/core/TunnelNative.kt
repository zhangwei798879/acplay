package com.anyplay.core

/** 隧道（V0 远程直连）的原生接口，实现在 cpp/chiaki/acplay-tunnel.c（和苹果共用 APTunnelImpl.h） */
object TunnelNative {
    init { System.loadLibrary("acplay-jni") }

    /** 新建隧道 socket 并查 STUN：返回 [句柄, 公网端口]，公网 IP（或失败原因）在 out[0] */
    @JvmStatic external fun open(out: Array<String?>): LongArray
    /** 连网关：成功返回 null，失败返回原因。console 传 "0.0.0.0" = 只查询的会话 */
    @JvmStatic external fun connect(handle: Long, host: String, port: Int, punch: Boolean, token: String, console: String): String?
    @JvmStatic external fun stop(handle: Long)
    @JvmStatic external fun idleMs(handle: Long): Int
    /** 经隧道调网关接口：返回状态码（失败 -1），JSON 在 out[0] */
    @JvmStatic external fun api(handle: Long, method: Int, path: String, body: String?, timeoutMs: Int, out: Array<String?>): Int
    @JvmStatic external fun restun(handle: Long, out: Array<String?>): Int
    @JvmStatic external fun repunch(handle: Long): Boolean
}
