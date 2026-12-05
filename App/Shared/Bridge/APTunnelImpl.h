// ACPlay 隧道客户端实现（只在一个 .c 里 include 一次：苹果 APBridge.c，安卓 chiaki-jni.c）。
// 和 Gateway/acplay_tunnel.py 一一对应：帧格式、HELLO 鉴权、最简可靠流（累计确认 + 超时重传）。
#include "APTunnel.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#ifdef __APPLE__
#include <CommonCrypto/CommonHMAC.h>
#include <Security/SecRandom.h>
static void apt_hmac(const uint8_t *key, size_t key_len, const uint8_t *msg, size_t len, uint8_t out[32])
{
	CCHmac(kCCHmacAlgSHA256, key, key_len, msg, len, out);
}
static void apt_random(uint8_t *buf, size_t len)
{
	if(SecRandomCopyBytes(kSecRandomDefault, len, buf) != errSecSuccess)
		arc4random_buf(buf, len);
}
#else
#include <openssl/hmac.h>
#include <openssl/rand.h>
static void apt_hmac(const uint8_t *key, size_t key_len, const uint8_t *msg, size_t len, uint8_t out[32])
{
	unsigned int n = 32;
	HMAC(EVP_sha256(), key, (int)key_len, msg, len, out, &n);
}
static void apt_random(uint8_t *buf, size_t len)
{
	RAND_bytes(buf, (int)len);
}
#endif

enum { APT_HELLO = 1, APT_HELLO_OK, APT_TCP_DATA, APT_TCP_ACK, APT_TCP_OPEN, APT_TCP_CLOSE, APT_UDP_DATA, APT_PING, APT_PONG, APT_ERROR, APT_PUNCH, APT_API_REQ, APT_API_RESP };

#define APT_HEAD 11              // "AT" + type + session(8)
#define APT_SEG 1100             // 和网关 SEGMENT 一致
#define APT_WIN 64               // 和网关 WINDOW 一致
#define APT_RWIN (APT_WIN * 4)   // 接收端缓存范围（网关同样是 WINDOW * 4）
#define APT_MAXCONN 8
#define APT_RTO_MIN 0.15
#define APT_RTO_MAX 2.0
#define APT_CONSOLE_TCP 9295
static const uint16_t apt_udp_ports[2] = { 9296, 9297 };

typedef struct
{
	bool used;
	uint16_t len;
	double sent, rto;
	uint8_t data[APT_SEG];
} APTSeg;

typedef struct
{
	bool have;
	uint16_t len;
	uint8_t data[APT_SEG];
} APTRecv;

typedef struct
{
	bool used;
	uint8_t cid;
	int fd;                  // chiaki 这一侧的 TCP 连接
	bool fd_eof;             // chiaki 关了写方向
	// 发：chiaki → 网关
	uint32_t next_seq;
	uint32_t acked;          // 网关累计确认到这里
	APTSeg segs[APT_WIN];    // 按 seq % APT_WIN 存未确认的段
	uint8_t *pend; size_t pend_len, pend_cap;
	bool fin_pending;
	// 收：网关 → chiaki
	uint32_t expected;
	APTRecv *rbuf;           // APT_RWIN 个
	uint8_t *out; size_t out_len, out_cap;
	bool out_fin;            // 网关说主机关了：写完就 shutdown
} APTConn;

struct APTunnel
{
	volatile int sock;               // 隧道 UDP（打洞也用它；断线重连时换成新端口）
	int pending_sock;                // 重连时新开的端口，打洞完成前不发正常包
	struct sockaddr_in gw;           // 网关地址（直连时是网关地址，打洞时是网关的公网地址）
	bool started;                    // 转发线程已起
	uint64_t session;
	int listen_fd;                   // 127.0.0.1:9295
	int udp_fd[2];                   // 127.0.0.1:9296 / 9297
	struct sockaddr_in udp_peer[2];  // chiaki 的 UDP 源地址
	bool udp_peer_known[2];
	APTConn conns[APT_MAXCONN];
	uint8_t next_cid;
	volatile bool stop;
	volatile double last_rx;         // 上次收到网关的包
	// 重新查 STUN（转发线程收到回应后填进来）
	uint8_t stun_tid[12];
	volatile bool stun_wait, stun_done;
	char stun_ip[64];
	volatile int stun_port;
	pthread_t thread;
	volatile uint64_t up, down;
	// 经隧道调接口：一次只有一个请求在飞（api_lock 串行），转发线程收到对应回应后填进来
	pthread_mutex_t api_lock;
	volatile uint16_t api_rid;
	volatile bool api_done;
	volatile int api_code;
	uint8_t api_buf[2048];
	volatile size_t api_len;
};

static double apt_now(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

static void apt_put_head(uint8_t *buf, uint8_t type, uint64_t session)
{
	buf[0] = 'A'; buf[1] = 'T'; buf[2] = type;
	for(int i = 0; i < 8; i++)
		buf[3 + i] = (uint8_t)(session >> (56 - 8 * i));
}

static uint64_t apt_get_session(const uint8_t *buf)
{
	uint64_t s = 0;
	for(int i = 0; i < 8; i++)
		s = (s << 8) | buf[3 + i];
	return s;
}

static void apt_send(APTunnel *t, uint8_t type, const uint8_t *body, size_t len)
{
	uint8_t buf[APT_HEAD + 8 + APT_SEG];
	if(len > sizeof(buf) - APT_HEAD)
		return;
	apt_put_head(buf, type, t->session);
	if(len)
		memcpy(buf + APT_HEAD, body, len);
	sendto(t->sock, buf, APT_HEAD + len, 0, (struct sockaddr *)&t->gw, sizeof(t->gw));
}

static void apt_put32(uint8_t *p, uint32_t v) { p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = v; }
static uint32_t apt_get32(const uint8_t *p) { return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3]; }

static void apt_buf_append(uint8_t **buf, size_t *len, size_t *cap, const uint8_t *data, size_t n)
{
	if(*len + n > *cap)
	{
		size_t c = *cap ? *cap : 4096;
		while(c < *len + n)
			c *= 2;
		uint8_t *b = realloc(*buf, c);
		if(!b)
			return;
		*buf = b;
		*cap = c;
	}
	memcpy(*buf + *len, data, n);
	*len += n;
}

static void apt_set_nonblock(int fd)
{
	int fl = fcntl(fd, F_GETFL, 0);
	fcntl(fd, F_SETFL, fl | O_NONBLOCK);
}

static bool apt_parse_stun(const uint8_t *buf, ssize_t n, const uint8_t *tid, char *ip, size_t ip_len, int *port)
{
	if(n < 20 || memcmp(buf + 8, tid, 12) != 0)
		return false;
	for(ssize_t i = 20; i + 4 <= n;)
	{
		uint16_t at = (buf[i] << 8) | buf[i + 1], ln = (buf[i + 2] << 8) | buf[i + 3];
		if((at == 0x20 || at == 0x01) && ln >= 8 && i + 4 + ln <= n && buf[i + 5] == 1)
		{
			uint16_t pt = (buf[i + 6] << 8) | buf[i + 7];
			uint8_t a[4];
			memcpy(a, buf + i + 8, 4);
			if(at == 0x20)
			{
				pt ^= 0x2112;
				a[0] ^= 0x21; a[1] ^= 0x12; a[2] ^= 0xa4; a[3] ^= 0x42;
			}
			snprintf(ip, ip_len, "%u.%u.%u.%u", a[0], a[1], a[2], a[3]);
			*port = pt;
			return true;
		}
		i += 4 + ln + ((4 - ln % 4) % 4);
	}
	return false;
}

// ---------- 可靠流：发 ----------
static void apt_send_seg(APTunnel *t, APTConn *c, uint32_t seq)
{
	APTSeg *s = &c->segs[seq % APT_WIN];
	uint8_t body[5 + APT_SEG];
	body[0] = c->cid;
	apt_put32(body + 1, seq);
	memcpy(body + 5, s->data, s->len);
	apt_send(t, APT_TCP_DATA, body, 5 + s->len);
	s->sent = apt_now();
}

static void apt_flush(APTunnel *t, APTConn *c)
{
	while(c->next_seq - c->acked < APT_WIN && (c->pend_len || c->fin_pending))
	{
		uint32_t seq = c->next_seq++;
		APTSeg *s = &c->segs[seq % APT_WIN];
		size_t n = c->pend_len < APT_SEG ? c->pend_len : APT_SEG;
		if(n)
		{
			memcpy(s->data, c->pend, n);
			memmove(c->pend, c->pend + n, c->pend_len - n);
			c->pend_len -= n;
		}
		else
			c->fin_pending = false;    // 空段 = FIN
		s->len = (uint16_t)n;
		s->used = true;
		s->rto = APT_RTO_MIN;
		apt_send_seg(t, c, seq);
	}
}

static void apt_on_ack(APTunnel *t, APTConn *c, uint32_t next)
{
	if(next > c->next_seq)
		return;
	while(c->acked < next)
	{
		c->segs[c->acked % APT_WIN].used = false;
		c->acked++;
	}
	apt_flush(t, c);
}

static void apt_retransmit(APTunnel *t, APTConn *c, double now)
{
	for(uint32_t seq = c->acked; seq < c->next_seq; seq++)
	{
		APTSeg *s = &c->segs[seq % APT_WIN];
		if(s->used && now - s->sent >= s->rto)
		{
			s->rto = s->rto * 2 > APT_RTO_MAX ? APT_RTO_MAX : s->rto * 2;
			apt_send_seg(t, c, seq);
		}
	}
}

// ---------- 可靠流：收 ----------
static void apt_write_out(APTConn *c)
{
	while(c->out_len)
	{
		ssize_t n = send(c->fd, c->out, c->out_len, 0);
		if(n <= 0)
			break;
		memmove(c->out, c->out + n, c->out_len - n);
		c->out_len -= n;
	}
	if(c->out_fin && !c->out_len)
	{
		shutdown(c->fd, SHUT_WR);
		c->out_fin = false;
	}
}

static void apt_on_data(APTunnel *t, APTConn *c, uint32_t seq, const uint8_t *data, size_t len)
{
	if(seq >= c->expected && seq < c->expected + APT_RWIN && len <= APT_SEG)
	{
		APTRecv *r = &c->rbuf[seq % APT_RWIN];
		if(!r->have)
		{
			r->have = true;
			r->len = (uint16_t)len;
			memcpy(r->data, data, len);
		}
	}
	while(c->rbuf[c->expected % APT_RWIN].have)
	{
		APTRecv *r = &c->rbuf[c->expected % APT_RWIN];
		if(r->len)
			apt_buf_append(&c->out, &c->out_len, &c->out_cap, r->data, r->len);
		else
			c->out_fin = true;
		r->have = false;
		c->expected++;
	}
	apt_write_out(c);
	uint8_t ack[5] = { c->cid };
	apt_put32(ack + 1, c->expected);
	apt_send(t, APT_TCP_ACK, ack, 5);
}

static APTConn *apt_conn(APTunnel *t, uint8_t cid)
{
	for(int i = 0; i < APT_MAXCONN; i++)
		if(t->conns[i].used && t->conns[i].cid == cid)
			return &t->conns[i];
	return NULL;
}

static void apt_conn_free(APTConn *c)
{
	if(c->fd >= 0)
		close(c->fd);
	free(c->pend);
	free(c->out);
	free(c->rbuf);
	memset(c, 0, sizeof(*c));
	c->fd = -1;
}

// 新的 chiaki 连接：占一个空位（满了就回收已经两边都关掉的）
static void apt_accept(APTunnel *t)
{
	int fd = accept(t->listen_fd, NULL, NULL);
	if(fd < 0)
		return;
	APTConn *slot = NULL;
	for(int i = 0; i < APT_MAXCONN && !slot; i++)
		if(!t->conns[i].used)
			slot = &t->conns[i];
	for(int i = 0; i < APT_MAXCONN && !slot; i++)
	{
		APTConn *c = &t->conns[i];
		if(c->fd_eof && c->acked == c->next_seq && !c->pend_len)
		{
			apt_conn_free(c);
			slot = c;
		}
	}
	if(!slot)
	{
		close(fd);
		return;
	}
	memset(slot, 0, sizeof(*slot));
	slot->rbuf = calloc(APT_RWIN, sizeof(APTRecv));
	if(!slot->rbuf)
	{
		close(fd);
		slot->fd = -1;
		return;
	}
	apt_set_nonblock(fd);
	int one = 1;
	setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
	setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
	slot->used = true;
	slot->fd = fd;
	slot->cid = t->next_cid++;
	apt_send(t, APT_TCP_OPEN, &slot->cid, 1);
}

static void apt_on_tunnel(APTunnel *t)
{
	uint8_t buf[2048];
	for(;;)
	{
		ssize_t n = recv(t->sock, buf, sizeof(buf), 0);
		if(n < 0)
			return;
		if(t->stun_wait && n >= 20 && buf[0] < 2 && memcmp(buf + 8, t->stun_tid, 12) == 0)
		{
			int port = 0;
			if(apt_parse_stun(buf, n, t->stun_tid, t->stun_ip, sizeof(t->stun_ip), &port))
			{
				t->stun_port = port;
				t->stun_done = true;
			}
			continue;
		}
		if(n < APT_HEAD || buf[0] != 'A' || buf[1] != 'T' || apt_get_session(buf) != t->session)
			continue;
		t->last_rx = apt_now();
		const uint8_t *body = buf + APT_HEAD;
		size_t len = n - APT_HEAD;
		switch(buf[2])
		{
			case APT_UDP_DATA:
			{
				if(len < 2)
					break;
				uint16_t port = (body[0] << 8) | body[1];
				for(int i = 0; i < 2; i++)
					if(port == apt_udp_ports[i] && t->udp_peer_known[i])
					{
						sendto(t->udp_fd[i], body + 2, len - 2, 0, (struct sockaddr *)&t->udp_peer[i], sizeof(t->udp_peer[i]));
						t->down += len - 2;
					}
				break;
			}
			case APT_API_RESP:
			{
				if(len >= 4 && !t->api_done && ((body[0] << 8) | body[1]) == t->api_rid)
				{
					size_t n = len - 4 < sizeof(t->api_buf) ? len - 4 : sizeof(t->api_buf);
					memcpy(t->api_buf, body + 4, n);
					t->api_len = n;
					t->api_code = (body[2] << 8) | body[3];
					t->api_done = true;
				}
				break;
			}
			case APT_TCP_DATA:
			{
				if(len < 5)
					break;
				APTConn *c = apt_conn(t, body[0]);
				if(c)
					apt_on_data(t, c, apt_get32(body + 1), body + 5, len - 5);
				break;
			}
			case APT_TCP_ACK:
			{
				if(len != 5)
					break;
				APTConn *c = apt_conn(t, body[0]);
				if(c)
					apt_on_ack(t, c, apt_get32(body + 1));
				break;
			}
			case APT_TCP_CLOSE:
			{
				APTConn *c = len == 1 ? apt_conn(t, body[0]) : NULL;
				if(c)
					apt_conn_free(c);
				break;
			}
			default:
				break;
		}
	}
}

static void apt_on_chiaki_udp(APTunnel *t, int i)
{
	uint8_t buf[2 + 2048];
	for(;;)
	{
		struct sockaddr_in from;
		socklen_t fl = sizeof(from);
		ssize_t n = recvfrom(t->udp_fd[i], buf + 2, sizeof(buf) - 2, 0, (struct sockaddr *)&from, &fl);
		if(n <= 0)
			return;
		t->udp_peer[i] = from;
		t->udp_peer_known[i] = true;
		buf[0] = apt_udp_ports[i] >> 8;
		buf[1] = apt_udp_ports[i] & 0xff;
		apt_send(t, APT_UDP_DATA, buf, n + 2);
		t->up += n;
	}
}

static void apt_on_chiaki_tcp(APTunnel *t, APTConn *c)
{
	uint8_t buf[16384];
	for(;;)
	{
		ssize_t n = recv(c->fd, buf, sizeof(buf), 0);
		if(n > 0)
		{
			apt_buf_append(&c->pend, &c->pend_len, &c->pend_cap, buf, n);
			continue;
		}
		if(n == 0)
		{
			c->fd_eof = true;
			c->fin_pending = true;
		}
		break;
	}
	apt_flush(t, c);
}

static void *apt_thread(void *arg)
{
	APTunnel *t = arg;
	double last_ping = apt_now();
	while(!t->stop)
	{
		struct pollfd p[4 + APT_MAXCONN];
		APTConn *pc[4 + APT_MAXCONN];
		int np = 0;
		p[np] = (struct pollfd){ .fd = t->sock, .events = POLLIN }; pc[np++] = NULL;
		p[np] = (struct pollfd){ .fd = t->listen_fd, .events = POLLIN }; pc[np++] = NULL;
		p[np] = (struct pollfd){ .fd = t->udp_fd[0], .events = POLLIN }; pc[np++] = NULL;
		p[np] = (struct pollfd){ .fd = t->udp_fd[1], .events = POLLIN }; pc[np++] = NULL;
		for(int i = 0; i < APT_MAXCONN; i++)
		{
			APTConn *c = &t->conns[i];
			if(!c->used || c->fd < 0)
				continue;
			short ev = c->fd_eof ? 0 : POLLIN;
			if(c->out_len)
				ev |= POLLOUT;
			if(!ev)
				continue;
			p[np] = (struct pollfd){ .fd = c->fd, .events = ev };
			pc[np++] = c;
		}
		poll(p, np, 20);
		if(p[0].revents & POLLIN)
			apt_on_tunnel(t);
		if(p[1].revents & POLLIN)
			apt_accept(t);
		if(p[2].revents & POLLIN)
			apt_on_chiaki_udp(t, 0);
		if(p[3].revents & POLLIN)
			apt_on_chiaki_udp(t, 1);
		for(int i = 4; i < np; i++)
		{
			APTConn *c = pc[i];
			if(!c->used)
				continue;
			if(p[i].revents & POLLOUT)
				apt_write_out(c);
			if(p[i].revents & (POLLIN | POLLHUP | POLLERR))
				apt_on_chiaki_tcp(t, c);
		}
		double now = apt_now();
		for(int i = 0; i < APT_MAXCONN; i++)
			if(t->conns[i].used)
				apt_retransmit(t, &t->conns[i], now);
		if(now - last_ping >= 5)
		{
			last_ping = now;
			apt_send(t, APT_PING, NULL, 0);
		}
	}
	return NULL;
}

static int apt_bind_local(int type, uint16_t port)
{
	int fd = socket(AF_INET, type, 0);
	if(fd < 0)
		return -1;
	int one = 1;
	setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
	struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons(port) };
#ifdef __APPLE__
	a.sin_len = sizeof(a);
#endif
	a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	if(bind(fd, (struct sockaddr *)&a, sizeof(a)) < 0 || (type == SOCK_STREAM && listen(fd, 8) < 0))
	{
		close(fd);
		return -1;
	}
	apt_set_nonblock(fd);
	return fd;
}

// ---------- STUN：查隧道 socket 的公网映射（国内公共 STUN，第 7.2 节）----------
static const char *apt_stun_servers[][2] = {
	{ "stun.miwifi.com", "3478" }, { "stun.chat.bilibili.com", "3478" }, { "stun.hitv.com", "3478" }, { "stun.douyucdn.cn", "18000" },
};

static bool apt_stun(int sock, char *ip, size_t ip_len, int *port)
{
	for(size_t s = 0; s < sizeof(apt_stun_servers) / sizeof(apt_stun_servers[0]); s++)
	{
		struct addrinfo hints = { .ai_family = AF_INET, .ai_socktype = SOCK_DGRAM }, *res = NULL;
		if(getaddrinfo(apt_stun_servers[s][0], apt_stun_servers[s][1], &hints, &res) != 0 || !res)
			continue;
		uint8_t req[20] = { 0x00, 0x01, 0x00, 0x00, 0x21, 0x12, 0xa4, 0x42 };
		apt_random(req + 8, 12);
		for(int attempt = 0; attempt < 2; attempt++)
		{
			sendto(sock, req, sizeof(req), 0, res->ai_addr, res->ai_addrlen);
			struct pollfd p = { .fd = sock, .events = POLLIN };
			while(poll(&p, 1, 600) > 0)
			{
				uint8_t buf[512];
				ssize_t n = recv(sock, buf, sizeof(buf), 0);
				if(apt_parse_stun(buf, n, req + 8, ip, ip_len, port))
				{
					freeaddrinfo(res);
					return true;
				}
			}
		}
		freeaddrinfo(res);
	}
	return false;
}

static APTunnel *apt_alloc(void)
{
	APTunnel *t = calloc(1, sizeof(*t));
	if(!t)
		return NULL;
	t->sock = t->listen_fd = t->udp_fd[0] = t->udp_fd[1] = t->pending_sock = -1;
	for(int i = 0; i < APT_MAXCONN; i++)
		t->conns[i].fd = -1;
	t->sock = socket(AF_INET, SOCK_DGRAM, 0);
	if(t->sock < 0)
	{
		free(t);
		return NULL;
	}
	int bufsize = 4 * 1024 * 1024;
	setsockopt(t->sock, SOL_SOCKET, SO_RCVBUF, &bufsize, sizeof(bufsize));
	pthread_mutex_init(&t->api_lock, NULL);
	return t;
}

APTunnel *ap_tunnel_open(char *public_ip, size_t ip_len, int *public_port, char *err, size_t err_len)
{
	APTunnel *t = apt_alloc();
	if(!t)
	{
		if(err) snprintf(err, err_len, "socket failed");
		return NULL;
	}
	if(!apt_stun(t->sock, public_ip, ip_len, public_port))
	{
		if(err) snprintf(err, err_len, "stun failed");
		ap_tunnel_stop(t);
		return NULL;
	}
	return t;
}

bool ap_tunnel_connect(APTunnel *t, const char *gateway_host, int gateway_port, bool punch,
                       const char *token, const char *console_ip, char *err, size_t err_len)
{
#define APT_FAIL(...) do { if(err) snprintf(err, err_len, __VA_ARGS__); return false; } while(0)
	struct in_addr console;
	if(inet_pton(AF_INET, console_ip, &console) != 1)
		APT_FAIL("bad console address");
	struct addrinfo hints = { .ai_family = AF_INET, .ai_socktype = SOCK_DGRAM }, *res = NULL;
	char port[8];
	snprintf(port, sizeof(port), "%d", gateway_port);
	if(getaddrinfo(gateway_host, port, &hints, &res) != 0 || !res)
		APT_FAIL("resolve gateway failed");
	memcpy(&t->gw, res->ai_addr, sizeof(t->gw));
	freeaddrinfo(res);

	if(punch)
	{
		// 先发低 TTL：只打开自己这边路由器的映射，不在对方路由器留下冲突记录（第 7.3 节）
		uint8_t pkt[APT_HEAD];
		apt_put_head(pkt, APT_PUNCH, 0);
		int low = 3, normal = 64;
		setsockopt(t->sock, IPPROTO_IP, IP_TTL, &low, sizeof(low));
		for(int i = 0; i < 5; i++)
		{
			sendto(t->sock, pkt, sizeof(pkt), 0, (struct sockaddr *)&t->gw, sizeof(t->gw));
			usleep(200 * 1000);
		}
		setsockopt(t->sock, IPPROTO_IP, IP_TTL, &normal, sizeof(normal));
		// 等网关的打洞包到了再发 HELLO（最多 3 秒）。11-17 实测：手机在家里 Wi-Fi（家宽 ↔ 店宽）时 HELLO 先到店里路由器，
		// 路由器把网关的映射换端口，5 次全失败；5G 时没这个问题。断线重连（ap_tunnel_repunch）同理
		// 只等 1 秒：5G 下手机的低 TTL 包到不了运营商 NAT，网关的打洞包要等 HELLO 发出去才进得来，
		// 等满 3 秒每次白耗 3 秒（11-17 实测会话建好要 4.5 秒）；家宽下网关打洞包约 1 秒内到
		double wait_until = apt_now() + 1;
		while(apt_now() < wait_until)
		{
			struct pollfd p = { .fd = t->sock, .events = POLLIN };
			if(poll(&p, 1, 100) <= 0)
				continue;
			uint8_t buf[64];
			ssize_t n = recv(t->sock, buf, sizeof(buf), 0);
			if(n >= APT_HEAD && buf[0] == 'A' && buf[1] == 'T' && buf[2] == APT_PUNCH)
				break;
		}
	}

	// HELLO：主机 IP | 时间戳 | 随机数 | HMAC(口令, "AT" 1 前面这些)
	uint8_t hello[APT_HEAD + 4 + 4 + 16 + 32];
	apt_put_head(hello, APT_HELLO, 0);
	uint8_t *b = hello + APT_HEAD;
	memcpy(b, &console.s_addr, 4);
	apt_put32(b + 4, (uint32_t)time(NULL));
	uint8_t nonce[16];
	apt_random(nonce, sizeof(nonce));
	memcpy(b + 8, nonce, 16);
	uint8_t signed_msg[3 + 24];
	signed_msg[0] = 'A'; signed_msg[1] = 'T'; signed_msg[2] = APT_HELLO;
	memcpy(signed_msg + 3, b, 24);
	apt_hmac((const uint8_t *)token, strlen(token), signed_msg, sizeof(signed_msg), b + 24);

	// 不核对回包来源：经 Tailscale 时网关从它的 Tailscale 地址回包（11-16 实测），靠随机数对上请求
	bool ok = false;
	double deadline = apt_now() + 6;
	while(!ok && apt_now() < deadline)
	{
		sendto(t->sock, hello, sizeof(hello), 0, (struct sockaddr *)&t->gw, sizeof(t->gw));
		double next = apt_now() + 0.3;
		while(!ok)
		{
			int left = (int)((next - apt_now()) * 1000);
			if(left <= 0)
				break;
			struct pollfd p = { .fd = t->sock, .events = POLLIN };
			if(poll(&p, 1, left) <= 0)
				break;
			uint8_t reply[64];
			ssize_t n = recv(t->sock, reply, sizeof(reply), 0);
			if(n < APT_HEAD || reply[0] != 'A' || reply[1] != 'T')
				continue;
			if(reply[2] == APT_ERROR && n > APT_HEAD && reply[APT_HEAD] != 2)
				APT_FAIL("gateway refused (%d)", reply[APT_HEAD]);
			if(reply[2] == APT_HELLO_OK && n == APT_HEAD + 16 && memcmp(reply + APT_HEAD, nonce, 16) == 0)
			{
				t->session = apt_get_session(reply);
				ok = true;
			}
		}
	}
	if(!ok)
		APT_FAIL("no reply from gateway");
	apt_set_nonblock(t->sock);

	if(console.s_addr != 0)   // 0.0.0.0 = 只查询的会话，不占本机串流端口（poll 会跳过 -1）
	{
		t->listen_fd = apt_bind_local(SOCK_STREAM, APT_CONSOLE_TCP);
		t->udp_fd[0] = apt_bind_local(SOCK_DGRAM, apt_udp_ports[0]);
		t->udp_fd[1] = apt_bind_local(SOCK_DGRAM, apt_udp_ports[1]);
		if(t->listen_fd < 0 || t->udp_fd[0] < 0 || t->udp_fd[1] < 0)
			APT_FAIL("local ports busy");
	}
	if(pthread_create(&t->thread, NULL, apt_thread, t) != 0)
		APT_FAIL("thread failed");
	t->started = true;
	t->last_rx = apt_now();
	return true;
#undef APT_FAIL
}

APTunnel *ap_tunnel_start(const char *gateway_host, int gateway_port, const char *token, const char *console_ip,
                          char *err, size_t err_len)
{
	APTunnel *t = apt_alloc();
	if(!t)
	{
		if(err) snprintf(err, err_len, "socket failed");
		return NULL;
	}
	if(!ap_tunnel_connect(t, gateway_host, gateway_port, false, token, console_ip, err, err_len))
	{
		ap_tunnel_stop(t);
		return NULL;
	}
	return t;
}

void ap_tunnel_stop(APTunnel *t)
{
	if(!t)
		return;
	t->stop = true;
	if(t->started)
		pthread_join(t->thread, NULL);
	for(int i = 0; i < APT_MAXCONN; i++)
		if(t->conns[i].used)
			apt_conn_free(&t->conns[i]);
	if(t->sock >= 0) close(t->sock);
	if(t->pending_sock >= 0) close(t->pending_sock);
	if(t->listen_fd >= 0) close(t->listen_fd);
	if(t->udp_fd[0] >= 0) close(t->udp_fd[0]);
	if(t->udp_fd[1] >= 0) close(t->udp_fd[1]);
	pthread_mutex_destroy(&t->api_lock);
	free(t);
}

void ap_tunnel_bytes(APTunnel *t, uint64_t *up, uint64_t *down)
{
	if(up) *up = t ? t->up : 0;
	if(down) *down = t ? t->down : 0;
}

int ap_tunnel_idle_ms(APTunnel *t)
{
	return t ? (int)((apt_now() - t->last_rx) * 1000) : 0;
}

bool ap_tunnel_restun(APTunnel *t, char *ip, size_t ip_len, int *port)
{
	// 换一个全新端口重新查公网地址。11-16 实测：切到家里 Wi-Fi 后旧端口照常发正常包，先于网关的打洞包到达店里路由器，
	// 路由器记下"对方先发"的连接，网关再往外发就被换了端口（9311 → 12608），两边错开。新端口在网关打洞前只发低 TTL 包
	if(!t || !t->started)
		return false;
	if(t->pending_sock >= 0)
		close(t->pending_sock);
	t->pending_sock = socket(AF_INET, SOCK_DGRAM, 0);
	if(t->pending_sock < 0)
		return false;
	int bufsize = 4 * 1024 * 1024;
	setsockopt(t->pending_sock, SOL_SOCKET, SO_RCVBUF, &bufsize, sizeof(bufsize));
	if(apt_stun(t->pending_sock, ip, ip_len, port))
		return true;
	close(t->pending_sock);
	t->pending_sock = -1;
	return false;
}

bool ap_tunnel_repunch(APTunnel *t)
{
	if(!t || t->pending_sock < 0)
		return false;
	int ns = t->pending_sock;
	uint8_t pkt[APT_HEAD];
	apt_put_head(pkt, APT_PUNCH, 0);
	int low = 3, normal = 64;
	setsockopt(ns, IPPROTO_IP, IP_TTL, &low, sizeof(low));
	for(int i = 0; i < 5; i++)
	{
		sendto(ns, pkt, sizeof(pkt), 0, (struct sockaddr *)&t->gw, sizeof(t->gw));
		usleep(200 * 1000);
	}
	setsockopt(ns, IPPROTO_IP, IP_TTL, &normal, sizeof(normal));
	// 等网关的打洞包到达（说明网关那边的映射已经打开），最多 3 秒；然后整条隧道切到新端口
	bool got = false;
	double deadline = apt_now() + 1.2;
	while(!got && apt_now() < deadline)
	{
		struct pollfd p = { .fd = ns, .events = POLLIN };
		if(poll(&p, 1, 100) <= 0)
			continue;
		uint8_t buf[64];
		ssize_t n = recv(ns, buf, sizeof(buf), 0);
		if(n >= APT_HEAD && buf[0] == 'A' && buf[1] == 'T' && buf[2] == APT_PUNCH)
			got = true;
	}
	apt_set_nonblock(ns);
	int old = t->sock;
	t->pending_sock = -1;
	t->sock = ns;                       // 转发线程下一轮 poll 起用新端口；会话号不变，网关跟着新地址走
	apt_send(t, APT_PING, NULL, 0);
	usleep(100 * 1000);
	close(old);
	return got;
}

int ap_tunnel_api(APTunnel *t, int method, const char *path, const char *body, char *out, size_t out_len, int timeout_ms)
{
	if(!t || !t->started || !path)
		return -1;
	size_t plen = strlen(path), blen = body ? strlen(body) : 0;
	if(plen > 200 || blen > 900)
		return -1;
	pthread_mutex_lock(&t->api_lock);
	uint16_t rid = (uint16_t)(t->api_rid + 1);
	uint8_t req[4 + 200 + 900];
	req[0] = rid >> 8; req[1] = rid & 0xff; req[2] = (uint8_t)method; req[3] = (uint8_t)plen;
	memcpy(req + 4, path, plen);
	if(blen)
		memcpy(req + 4 + plen, body, blen);
	t->api_done = false;
	t->api_rid = rid;
	double deadline = apt_now() + timeout_ms / 1000.0, next = 0;
	while(!t->api_done && apt_now() < deadline)
	{
		if(apt_now() >= next)
		{
			apt_send(t, APT_API_REQ, req, 4 + plen + blen);
			next = apt_now() + 0.3;
		}
		usleep(10 * 1000);
	}
	int code = -1;
	if(t->api_done)
	{
		size_t n = t->api_len < out_len - 1 ? t->api_len : out_len - 1;
		memcpy(out, t->api_buf, n);
		out[n] = 0;
		code = t->api_code;
	}
	pthread_mutex_unlock(&t->api_lock);
	return code;
}
