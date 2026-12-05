# 网关只用 Python 标准库，任何 python:3.9+ 镜像都行。
# 国内 NAS 常拉不到 Docker Hub（11-15 店里飞牛实测超时）：可改用本机已有的镜像，例如
#   docker compose build --build-arg BASE=python:3.11-slim
ARG BASE=python:3.12-alpine
FROM ${BASE}
# NAS 上传的文件可能是 000 权限（11-15 飞牛实测），镜像里用 nobody 运行，复制时直接给权限（0755：BuildKit 把同样的权限用在自动建的 /app 目录上，0644 会进不去目录）
COPY --chmod=0755 acplay_gateway.py acplay_tunnel.py acplay_rendezvous.py acplay_upnp.py /app/
USER nobody
CMD ["python3", "/app/acplay_gateway.py"]
