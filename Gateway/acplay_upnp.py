"""ACPlay 网关自动开端口：用 UPnP（IGD）请路由器把外网 UDP 隧道端口映射到网关。只用标准库。

为什么：11-18 实测，联通 5G 有时是对称型 NAT（每个目的地址换一个出口端口），只靠打洞对不上端口；
网关所在路由器有一条 UDP 映射时，手机任何网络都能直接连（docs/REMOTE_CONNECT_RESEARCH.md 12.4）。
路由器不支持或关了 UPnP（店里爱快）时只记一行日志，不影响手动映射和打洞。
映射租期 1 小时，每 30 分钟续一次；网关停了租期到期路由器自己删。
"""

import re
import socket
import threading
import time
import urllib.request
from urllib.parse import urljoin

SSDP = ("239.255.255.250", 1900)
SERVICES = ("urn:schemas-upnp-org:service:WANIPConnection:1", "urn:schemas-upnp-org:service:WANIPConnection:2",
            "urn:schemas-upnp-org:service:WANPPPConnection:1")
LEASE = 3600
RENEW = 1800


def log(msg):
    print(f"[upnp] {msg}", flush=True)


def discover(timeout=3.0):
    """SSDP 找路由器的 IGD，返回描述文件地址列表"""
    msg = ("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\n"
           "ST: urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n\r\n").encode()
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(timeout)
    s.sendto(msg, SSDP)
    found = []
    end = time.time() + timeout
    while time.time() < end:
        try:
            data, _ = s.recvfrom(4096)
        except socket.timeout:
            break
        m = re.search(rb"(?im)^location:\s*(\S+)", data)
        if m and m.group(1).decode() not in found:
            found.append(m.group(1).decode())
    s.close()
    return found


def control_url(location):
    """读描述文件，找 WANIPConnection / WANPPPConnection 的 controlURL"""
    xml = urllib.request.urlopen(location, timeout=5).read().decode(errors="replace")
    for service in SERVICES:
        i = xml.find(service)
        if i < 0:
            continue
        m = re.search(r"<controlURL>\s*([^<]+?)\s*</controlURL>", xml[i:])
        if m:
            return urljoin(location, m.group(1)), service
    return None, None


def soap(url, service, action, args):
    body = "".join(f"<{k}>{v}</{k}>" for k, v in args.items())
    envelope = ('<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
                's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>'
                f'<u:{action} xmlns:u="{service}">{body}</u:{action}></s:Body></s:Envelope>')
    req = urllib.request.Request(url, data=envelope.encode(), headers={
        "Content-Type": 'text/xml; charset="utf-8"', "SOAPAction": f'"{service}#{action}"'})
    return urllib.request.urlopen(req, timeout=5).read().decode(errors="replace")


def local_ip_toward(host):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect((host, 1900))
        return s.getsockname()[0]
    finally:
        s.close()


def map_port(port):
    """成功返回 (路由器地址, 外网 IP)，失败返回 None"""
    for location in discover():
        try:
            url, service = control_url(location)
            if not url:
                continue
            router = re.match(r"https?://([^:/]+)", url).group(1)
            soap(url, service, "AddPortMapping", {
                "NewRemoteHost": "", "NewExternalPort": port, "NewProtocol": "UDP", "NewInternalPort": port,
                "NewInternalClient": local_ip_toward(router), "NewEnabled": 1,
                "NewPortMappingDescription": "ACPlay gateway", "NewLeaseDuration": LEASE})
            ext = ""
            try:
                m = re.search(r"<NewExternalIPAddress>([^<]*)<", soap(url, service, "GetExternalIPAddress", {}))
                ext = m.group(1) if m else ""
            except Exception:  # noqa: BLE001
                pass
            return router, ext
        except Exception as e:  # noqa: BLE001
            log(f"{location}: {e.__class__.__name__} {e}")
    return None


def keep_mapped(port):
    """后台线程：映射上了就每 30 分钟续期；路由器没有 UPnP 就每 10 分钟再试一次（用户可能后来打开）"""
    while True:
        result = map_port(port)
        if result:
            log(f"udp {port} mapped on router {result[0]} (router says external {result[1] or '?'}; "
                f"double NAT if that is a private address)")
            time.sleep(RENEW)
        else:
            log(f"no UPnP on the router; add a UDP port mapping {port} -> this NAS by hand for phones on symmetric NAT")
            time.sleep(600)


def start(port):
    threading.Thread(target=keep_mapped, args=(port,), daemon=True).start()
