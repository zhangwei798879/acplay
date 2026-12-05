// ACPlay 隧道客户端（V0 远程直连第 1 步）：chiaki 照常连 127.0.0.1，
// 本地转发器把 TCP 9295 和 UDP 9296/9297 装进一条 UDP 通道送到网关（Gateway/acplay_tunnel.py），网关转给主机。
// 协议见 docs/REMOTE_CONNECT_RESEARCH.md 第 11 节。纯 C + POSIX socket，苹果和安卓共用（实现在 APTunnelImpl.h）。
#ifndef AP_TUNNEL_H
#define AP_TUNNEL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct APTunnel APTunnel;

// 和网关建会话（阻塞最多约 3 秒），成功后在后台线程里转发，返回句柄；失败返回 NULL，原因写进 err。
// gateway_host：网关地址（IP 或域名），gateway_port：隧道端口（默认 9311），console_ip：主机的局域网 IPv4。
APTunnel *ap_tunnel_start(const char *gateway_host, int gateway_port, const char *token, const char *console_ip,
                          char *err, size_t err_len);

// 打洞用（第 2 步）：先建隧道 socket 并用 STUN 查它的公网地址（阻塞最多约 3 秒），
// 平台层拿这个地址经 MQTT 和网关交换，再调 ap_tunnel_connect。失败返回 NULL。
APTunnel *ap_tunnel_open(char *public_ip, size_t ip_len, int *public_port, char *err, size_t err_len);

// 连网关并开始转发（阻塞最多约 6 秒）。punch：先发 5 个 TTL=3 的包再发 HELLO（第 7.3 节）。
// 失败返回 false，句柄仍要 ap_tunnel_stop 释放。
bool ap_tunnel_connect(APTunnel *tunnel, const char *gateway_host, int gateway_port, bool punch,
                       const char *token, const char *console_ip, char *err, size_t err_len);

// ---- 保活与重连（第 3 步）----
// 距上次收到网关任何包的毫秒数（转发线程每 5 秒发 PING，网关回 PONG）
int ap_tunnel_idle_ms(APTunnel *tunnel);
// 断线后：新开一个端口查公网地址（不沿用旧端口，见实现里的说明），阻塞最多约 3 秒
bool ap_tunnel_restun(APTunnel *tunnel, char *public_ip, size_t ip_len, int *public_port);
// 经 MQTT 让网关重新打洞后调用：新端口先发 5 个 TTL=3 的包，等网关的打洞包（最多 3 秒），再把隧道切到新端口。
// 会话号不变，网关跟着新地址走。收到网关打洞包返回 true
bool ap_tunnel_repunch(APTunnel *tunnel);

// ---- 经隧道调网关接口（第 3b 步：不在家时查状态、唤醒）----
// console_ip 传 "0.0.0.0" 建只查询的会话（不占本机 9295-9297）。method：0 GET，1 POST。
// 阻塞直到收到回应或超时（期间每 0.3 秒重发，网关按请求号去重）；回应 JSON 写进 out（以 0 结尾），返回 HTTP 状态码，失败返回 -1
int ap_tunnel_api(APTunnel *tunnel, int method, const char *path, const char *body, char *out, size_t out_len, int timeout_ms);

// 停止转发、关掉本地监听；可以传 NULL
void ap_tunnel_stop(APTunnel *tunnel);

// 累计收发字节（画面方向 = down），状态条和测试用
void ap_tunnel_bytes(APTunnel *tunnel, uint64_t *up, uint64_t *down);

#ifdef __cplusplus
}
#endif

#endif
