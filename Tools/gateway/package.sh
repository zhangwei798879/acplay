#!/bin/bash
# 打包给客户的网关安装包：dist/acplay-gateway-<版本>.zip（安装步骤见 docs/CUSTOMER_SETUP.md）。
# 内容：网关 4 个程序文件 + Dockerfile + docker-compose.yml + INSTALL.txt（中文说明，文件名用英文避免解压乱码）。不含 .env，也不含任何口令。
# 用法：Tools/gateway/package.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
version=$(sed -n 's/^VERSION = "\(.*\)"/\1/p' Gateway/acplay_gateway.py)
[ -n "$version" ] || { echo "读不到 Gateway/acplay_gateway.py 里的 VERSION" >&2; exit 1; }
name="acplay-gateway-$version"
out="dist/$name"
rm -rf "$out" "dist/$name.zip"
mkdir -p "$out"
cp Gateway/acplay_gateway.py Gateway/acplay_tunnel.py Gateway/acplay_rendezvous.py Gateway/acplay_upnp.py \
   Gateway/Dockerfile Gateway/docker-compose.yml "$out/"
cat > "$out/INSTALL.txt" <<TXT
ACPlay 网关 $version 安装说明（完整图文版请向店家索取）

1. 把这个文件夹里的全部文件放到 NAS 上的一个文件夹里，例如 docker/acplay-gateway。
2. 打开 docker-compose.yml（NAS 的 Docker / Container Manager 里可以直接编辑），找到这一行：
       ACPLAY_TOKEN: \${ACPLAY_TOKEN:-改成你自己的口令（至少 16 个字符）}
   把“改成你自己的口令（至少 16 个字符）”换成你自己编的一串口令，至少 16 位字母和数字。
   口令相当于家门钥匙，不要发给别人。
3. 在 NAS 的 Docker 里用这个文件夹新建 Compose 项目（群晖叫“项目”），构建并启动。
   下载基础镜像失败（国内常见）时，把 docker-compose.yml 里的
       BASE: \${ACPLAY_BASE_IMAGE:-python:3.12-alpine}
   改成 NAS 上已有的 Python 镜像，例如 python:3.11-slim，再启动一次。
4. 路由器：打开 UPnP；或者手动加一条端口映射：UDP 9311 → NAS 的局域网 IP 的 9311。
5. 手机连家里 Wi-Fi，打开 ACPlay，会自动找到网关并绑定。

需要的端口：9310（局域网内使用）、9311/UDP（远程连接）。网关必须用 host 网络，不要改。
TXT
(cd dist && zip -qr "$name.zip" "$name")
echo "dist/$name.zip  $(du -h "dist/$name.zip" | cut -f1)"
