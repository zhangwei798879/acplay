"""ACPlay 打洞信令：经 MQTT（TLS）和手机交换公网地址。只用标准库。

同时连多个服务器（主备，docs/SIGNALING_CHOICE.md）：手机从哪个服务器发来 OFFER，就从哪个回 ANSWER。
服务器列表用环境变量 ACPLAY_MQTT_BROKERS 配置，逗号分隔，每项 host:port 或 用户名:密码@host:port；
默认 broker.emqx.io:8883（主）、broker.hivemq.com:8883（备）。旧的 ACPLAY_MQTT_HOST/PORT 仍可用（只连一个）。

设计见 docs/REMOTE_CONNECT_RESEARCH.md 第 12 节；做法来自第 10 节实测（5G ↔ 家 / 店各 5/5）。
公共服务器谁都能订阅话题，所以：话题号由口令派生，地址加密，消息带签名和时间戳。

消息：版本(1)=1 | 类型(1) 1 OFFER / 2 ANSWER | 随机数(16) | 时间戳秒(4) | 密文地址(6) | 签名(16)
"""

import hashlib
import hmac
import os
import socket
import ssl
import struct
import threading
import time

DEFAULT_BROKERS = "broker.emqx.io:8883,broker.hivemq.com:8883"


def parse_brokers(text):
    """"host:port, user:pass@host:port" → [(host, port, user, password)]"""
    out = []
    for item in (x.strip() for x in text.split(",")):
        if not item:
            continue
        user = password = None
        if "@" in item:
            cred, item = item.rsplit("@", 1)
            user, _, password = cred.partition(":")
        host, _, port = item.rpartition(":")
        out.append((host or item, int(port) if host else 8883, user, password))
    return out


if os.environ.get("ACPLAY_MQTT_HOST"):
    BROKERS = [(os.environ["ACPLAY_MQTT_HOST"], int(os.environ.get("ACPLAY_MQTT_PORT", "8883")), None, None)]
else:
    BROKERS = parse_brokers(os.environ.get("ACPLAY_MQTT_BROKERS", DEFAULT_BROKERS))
OFFER, ANSWER = 1, 2
MSG_LEN = 1 + 1 + 16 + 4 + 6 + 16
CLOCK_SKEW = 60

# 国内可用的公共 STUN（第 7.2 节实测），按顺序轮询
STUN_SERVERS = [("stun.miwifi.com", 3478), ("stun.chat.bilibili.com", 3478), ("stun.hitv.com", 3478),
                ("stun.douyucdn.cn", 18000)]
STUN_COOKIE = 0x2112A442


def log(msg):
    print(f"[rendezvous] {msg}", flush=True)


def _h(key: bytes, data: bytes) -> bytes:
    return hmac.new(key, data, hashlib.sha256).digest()


class Keys:
    def __init__(self, token: str):
        k = token.encode()
        self.topic = "acplay/" + _h(k, b"acplay-topic")[:16].hex()
        self.enc = _h(k, b"acplay-enc")
        self.mac = _h(k, b"acplay-mac")

    def seal(self, mtype: int, nonce: bytes, addr: tuple) -> bytes:
        plain = socket.inet_aton(addr[0]) + struct.pack("!H", addr[1])
        cipher = bytes(a ^ b for a, b in zip(plain, _h(self.enc, nonce + bytes([mtype]))[:6]))
        body = bytes([1, mtype]) + nonce + struct.pack("!I", int(time.time())) + cipher
        return body + _h(self.mac, body)[:16]

    def open(self, data: bytes):
        """返回 (类型, 随机数, 时间戳, (ip, port))；签名不对返回 None"""
        if len(data) != MSG_LEN or data[0] != 1:
            return None
        body, sig = data[:-16], data[-16:]
        if not hmac.compare_digest(sig, _h(self.mac, body)[:16]):
            return None
        mtype, nonce, ts = body[1], body[2:18], struct.unpack("!I", body[18:22])[0]
        plain = bytes(a ^ b for a, b in zip(body[22:28], _h(self.enc, nonce + bytes([mtype]))[:6]))
        return mtype, nonce, ts, (socket.inet_ntoa(plain[:4]), struct.unpack("!H", plain[4:6])[0])


# ---------- STUN（隧道 socket 上发，回包由隧道收到后交给 parse_stun）----------
def stun_request(tid: bytes) -> bytes:
    return struct.pack("!HHI", 1, 0, STUN_COOKIE) + tid


def parse_stun(data: bytes, tid: bytes):
    """STUN Binding 回应 → (ip, port)；不是对应请求返回 None"""
    if len(data) < 20 or data[8:20] != tid or struct.unpack("!I", data[4:8])[0] != STUN_COOKIE:
        return None
    i = 20
    while i + 4 <= len(data):
        at, ln = struct.unpack("!HH", data[i:i + 4])
        v = data[i + 4:i + 4 + ln]
        if at in (0x20, 0x01) and len(v) >= 8 and v[1] == 1:
            port = struct.unpack("!H", v[2:4])[0]
            a = v[4:8]
            if at == 0x20:
                port ^= 0x2112
                a = bytes(x ^ y for x, y in zip(a, b"\x21\x12\xa4\x42"))
            return socket.inet_ntoa(a), port
        i += 4 + ln + ((4 - ln % 4) % 4)
    return None


def is_stun(data: bytes) -> bool:
    return len(data) >= 20 and data[0] < 2 and struct.unpack("!I", data[4:8])[0] == STUN_COOKIE


# ---------- MQTT 3.1.1 最小客户端 ----------
def _vlen(n):
    out = b""
    while True:
        b = n % 128
        n //= 128
        out += bytes([b | (0x80 if n else 0)])
        if not n:
            return out


def _mstr(s):
    s = s.encode()
    return struct.pack("!H", len(s)) + s


def _pkt(t, body):
    return bytes([t]) + _vlen(len(body)) + body


def _readn(s, n):
    b = b""
    while len(b) < n:
        x = s.recv(n - len(b))
        if not x:
            raise ConnectionError("closed")
        b += x
    return b


def _readpkt(s):
    h = _readn(s, 1)[0]
    mul, n = 1, 0
    while True:
        b = _readn(s, 1)[0]
        n += (b & 127) * mul
        mul *= 128
        if not b & 128:
            break
    return h, _readn(s, n)


class Rendezvous:
    """长连 MQTT，等手机的 OFFER；收到后问 tunnel 要公网地址回 ANSWER，并让 tunnel 打洞"""

    def __init__(self, token: str, tunnel):
        self.keys = Keys(token)
        self.tunnel = tunnel
        self.seen = {}                 # 随机数 -> 时间，防重放（几个服务器共用）
        self.seen_lock = threading.Lock()

    def start(self):
        """每个服务器一个线程，各自断线重连"""
        for broker in BROKERS:
            threading.Thread(target=self.run, args=(broker,), daemon=True).start()

    def run(self, broker):
        host, port, user, password = broker
        lock = threading.Lock()
        delay = 3
        while True:
            try:
                t0 = time.time()
                raw = socket.create_connection((host, port), 15)
                s = ssl.create_default_context().wrap_socket(raw, server_hostname=host)
                cid = "acpgw-" + os.urandom(6).hex()
                flags, payload = 0x02, _mstr(cid)
                if user:
                    flags |= 0x80 | (0x40 if password else 0)
                    payload += _mstr(user) + (_mstr(password) if password else b"")
                s.sendall(_pkt(0x10, _mstr("MQTT") + bytes([4, flags]) + struct.pack("!H", 60) + payload))
                h, body = _readpkt(s)
                if h != 0x20 or len(body) < 2 or body[1] != 0:
                    raise ConnectionError("CONNACK %r" % body)
                s.sendall(_pkt(0x82, struct.pack("!H", 1) + _mstr(self.keys.topic + "/srv") + b"\x00"))
                _readpkt(s)
                log(f"mqtt {host} connected in {(time.time() - t0) * 1000:.0f} ms")
                delay = 3
                s.settimeout(30)
                while True:
                    try:
                        h, body = _readpkt(s)
                    except socket.timeout:
                        with lock:
                            s.sendall(b"\xc0\x00")   # PINGREQ
                        continue
                    if h >> 4 == 3:
                        tl = struct.unpack("!H", body[:2])[0]
                        self.on_message(s, lock, host, body[2 + tl:])
            except Exception as e:  # noqa: BLE001  网络断了就重连
                log(f"mqtt {host} down: {e.__class__.__name__} {e}")
                time.sleep(delay)
                delay = min(delay * 2, 60)

    def on_message(self, s, lock, host, data):
        msg = self.keys.open(data)
        if not msg or msg[0] != OFFER:
            return
        _, nonce, ts, client = msg
        now = time.time()
        with self.seen_lock:
            if abs(now - ts) > CLOCK_SKEW or nonce in self.seen:
                return
            self.seen = {n: t for n, t in self.seen.items() if now - t < CLOCK_SKEW * 2}
            self.seen[nonce] = now
        public = self.tunnel.refresh_public()
        if not public:
            log("offer but no public address yet")
            return
        answer = self.keys.seal(ANSWER, nonce, public)
        with lock:
            s.sendall(_pkt(0x30, _mstr(self.keys.topic + "/cli") + answer))
        log(f"offer via {host} from {client[0]}:{client[1]}, answered {public[0]}:{public[1]}")
        self.tunnel.request_punch(client)
