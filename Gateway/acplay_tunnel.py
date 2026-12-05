"""ACPlay 隧道：手机 App 把 chiaki 的 TCP 9295 和 UDP 9296/9297 装进一条 UDP 通道，网关拆开转给局域网里的主机。

设计见 docs/REMOTE_CONNECT_RESEARCH.md 第 11 节。只用标准库；单线程 selectors 循环。

帧（网络字节序）：magic "AT" | type(1) | session(8) | 其余按 type
  HELLO     1  session=0 | 主机 IPv4(4) | 时间戳秒(4) | 随机数(16) | HMAC-SHA256(口令, 前面全部)(32)
  HELLO_OK  2  session    | 随机数(16)（回显，客户端据此对上请求）
  TCP_OPEN  5  session | conn(1)                      → 网关连 主机:9295
  TCP_DATA  3  session | conn(1) | seq(4) | 数据      数据为空 = 对端关闭（按序送达）
  TCP_ACK   4  session | conn(1) | next(4)            累计确认：next 之前都收到了
  TCP_CLOSE 6  session | conn(1)                      立即拆掉（出错时）
  UDP_DATA  7  session | 主机端口(2) | 数据            9296 / 9297 原样转发
  PING 8 / PONG 9  session
  ERROR    10  session | 原因码(1)                     1 鉴权失败  2 会话不存在  3 主机地址不允许
  PUNCH    11  session=0                               打洞包（网关 → 手机），手机收到可忽略
  API_REQ  12  session | 请求号(2) | 方法(1) 0 GET 1 POST | 路径长(1) | 路径 | 请求体    走隧道调网关接口（查状态、唤醒）
  API_RESP 13  session | 请求号(2) | 状态码(2) | JSON
  HELLO 里主机 IP 为 0.0.0.0 = 只查询的会话：不开主机端口，只收 API_REQ / PING

打洞（第 2 步）：同一个 socket 定期查 STUN 得到公网地址；acplay_rendezvous 经 MQTT 收到手机的 OFFER 后
调 request_punch，这里先发 5 个 TTL=3 的包再普通发 3 秒（第 7.3 节：家宽 ↔ 家宽必须先低 TTL）。
"""

import hashlib
import hmac
import ipaddress
import json
import os
import queue
import secrets
import selectors
import socket
import struct
import threading
import time

MAGIC = b"AT"
HELLO, HELLO_OK, TCP_DATA, TCP_ACK, TCP_OPEN, TCP_CLOSE, UDP_DATA, PING, PONG, ERROR, PUNCH, API_REQ, API_RESP = range(1, 14)
HEAD = struct.Struct("!2sBQ")          # magic, type, session
CONSOLE_TCP = 9295
CONSOLE_UDP = (9296, 9297)
SEGMENT = 1100                         # 一个 TCP_DATA 带的最大数据，留足 IP/UDP/隧道头不分片
WINDOW = 64                            # 未确认的段最多这么多
RTO_MIN, RTO_MAX = 0.15, 2.0
SESSION_IDLE = 60.0                    # 这么久没收到客户端的包就清理
CLOCK_SKEW = 60                        # HELLO 时间戳允许的偏差（秒）


def log(msg):
    print(f"[tunnel] {msg}", flush=True)


class ReliableSender:
    """把一个 TCP 连接读到的数据按段编号发出去，超时重传，直到收到累计确认"""

    def __init__(self, send):
        self.send = send                # send(seq, data)
        self.next_seq = 0
        self.unacked = {}               # seq -> [data, last_sent, rto]
        self.pending = bytearray()      # 窗口满时先攒着
        self.fin_pending = False

    def write(self, data):
        self.pending += data
        self.flush()

    def finish(self):
        self.fin_pending = True
        self.flush()

    def flush(self):
        now = time.monotonic()
        while len(self.unacked) < WINDOW and (self.pending or self.fin_pending):
            if self.pending:
                chunk = bytes(self.pending[:SEGMENT])
                del self.pending[:SEGMENT]
            else:
                chunk = b""
                self.fin_pending = False
            seq = self.next_seq
            self.next_seq += 1
            self.unacked[seq] = [chunk, now, RTO_MIN]
            self.send(seq, chunk)

    def ack(self, next_expected):
        for seq in [s for s in self.unacked if s < next_expected]:
            del self.unacked[seq]
        self.flush()

    def tick(self):
        now = time.monotonic()
        for seq, item in self.unacked.items():
            if now - item[1] >= item[2]:
                item[1] = now
                item[2] = min(item[2] * 2, RTO_MAX)
                self.send(seq, item[0])

    @property
    def idle(self):
        return not self.unacked and not self.pending and not self.fin_pending


class ReliableReceiver:
    """按序号收段，乱序先存着，按顺序交出去；返回要回给对方的累计确认号"""

    def __init__(self, deliver):
        self.deliver = deliver          # deliver(data)，空 data 表示对方关闭
        self.expected = 0
        self.buffer = {}

    def receive(self, seq, data):
        if seq >= self.expected and seq < self.expected + WINDOW * 4:
            self.buffer[seq] = data
        while self.expected in self.buffer:
            chunk = self.buffer.pop(self.expected)
            self.expected += 1
            self.deliver(chunk)
        return self.expected


class Tunnel:
    def __init__(self, token: str, port: int, api=None):
        self.api = api                  # api(method, path, body) -> (状态码, dict)，见 acplay_gateway.api
        self.key = token.encode()
        self.sel = selectors.DefaultSelector()
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("0.0.0.0", port))
        self.sock.setblocking(False)
        self.sel.register(self.sock, selectors.EVENT_READ, ("tunnel", None))
        self.sessions = {}              # session id -> Session
        self.nonces = {}                # 最近的 HELLO 随机数 -> (session id, 时间)
        # 打洞
        self.public = None              # STUN 查到的公网 (ip, port)
        self.stun_ips = []
        self.stun_tid = None
        self.next_stun = 0.0
        self.punch_q = queue.Queue()
        self.stun_event = threading.Event()
        self.punches = []
        threading.Thread(target=self._resolve_stuns, daemon=True).start()
        log(f"listening udp {port}")

    def _resolve_stuns(self):
        from acplay_rendezvous import STUN_SERVERS
        while True:
            ips = []
            for host, port in STUN_SERVERS:
                try:
                    ips.append((socket.gethostbyname(host), port))
                except OSError:
                    pass
            if ips:
                self.stun_ips = ips
            time.sleep(600 if ips else 10)

    def refresh_public(self, timeout=0.8):
        """MQTT 线程调用：当场再查一次 STUN 再回 ANSWER。11-16 实测：对方先发的包会让店里路由器把 9311 的映射换成
        别的端口（12608），只靠 60 秒一次的刷新会把旧端口回给手机"""
        self.stun_event.clear()
        self.next_stun = 0.0
        self.stun_event.wait(timeout)
        return self.public

    def request_punch(self, peer):
        """MQTT 线程调用：往手机的公网地址打洞"""
        self.punch_q.put(peer)

    def _stun_tick(self, now):
        if now < self.next_stun or not self.stun_ips:
            return
        from acplay_rendezvous import stun_request
        self.stun_tid = secrets.token_bytes(12)
        for addr in self.stun_ips[:2]:
            try:
                self.sock.sendto(stun_request(self.stun_tid), addr)
            except OSError:
                pass
        self.next_stun = now + (60 if self.public else 3)

    def _punch_tick(self, now):
        while not self.punch_q.empty():
            self.punches.append({"peer": self.punch_q.get(), "low": 5, "next": now, "until": None})
        packet = HEAD.pack(MAGIC, PUNCH, 0)
        for p in list(self.punches):
            if now < p["next"]:
                continue
            try:
                if p["low"] > 0:
                    self.sock.setsockopt(socket.IPPROTO_IP, socket.IP_TTL, 3)
                    try:
                        self.sock.sendto(packet, p["peer"])
                    finally:
                        self.sock.setsockopt(socket.IPPROTO_IP, socket.IP_TTL, 64)
                    p["low"] -= 1
                    p["next"] = now + 0.2
                    if p["low"] == 0:
                        p["until"] = now + 3.2
                else:
                    self.sock.sendto(packet, p["peer"])
                    p["next"] = now + 0.1
                    if now >= p["until"]:
                        self.punches.remove(p)
            except OSError:
                self.punches.remove(p)

    # ---------- 发 ----------
    def send(self, session, ptype, payload=b""):
        try:
            self.sock.sendto(HEAD.pack(MAGIC, ptype, session.sid) + payload, session.client)
        except OSError:
            pass

    def send_raw(self, addr, ptype, sid, payload=b""):
        try:
            self.sock.sendto(HEAD.pack(MAGIC, ptype, sid) + payload, addr)
        except OSError:
            pass

    # ---------- 收 ----------
    def on_tunnel(self):
        while True:
            try:
                data, addr = self.sock.recvfrom(2048)
            except BlockingIOError:
                return
            except OSError:
                return
            if self.stun_tid and data[:1] in (b"\x01",) and len(data) >= 20:
                from acplay_rendezvous import parse_stun
                found = parse_stun(data, self.stun_tid)
                if found:
                    if found != self.public:
                        log(f"public address {found[0]}:{found[1]}")
                    self.public = found
                    self.stun_event.set()
                    continue
            if len(data) < HEAD.size:
                continue
            magic, ptype, sid = HEAD.unpack_from(data)
            if magic != MAGIC:
                continue
            body = data[HEAD.size:]
            if ptype == HELLO:
                self.on_hello(addr, body)
                continue
            if ptype == PUNCH:          # 手机的打洞包，只为在它那边开出映射
                continue
            session = self.sessions.get(sid)
            if session is None:
                self.send_raw(addr, ERROR, sid, bytes([2]))
                continue
            session.client = addr       # 手机换网络 / NAT 换端口后跟着走
            session.last_seen = time.monotonic()
            session.on_packet(ptype, body)

    def on_hello(self, addr, body):
        if len(body) != 4 + 4 + 16 + 32:
            return
        signed, mac = body[:-32], body[-32:]
        if not hmac.compare_digest(mac, hmac.new(self.key, MAGIC + bytes([HELLO]) + signed, hashlib.sha256).digest()):
            self.send_raw(addr, ERROR, 0, bytes([1]))
            log(f"hello: bad mac from {addr[0]}")
            return
        console = socket.inet_ntoa(body[:4])
        ts = struct.unpack("!I", body[4:8])[0]
        nonce = body[8:24]
        if abs(time.time() - ts) > CLOCK_SKEW:
            self.send_raw(addr, ERROR, 0, bytes([1]))
            log("hello: clock skew")
            return
        ip = ipaddress.ip_address(console)
        api_only = console == "0.0.0.0"
        if not api_only and (not ip.is_private or ip in ipaddress.ip_network("100.64.0.0/10") or ip.is_loopback):
            self.send_raw(addr, ERROR, 0, bytes([3]))
            return
        known = self.nonces.get(nonce)
        if known and known[0] in self.sessions:   # HELLO 重发：回同一个会话
            session = self.sessions[known[0]]
        else:
            # 同一台主机来了新会话：马上关掉旧的。主机同时只认一路串流；旧会话要等 60 秒才超时，期间它和主机的
            # 控制连接还开着，主机会拒绝新会话（11-16 实测：5G 切 Wi-Fi 后 App 整体重连，新会话主机一个包都不回）
            for old_sid, old in list(self.sessions.items()):
                if old.console == console and not api_only:
                    log(f"session {old_sid:x} replaced by new session to {console}; udp {old.stats}")
                    old.close()
                    del self.sessions[old_sid]
            sid = secrets.randbits(63) or 1
            session = Session(self, sid, addr, console)
            self.sessions[sid] = session
            self.nonces[nonce] = (sid, time.monotonic())
            log(f"session {sid:x} -> {console} from {addr[0]}:{addr[1]}")
        session.client = addr
        session.last_seen = time.monotonic()
        self.send(session, HELLO_OK, nonce)

    def run(self):
        last_tick = 0.0
        while True:
            for key, mask in self.sel.select(timeout=0.05):
                kind, obj = key.data
                if kind == "tunnel":
                    self.on_tunnel()
                elif kind == "udp":
                    obj[0].on_console_udp(obj[1])
                elif kind == "tcp":
                    obj[0].on_console_tcp(obj[1], mask)
            now = time.monotonic()
            self._stun_tick(now)
            self._punch_tick(now)
            if now - last_tick >= 0.05:
                last_tick = now
                for sid, session in list(self.sessions.items()):
                    if now - session.last_seen > SESSION_IDLE:
                        log(f"session {sid:x} idle, closed; udp {session.stats} client {session.client[0]}:{session.client[1]}")
                        session.close()
                        del self.sessions[sid]
                    else:
                        session.tick()
                for nonce, (sid, t) in list(self.nonces.items()):
                    if now - t > CLOCK_SKEW * 2:
                        del self.nonces[nonce]


class Conn:
    """一条被隧道承载的 TCP 连接（网关 ↔ 主机:9295）"""

    def __init__(self, session, cid):
        self.session, self.cid = session, cid
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setblocking(False)
        self.connected = False
        self.outbuf = bytearray()       # 从手机来、还没写进主机的数据
        self.closing = False            # 手机那边关了，写完就关
        self.sock_closed = False
        self.sender = ReliableSender(lambda seq, data: session.tunnel.send(
            session, TCP_DATA, struct.pack("!BI", cid, seq) + data))
        self.receiver = ReliableReceiver(self.from_client)
        try:
            self.sock.connect((session.console, CONSOLE_TCP))
        except BlockingIOError:
            pass
        session.tunnel.sel.register(self.sock, selectors.EVENT_READ | selectors.EVENT_WRITE, ("tcp", (session, cid)))

    def from_client(self, data):
        if self.sock_closed:
            return
        if data:
            self.outbuf += data
        else:
            self.closing = True
        if self.connected:
            self.write_out()
        self.update_events()

    def write_out(self):
        if self.outbuf:
            try:
                n = self.sock.send(self.outbuf)
                del self.outbuf[:n]
            except BlockingIOError:
                pass
            except OSError:
                self.abort()
                return
        # 手机那边关了：马上把 FIN 发给主机。11-16 实测：开局请求结束后网关这条不关，
        # 主机会一直等，紧接着的控制连接被晾 5 秒，chiaki 超时重试才进得去
        if self.closing and not self.outbuf:
            try:
                self.sock.shutdown(socket.SHUT_WR)
            except OSError:
                pass
            self.closing = False

    def update_events(self):
        events = selectors.EVENT_READ
        if not self.connected or self.outbuf or self.closing:
            events |= selectors.EVENT_WRITE
        try:
            self.session.tunnel.sel.modify(self.sock, events, ("tcp", (self.session, self.cid)))
        except (KeyError, ValueError):
            pass

    def on_event(self, mask):
        if mask & selectors.EVENT_WRITE:
            if not self.connected:
                err = self.sock.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR)
                if err:
                    log(f"conn {self.cid}: connect failed {err}")
                    self.abort()
                    return
                self.connected = True
            self.write_out()
            if self.sock_closed:
                return
            self.update_events()
        if mask & selectors.EVENT_READ and self.connected:
            try:
                data = self.sock.recv(65536)
            except BlockingIOError:
                return
            except OSError:
                data = b""
            if data:
                self.sender.write(data)
            else:
                # 主机关了这条连接：转告手机，网关这边整条关掉（9295 上主机关了就不会再收发）
                self.sender.finish()
                self.close_socket()

    def abort(self):
        self.session.tunnel.send(self.session, TCP_CLOSE, bytes([self.cid]))
        self.close()

    def close_socket(self):
        if self.sock_closed:
            return
        self.sock_closed = True
        try:
            self.session.tunnel.sel.unregister(self.sock)
        except (KeyError, ValueError):
            pass
        self.sock.close()

    def close(self):
        self.close_socket()
        self.session.conns.pop(self.cid, None)


class Session:
    def __init__(self, tunnel, sid, client, console):
        self.tunnel, self.sid, self.client, self.console = tunnel, sid, client, console
        self.last_seen = time.monotonic()
        self.conns = {}
        self.stats = {"c2g": 0, "g2console": 0, "console2g": 0}   # UDP 包数：手机→网关、网关→主机、主机→网关
        self.udp = {}                   # 主机端口 -> socket
        self.api_cache = {}             # 请求号 -> 回应（手机重发时直接回）
        self.api_busy = set()
        self.api_only = console == "0.0.0.0"
        for port in ([] if self.api_only else CONSOLE_UDP):
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.bind(("0.0.0.0", 0))
            s.setblocking(False)
            tunnel.sel.register(s, selectors.EVENT_READ, ("udp", (self, port)))
            self.udp[port] = s

    def on_packet(self, ptype, body):
        if ptype == PING:
            self.tunnel.send(self, PONG)
        elif ptype == API_REQ and len(body) >= 4:
            self.on_api(body)
        elif self.api_only:
            return
        elif ptype == UDP_DATA and len(body) >= 2:
            port = struct.unpack("!H", body[:2])[0]
            s = self.udp.get(port)
            self.stats["c2g"] += 1
            if s:
                try:
                    s.sendto(body[2:], (self.console, port))
                    self.stats["g2console"] += 1
                except OSError:
                    pass
        elif ptype == TCP_OPEN and len(body) == 1:
            cid = body[0]
            if cid not in self.conns:
                self.conns[cid] = Conn(self, cid)
        elif ptype == TCP_DATA and len(body) >= 5:
            cid, seq = struct.unpack("!BI", body[:5])
            conn = self.conns.get(cid)
            if conn:
                nxt = conn.receiver.receive(seq, body[5:])
                self.tunnel.send(self, TCP_ACK, struct.pack("!BI", cid, nxt))
        elif ptype == TCP_ACK and len(body) == 5:
            cid, nxt = struct.unpack("!BI", body)
            conn = self.conns.get(cid)
            if conn:
                conn.sender.ack(nxt)
        elif ptype == TCP_CLOSE and len(body) == 1:
            conn = self.conns.get(body[0])
            if conn:
                conn.close()

    def on_api(self, body):
        rid = body[:2]
        if rid in self.api_cache:
            self.tunnel.send(self, API_RESP, rid + self.api_cache[rid])
            return
        if rid in self.api_busy or self.tunnel.api is None:
            return
        method = "POST" if body[2] == 1 else "GET"
        plen = body[3]
        path = body[4:4 + plen].decode(errors="replace")
        req_body = body[4 + plen:]
        self.api_busy.add(rid)

        def work():
            # 查主机、唤醒都要等局域网回应（约 1 秒），放线程里做；sendto 线程安全
            try:
                code, result = self.tunnel.api(method, path, req_body)
            except Exception as e:  # noqa: BLE001
                code, result = 500, {"error": str(e)}
            payload = struct.pack("!H", code) + json.dumps(result, ensure_ascii=False, separators=(",", ":")).encode()
            if len(self.api_cache) > 64:
                self.api_cache.clear()
            self.api_cache[rid] = payload
            self.api_busy.discard(rid)
            self.tunnel.send(self, API_RESP, rid + payload)
        threading.Thread(target=work, daemon=True).start()

    def on_console_udp(self, port):
        s = self.udp[port]
        while True:
            try:
                data, addr = s.recvfrom(65535)
            except (BlockingIOError, OSError):
                return
            if addr[0] == self.console:
                self.stats["console2g"] += 1
                self.tunnel.send(self, UDP_DATA, struct.pack("!H", port) + data)

    def on_console_tcp(self, cid, mask):
        conn = self.conns.get(cid)
        if conn:
            conn.on_event(mask)

    def tick(self):
        for conn in list(self.conns.values()):
            # 主机那边关了的连接也留着（很少几条），手机的 FIN / 重传还要靠它回确认；会话结束时一起清
            conn.sender.tick()

    def close(self):
        for conn in list(self.conns.values()):
            conn.close()
        for s in self.udp.values():
            try:
                self.tunnel.sel.unregister(s)
            except (KeyError, ValueError):
                pass
            s.close()


def serve(token: str, port: int, api=None):
    tunnel = Tunnel(token, port, api)
    # 自动请路由器映射 UDP 隧道端口（对称型 NAT 的手机靠它才连得上）；ACPLAY_UPNP=0 关闭
    if os.environ.get("ACPLAY_UPNP", "1") != "0":
        import acplay_upnp
        acplay_upnp.start(port)
    # 打洞信令（经公共 MQTT）；ACPLAY_RENDEZVOUS=0 关闭，只留局域网 / Tailscale / 端口转发直连隧道
    if os.environ.get("ACPLAY_RENDEZVOUS", "1") != "0":
        import acplay_rendezvous
        acplay_rendezvous.Rendezvous(token, tunnel).start()
    tunnel.run()


if __name__ == "__main__":
    serve(os.environ["ACPLAY_TOKEN"], int(os.environ.get("ACPLAY_TUNNEL_PORT", "9311")))
