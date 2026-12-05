#!/usr/bin/env python3
"""在 Mac 上模拟一台 PS4 的局域网发现回应，用于在家测试首页发现、待机和唤醒流程（不能串流）。

用法：python3 -I Tools/fakehost/fake_ps4.py [--standby] [--name 模拟PS4] [--wake-delay 8]
- 回应 UDP 987 上的 SRCH：开机回 200，待机回 620
- 收到 WAKEUP 后过 wake-delay 秒变为开机（模拟主机启动）
- 在 TCP 2121 模拟 GoldHEN 的匿名 FTP，提供 --users 指定的本地用户（config.dat 偏移 0x100 放假的 Account ID）；--no-ftp 关闭
"""
import argparse
import random
import hashlib
import socket
import threading
import time

parser = argparse.ArgumentParser()
parser.add_argument("--standby", action="store_true", help="以待机状态启动")
parser.add_argument("--name", default="模拟PS4")
parser.add_argument("--host-id", default="0A1B2C3D4E5F")
parser.add_argument("--wake-delay", type=float, default=8)
parser.add_argument("--users", default="User1", help="逗号分隔的本地用户名")
parser.add_argument("--no-ftp", action="store_true")
parser.add_argument("--delay-ms", type=float, default=0, help="模拟网络延迟：每个回应推迟这么久")
parser.add_argument("--loss", type=float, default=0, help="模拟丢包率 0–1")
args = parser.parse_args()

state = {"standby": args.standby}
seen_srch = set()

def response() -> bytes:
    status = "620 Server Standby" if state["standby"] else "200 Ok"
    lines = [
        f"HTTP/1.1 {status}",
        f"host-id:{args.host_id}",
        "host-type:PS4",
        f"host-name:{args.name}",
        "host-request-port:997",
        "device-discovery-protocol-version:00020020",
        "system-version:11008001",
    ]
    if not state["standby"]:
        lines += ["running-app-titleid:CUSA07408", "running-app-name:God of War"]
    return ("\n".join(lines) + "\n").encode()

def wake_up():
    time.sleep(args.wake_delay)
    state["standby"] = False
    print("已开机")

# ---- 模拟 GoldHEN FTP ----
files = {}
for i, name in enumerate(n for n in args.users.split(",") if n):
    user_dir = f"{0x10000000 + i:08x}"
    config = bytearray(0x200)
    config[0x100:0x108] = hashlib.sha256(name.encode()).digest()[:8]
    files[f"/system_data/priv/home/{user_dir}/config.dat"] = bytes(config)
    files[f"/user/home/{user_dir}/username.dat"] = name.encode() + b"\0" * 4
dirs = sorted({p.split("/")[4] for p in files if p.startswith("/system_data/priv/home/")})

def ftp_session(conn):
    def reply(line):
        conn.sendall((line + "\r\n").encode())
    reply("220-Welcome to fake GoldHEN FTP")
    reply("220 ready")
    pasv = None
    f = conn.makefile("rb")
    for raw in f:
        cmd, _, arg = raw.decode(errors="replace").strip().partition(" ")
        cmd = cmd.upper()
        if cmd == "USER":
            reply("331 Password required")
        elif cmd == "PASS":
            reply("230 Logged in")
        elif cmd == "TYPE":
            reply("200 Type set")
        elif cmd == "PASV":
            pasv = socket.socket()
            pasv.bind(("0.0.0.0", 0))
            pasv.listen(1)
            port = pasv.getsockname()[1]
            reply(f"227 Entering Passive Mode (10,0,0,1,{port >> 8},{port & 255})")
        elif cmd in ("LIST", "RETR"):
            if cmd == "LIST":
                payload = "".join(f"drwxrwxrwx 1 root root 512 Jan 1 2020 {d}\r\n" for d in [".", ".."] + dirs).encode()
            elif arg in files:
                payload = files[arg]
            else:
                reply("550 No such file")
                continue
            reply("150 Opening data connection")
            data, _ = pasv.accept()
            data.sendall(payload)
            data.close()
            pasv.close()
            reply("226 Transfer complete")
        elif cmd == "QUIT":
            reply("221 Bye")
            break
        else:
            reply("502 Not implemented")
    conn.close()

def ftp_server():
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("0.0.0.0", 2121))
    srv.listen(5)
    while True:
        conn, addr = srv.accept()
        print(f"FTP 连接来自 {addr[0]}")
        threading.Thread(target=ftp_session, args=(conn,), daemon=True).start()

if not args.no_ftp:
    threading.Thread(target=ftp_server, daemon=True).start()
    print(f"模拟 FTP 监听 TCP 2121，用户：{args.users}")

sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
sock.bind(("0.0.0.0", 987))
print(f"模拟主机 {args.name} 监听 UDP 987，状态：{'待机' if state['standby'] else '开机'}")
while True:
    data, addr = sock.recvfrom(2048)
    text = data.decode(errors="replace")
    if text.startswith("SRCH"):
        if addr[0] not in seen_srch:
            seen_srch.add(addr[0])
            print(f"收到发现请求，来自 {addr[0]}")
        if random.random() < args.loss:
            continue
        if args.delay_ms:
            threading.Timer(args.delay_ms / 1000, sock.sendto, (response(), addr)).start()
        else:
            sock.sendto(response(), addr)
    elif text.startswith("WAKEUP"):
        print(f"收到唤醒请求，来自 {addr[0]}")
        if state["standby"]:
            threading.Thread(target=wake_up, daemon=True).start()
