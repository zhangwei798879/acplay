#!/bin/bash
# 为一个苹果平台目标交叉编译 chiaki-ng 需要、但上游不自带的依赖：Opus、libevent。
# 用法：ThirdParty/build-deps.sh <slice>   （slice 定义见 ChiakiCore/slices.sh）
# 产物：build/<slice>/prefix/{include,lib}
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/ChiakiCore/slices.sh"

SLICE="${1:?用法: build-deps.sh <slice>}"
slice_cmake_args "$SLICE"   # 设置 CMAKE_SLICE_ARGS 数组

SRC="$ROOT/build/src"
WORK="$ROOT/build/$SLICE"
PREFIX="$WORK/prefix"
mkdir -p "$SRC" "$WORK" "$PREFIX"

OPUS_VER=1.5.2
OPUS_SHA256=65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1
LIBEVENT_VER=2.1.12-stable
LIBEVENT_SHA256=92e6de1be9ec176428fd2367677e61ceffc2ee1cb119035037a27d346b0403bb

fetch() { # url sha256 file
	local url="$1" sha="$2" file="$SRC/$3"
	[ -f "$file" ] || curl -fL --retry 3 -o "$file" "$url"
	echo "$sha  $file" | shasum -a 256 -c - >/dev/null || { echo "校验失败: $file" >&2; exit 1; }
}

unpack() { # tarball dir
	[ -d "$SRC/$2" ] || tar -xzf "$SRC/$1" -C "$SRC"
}

fetch "https://downloads.xiph.org/releases/opus/opus-$OPUS_VER.tar.gz" "$OPUS_SHA256" "opus-$OPUS_VER.tar.gz"
fetch "https://github.com/libevent/libevent/releases/download/release-$LIBEVENT_VER/libevent-$LIBEVENT_VER.tar.gz" "$LIBEVENT_SHA256" "libevent-$LIBEVENT_VER.tar.gz"
unpack "opus-$OPUS_VER.tar.gz" "opus-$OPUS_VER"
unpack "libevent-$LIBEVENT_VER.tar.gz" "libevent-$LIBEVENT_VER"

if [ ! -f "$PREFIX/lib/libopus.a" ]; then
	cmake -S "$SRC/opus-$OPUS_VER" -B "$WORK/opus" -G Ninja "${CMAKE_SLICE_ARGS[@]}" \
		-DCMAKE_INSTALL_PREFIX="$PREFIX" \
		-DOPUS_BUILD_PROGRAMS=OFF -DOPUS_BUILD_TESTING=OFF -DOPUS_BUILD_SHARED_LIBRARY=OFF \
		-DOPUS_INSTALL_PKG_CONFIG_MODULE=ON -DOPUS_INSTALL_CMAKE_CONFIG_MODULE=OFF
	cmake --build "$WORK/opus" --target install
fi

if [ ! -f "$PREFIX/lib/libevent.a" ]; then
	cmake -S "$SRC/libevent-$LIBEVENT_VER" -B "$WORK/libevent" -G Ninja "${CMAKE_SLICE_ARGS[@]}" \
		-DCMAKE_INSTALL_PREFIX="$PREFIX" \
		-DEVENT__LIBRARY_TYPE=STATIC \
		-DEVENT__DISABLE_OPENSSL=ON -DEVENT__DISABLE_MBEDTLS=ON \
		-DEVENT__DISABLE_BENCHMARK=ON -DEVENT__DISABLE_TESTS=ON \
		-DEVENT__DISABLE_REGRESS=ON -DEVENT__DISABLE_SAMPLES=ON
	cmake --build "$WORK/libevent" --target install
fi

echo "依赖完成: $SLICE -> $PREFIX"
