#!/usr/bin/env python3
"""ACPlay 网关：装在家里常开的 NAS 上，替不在家的手机做两件 PS4/PS5 只认局域网的事。

1. 查主机状态（PS4 不回应其他网段的发现请求，待机时串流端口 9295 却仍能连上，手机在外面分不清开机还是待机）
2. 代发唤醒（PS4 只认同网段发来的唤醒包；11-14 实测：外网发不醒，同网段 NAS 代发 10 秒开机）

画面不经过网关：唤醒后手机直接连主机（Tailscale / 端口转发 / 以后的打洞）。
只用 Python 标准库，单文件；Docker 里需要 host 网络（要在局域网里广播）。

接口（全部要带 Authorization: Bearer <ACPLAY_TOKEN>）：
  GET  /api/v1/ping                        → {"ok": true, "version": ...}
  GET  /api/v1/hosts                       → 局域网里所有主机
  GET  /api/v1/hosts/<ip>                  → 单台主机 {"found", "state": "ready"|"standby", ...}
  POST /api/v1/wake  {"address", "credential", "ps5"}
       credential = 配对得到的注册密钥（十六进制字符串，截到第一个 0 字节），网关不保存

自动绑定（App 在家打开时自己找到网关，顾客不用填地址和口令）：
  UDP <ACPLAY_PORT> 收到 "ACPLAY-GATEWAY-DISCOVER" → 回 {"acplay_gateway", "port", "token"}
  只回局域网 / Tailscale 来源。口令只防外网：唤醒还要 App 自己带主机配对凭据，同一局域网的设备本来就能直接发现主机。
"""

import hmac
import ipaddress
import json
import os
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VERSION = "0.5.0"
PORT = int(os.environ.get("ACPLAY_PORT", "9310"))
TOKEN = os.environ.get("ACPLAY_TOKEN", "")
# 广播地址；Docker host 网络下默认 255.255.255.255 即可，多网卡时可指定（如 192.168.1.255）
BROADCAST = os.environ.get("ACPLAY_BROADCAST", "255.255.255.255")
# 隧道（V0 远程直连，见 acplay_tunnel.py）：App 把串流装进一条 UDP 通道，网关转给主机；设成 0 关闭
TUNNEL_PORT = int(os.environ.get("ACPLAY_TUNNEL_PORT", "9311"))

PS4 = {"port": 987, "protocol": "00020020"}
PS5 = {"port": 9302, "protocol": "00030010"}


def _parse(data: bytes, address: str) -> dict:
    text = data.decode("utf-8", "replace")
    lines = text.splitlines()
    fields = {}
    for line in lines[1:]:
        if ":" in line:
            k, v = line.split(":", 1)
            fields[k.strip().lower()] = v.strip()
    status = lines[0] if lines else ""
    return {
        "found": True,
        "address": address,
        "state": "ready" if " 200 " in status + " " else "standby",
        "name": fields.get("host-name", ""),
        "type": fields.get("host-type", ""),
        "host_id": fields.get("host-id", "").upper(),
        "system_version": fields.get("system-version", ""),
        "running_app": fields.get("running-app-name", ""),
    }


def _search(target: str, timeout: float, many: bool) -> list:
    """向 target（单个地址或广播地址）同时发 PS4 / PS5 的发现请求，收集回应"""
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    sock.settimeout(0.3)
    found = {}
    try:
        for kind in (PS4, PS5):
            msg = f"SRCH * HTTP/1.1\ndevice-discovery-protocol-version:{kind['protocol']}\n".encode()
            sock.sendto(msg, (target, kind["port"]))
        end = time.time() + timeout
        while time.time() < end:
            try:
                data, (addr, _) = sock.recvfrom(4096)
            except socket.timeout:
                continue
            found[addr] = _parse(data, addr)
            if not many:
                break
    finally:
        sock.close()
    return list(found.values())


def host_state(address: str) -> dict:
    hosts = _search(address, 2.0, many=False)
    return hosts[0] if hosts else {"found": False, "address": address}


def all_hosts() -> list:
    return _search(BROADCAST, 2.0, many=True)


def wake(address: str, credential: str, ps5: bool) -> None:
    value = int(credential, 16)  # 注册密钥本身就是十六进制字符串
    kind = PS5 if ps5 else PS4
    msg = (
        "WAKEUP * HTTP/1.1\nclient-type:vr\nauth-type:R\nmodel:w\napp-type:r\n"
        f"user-credential:{value}\ndevice-discovery-protocol-version:{kind['protocol']}\n"
    ).encode()
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        sock.sendto(msg, (address, kind["port"]))
    finally:
        sock.close()


def _valid_ip(text: str) -> bool:
    try:
        return isinstance(ipaddress.ip_address(text), ipaddress.IPv4Address)
    except ValueError:
        return False


DISCOVER = b"ACPLAY-GATEWAY-DISCOVER"
_TAILSCALE = ipaddress.ip_network("100.64.0.0/10")


def _from_lan(address: str) -> bool:
    try:
        ip = ipaddress.ip_address(address)
    except ValueError:
        return False
    return ip.version == 4 and (ip.is_private or ip in _TAILSCALE) and not ip.is_loopback


def discovery_responder() -> None:
    """App 在家逐个地址（或广播）发查找包，网关回地址端口和口令"""
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("0.0.0.0", PORT))
    reply = json.dumps({"acplay_gateway": VERSION, "port": PORT, "token": TOKEN}).encode()
    while True:
        try:
            data, (address, port) = sock.recvfrom(256)
            if data.strip() == DISCOVER and _from_lan(address):
                sock.sendto(reply, (address, port))
        except OSError:
            time.sleep(1)


def api(method: str, path: str, body: bytes) -> tuple:
    """接口本身（鉴权由调用方做）：HTTP 和隧道（手机不在家、经打洞连来时）共用。返回 (状态码, dict)"""
    path = path.split("?")[0].rstrip("/")
    if method == "GET":
        if path == "/api/v1/ping":
            return 200, {"ok": True, "version": VERSION}
        if path == "/api/v1/hosts":
            return 200, {"hosts": all_hosts()}
        if path.startswith("/api/v1/hosts/"):
            ip = path.rsplit("/", 1)[1]
            if not _valid_ip(ip):
                return 400, {"error": "bad address"}
            return 200, host_state(ip)
        return 404, {"error": "not found"}
    if method == "POST" and path == "/api/v1/wake":
        try:
            data = json.loads(body or b"{}")
            address, credential = data["address"], str(data["credential"])
            if not _valid_ip(address) or not credential or len(credential) > 16:
                raise ValueError
            wake(address, credential, bool(data.get("ps5", False)))
        except (KeyError, ValueError, json.JSONDecodeError):
            return 400, {"error": "bad request"}
        return 200, {"ok": True}
    return 404, {"error": "not found"}


class Handler(BaseHTTPRequestHandler):
    server_version = f"ACPlayGateway/{VERSION}"

    def _send(self, code: int, body: dict) -> None:
        data = json.dumps(body, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _authorized(self) -> bool:
        given = self.headers.get("Authorization", "").removeprefix("Bearer ").strip()
        if TOKEN and hmac.compare_digest(given, TOKEN):
            return True
        self._send(401, {"error": "unauthorized"})
        return False

    def do_GET(self):
        if not self._authorized():
            return
        self._send(*api("GET", self.path, b""))

    def do_POST(self):
        if not self._authorized():
            return
        try:
            length = min(int(self.headers.get("Content-Length", "0")), 4096)
        except ValueError:
            return self._send(400, {"error": "bad request"})
        self._send(*api("POST", self.path, self.rfile.read(length)))

    def log_message(self, fmt, *args):
        # 不记请求体（里面有凭据），只记路径和状态码
        sys.stderr.write("%s %s\n" % (self.log_date_time_string(), fmt % args))


def main() -> None:
    # 没改 docker-compose.yml 里的示例口令（中文占位符也够 16 个字符）时同样拒绝启动
    if len(TOKEN) < 16 or "改成" in TOKEN:
        sys.exit("请设置 ACPLAY_TOKEN（至少 16 个字符），App 里填同一个口令")
    threading.Thread(target=discovery_responder, daemon=True).start()
    if TUNNEL_PORT:
        import acplay_tunnel
        threading.Thread(target=acplay_tunnel.serve, args=(TOKEN, TUNNEL_PORT, api), daemon=True).start()
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print(f"ACPlay 网关 {VERSION} 监听 {PORT}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
