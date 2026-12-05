#!/usr/bin/env python3
"""ACPlay 隧道测试客户端（Mac 上验证网关隧道用；App 里的正式实现是 C 转发器）。

用法：ACPLAY_TOKEN=… python3 Tools/tunnel_client.py <网关地址:9311> <主机IP>
      ACPLAY_TOKEN=… python3 Tools/tunnel_client.py punch <主机IP>     （第 2 步：经 MQTT 交换地址后打洞）
然后让 chiaki 连 127.0.0.1：本地监听 TCP 9295、UDP 9296/9297，全部经一条 UDP 隧道送到网关。
口令从环境变量读，不进命令行历史。协议见 Gateway/acplay_tunnel.py。
"""

import hashlib
import hmac
import os
import secrets
import selectors
import socket
import struct
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "Gateway"))
from acplay_tunnel import (HEAD, MAGIC, HELLO, HELLO_OK, TCP_DATA, TCP_ACK, TCP_OPEN, TCP_CLOSE, UDP_DATA,  # noqa: E402
                           PING, PONG, ERROR, PUNCH, CONSOLE_UDP, ReliableSender, ReliableReceiver)


DEBUG = os.environ.get("TUNNEL_DEBUG") == "1"


def dbg(msg):
    if DEBUG:
        print(f"{time.monotonic():.3f} {msg}", flush=True)


def punch(tun, token):
    """STUN 查自己的公网地址 → MQTT 发 OFFER → 收 ANSWER（网关公网地址）→ 低 TTL 预发。返回网关公网地址"""
    import ssl
    from acplay_rendezvous import (Keys, OFFER, ANSWER, STUN_SERVERS, stun_request, parse_stun, BROKER,
                                   _pkt, _mstr, _readpkt)
    t0 = time.monotonic()
    me = None
    tid = secrets.token_bytes(12)
    for host, port in STUN_SERVERS:
        try:
            tun.sendto(stun_request(tid), (socket.gethostbyname(host), port))
            data, _ = tun.recvfrom(2048)
            me = parse_stun(data, tid)
        except OSError:
            continue
        if me:
            break
    if not me:
        sys.exit("stun failed")
    print(f"stun {me[0]}:{me[1]} in {(time.monotonic() - t0) * 1000:.0f} ms", flush=True)

    keys = Keys(token)
    t1 = time.monotonic()
    raw = socket.create_connection(BROKER, 15)
    s = ssl.create_default_context().wrap_socket(raw, server_hostname=BROKER[0])
    s.sendall(_pkt(0x10, _mstr("MQTT") + bytes([4, 2]) + struct.pack("!H", 60) + _mstr("acpcli-" + secrets.token_hex(6))))
    _readpkt(s)
    s.sendall(_pkt(0x82, struct.pack("!H", 1) + _mstr(keys.topic + "/cli") + b"\x00"))
    _readpkt(s)
    print(f"mqtt connected in {(time.monotonic() - t1) * 1000:.0f} ms", flush=True)
    nonce = secrets.token_bytes(16)
    t2 = time.monotonic()
    s.sendall(_pkt(0x30, _mstr(keys.topic + "/srv") + keys.seal(OFFER, nonce, me)))
    s.settimeout(5)
    gateway = None
    while gateway is None:
        h, body = _readpkt(s)
        if h >> 4 == 3:
            tl = struct.unpack("!H", body[:2])[0]
            msg = keys.open(body[2 + tl:])
            if msg and msg[0] == ANSWER and msg[1] == nonce:
                gateway = msg[3]
    s.close()
    print(f"answer gateway {gateway[0]}:{gateway[1]} in {(time.monotonic() - t2) * 1000:.0f} ms", flush=True)
    tun.setsockopt(socket.IPPROTO_IP, socket.IP_TTL, 3)
    for _ in range(5):
        tun.sendto(HEAD.pack(MAGIC, PUNCH, 0), gateway)
        time.sleep(0.2)
    tun.setsockopt(socket.IPPROTO_IP, socket.IP_TTL, 64)
    return gateway


def main():
    console = sys.argv[2]
    key = os.environ["ACPLAY_TOKEN"].encode()
    tun = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    tun.bind(("0.0.0.0", 0))
    tun.settimeout(1)
    if sys.argv[1] == "punch":
        gateway = punch(tun, os.environ["ACPLAY_TOKEN"])
    else:
        gw_host, gw_port = sys.argv[1].rsplit(":", 1)
        gateway = (socket.gethostbyname(gw_host), int(gw_port))
    nonce = secrets.token_bytes(16)
    signed = socket.inet_aton(console) + struct.pack("!I", int(time.time())) + nonce
    hello = HEAD.pack(MAGIC, HELLO, 0) + signed + hmac.new(key, MAGIC + bytes([HELLO]) + signed, hashlib.sha256).digest()
    sid = None
    t0 = time.monotonic()
    tun.settimeout(0.3)
    deadline = time.monotonic() + 6
    punches = 0
    while sid is None and time.monotonic() < deadline:
        tun.sendto(hello, gateway)
        try:
            data, src = tun.recvfrom(2048)
        except socket.timeout:
            continue
        # 不核对来源地址：经 Tailscale 时网关从它的 Tailscale 地址回包（11-16 实测），靠随机数对上请求
        if len(data) < HEAD.size:
            continue
        _, ptype, s = HEAD.unpack_from(data)
        if ptype == PUNCH:
            punches += 1
        elif ptype == HELLO_OK and data[HEAD.size:] == nonce:
            sid = s
        elif ptype == ERROR and data[HEAD.size] != 2:
            sys.exit(f"gateway refused: code {data[HEAD.size]}")
    if punches:
        print(f"got {punches} punch packets from gateway", flush=True)
    if sid is None:
        sys.exit("no reply from gateway")
    print(f"session ok in {(time.monotonic() - t0) * 1000:.0f} ms", flush=True)
    tun.setblocking(False)

    def send(ptype, payload=b""):
        tun.sendto(HEAD.pack(MAGIC, ptype, sid) + payload, gateway)

    sel = selectors.DefaultSelector()
    sel.register(tun, selectors.EVENT_READ, ("tun", None))
    listener = socket.socket()
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", 9295))
    listener.listen()
    listener.setblocking(False)
    sel.register(listener, selectors.EVENT_READ, ("accept", None))
    udp = {}
    udp_peer = {}
    for port in CONSOLE_UDP:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.bind(("127.0.0.1", port))
        s.setblocking(False)
        sel.register(s, selectors.EVENT_READ, ("udp", port))
        udp[port] = s

    conns = {}                          # cid -> dict(sock, sender, receiver, out)
    next_cid = [0]
    stats = {"up": 0, "down": 0}

    def make_conn(sock):
        cid = next_cid[0] % 256
        next_cid[0] += 1
        c = {"sock": sock, "out": bytearray(), "closing": False}
        c["sender"] = ReliableSender(lambda seq, d: send(TCP_DATA, struct.pack("!BI", cid, seq) + d))

        def deliver(d):
            if d:
                c["out"] += d
            else:
                c["closing"] = True
            flush_out(cid)
        c["receiver"] = ReliableReceiver(deliver)
        conns[cid] = c
        sel.register(sock, selectors.EVENT_READ, ("tcp", cid))
        send(TCP_OPEN, bytes([cid]))
        print(f"tcp conn {cid} opened", flush=True)

    def flush_out(cid):
        c = conns.get(cid)
        if not c:
            return
        while c["out"]:
            try:
                n = c["sock"].send(c["out"])
                del c["out"][:n]
            except BlockingIOError:
                break
            except OSError:
                break
        if c["closing"] and not c["out"]:
            try:
                c["sock"].shutdown(socket.SHUT_WR)
            except OSError:
                pass
            c["closing"] = False

    last_ping = last_tick = last_stat = time.monotonic()
    while True:
        for key_, _ in sel.select(timeout=0.05):
            kind, arg = key_.data
            if kind == "accept":
                sock, _ = listener.accept()
                sock.setblocking(False)
                make_conn(sock)
            elif kind == "tcp":
                c = conns.get(arg)
                if not c:
                    continue
                try:
                    data = c["sock"].recv(65536)
                except BlockingIOError:
                    continue
                except OSError:
                    data = b""
                dbg(f"chiaki->tun conn {arg} {len(data)}B {data[:60]!r}")
                if data:
                    c["sender"].write(data)
                else:
                    c["sender"].finish()
                    sel.unregister(c["sock"])
            elif kind == "udp":
                s = udp[arg]
                while True:
                    try:
                        data, peer = s.recvfrom(65535)
                    except (BlockingIOError, OSError):
                        break
                    udp_peer[arg] = peer
                    stats["up"] += len(data)
                    send(UDP_DATA, struct.pack("!H", arg) + data)
            elif kind == "tun":
                while True:
                    try:
                        data, _ = tun.recvfrom(65535)
                    except (BlockingIOError, OSError):
                        break
                    _, ptype, s = HEAD.unpack_from(data)
                    if s != sid:
                        continue
                    body = data[HEAD.size:]
                    if ptype == UDP_DATA:
                        port = struct.unpack("!H", body[:2])[0]
                        if port in udp_peer:
                            stats["down"] += len(body) - 2
                            udp[port].sendto(body[2:], udp_peer[port])
                    elif ptype == TCP_DATA:
                        cid, seq = struct.unpack("!BI", body[:5])
                        dbg(f"tun->chiaki conn {cid} seq {seq} {len(body) - 5}B {body[5:65]!r}")
                        c = conns.get(cid)
                        if c:
                            nxt = c["receiver"].receive(seq, body[5:])
                            send(TCP_ACK, struct.pack("!BI", cid, nxt))
                    elif ptype == TCP_ACK:
                        cid, nxt = struct.unpack("!BI", body)
                        if cid in conns:
                            conns[cid]["sender"].ack(nxt)
                    elif ptype == TCP_CLOSE:
                        dbg(f"TCP_CLOSE conn {body[0]}")
                        c = conns.pop(body[0], None)
                        if c:
                            c["sock"].close()
                    elif ptype == ERROR:
                        print(f"gateway error {body[0]}", flush=True)
        now = time.monotonic()
        if now - last_tick >= 0.05:
            last_tick = now
            for c in conns.values():
                c["sender"].tick()
        if now - last_ping >= 5:
            last_ping = now
            send(PING)
        if now - last_stat >= 5:
            last_stat = now
            print(f"udp up {stats['up'] / 5 / 1000:.0f} KB/s, down {stats['down'] * 8 / 5 / 1e6:.1f} Mbps", flush=True)
            stats["up"] = stats["down"] = 0


if __name__ == "__main__":
    main()
