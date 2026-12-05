#!/bin/bash
# 把 chiaki-ng 的 lib/（不含 Qt 界面）交叉编译成 ChiakiCore.xcframework。
# 目标：tvOS 真机/模拟器、iOS 真机/模拟器、macOS（见 slices.sh）。
# 用法：ChiakiCore/build-apple.sh [slice ...]   不带参数则编全部并打包 xcframework。
# 产物：build/ChiakiCore.xcframework；日志：build/logs/
# 原则：不改上游文件，只通过 CMake 选项控制（PROJECT_BRIEF.md 第 9 节）。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/ChiakiCore/slices.sh"

CHIAKI="$ROOT/ChiakiCore/chiaki-ng"
OUT="$ROOT/build"
LOGS="$OUT/logs"
mkdir -p "$LOGS"

# nanopb 生成器需要带 protobuf 包的 Python（.venv），protoc 来自 Homebrew
[ -x "$ROOT/.venv/bin/python3" ] || { echo "缺少 .venv：python3 -m venv .venv && .venv/bin/pip install protobuf grpcio-tools" >&2; exit 1; }
export PATH="$ROOT/.venv/bin:/opt/homebrew/bin:$PATH"
for tool in cmake ninja pkg-config protoc; do
	command -v "$tool" >/dev/null || { echo "缺少 $tool：brew install ninja pkg-config protobuf" >&2; exit 1; }
done

# 不需要的上游部分全部关掉；远程串流相关依赖（curl/json-c/miniupnpc/libevent）
# 上游无条件链接，照常编译（用户 2026-10-25 决定：编全依赖、不改上游）。
CHIAKI_ARGS=(
	-DCHIAKI_ENABLE_TESTS=OFF
	-DCHIAKI_ENABLE_CLI=OFF
	-DCHIAKI_ENABLE_GUI=OFF
	-DCHIAKI_ENABLE_SETSU=OFF
	-DCHIAKI_ENABLE_STEAMDECK_NATIVE=OFF
	-DCHIAKI_ENABLE_STEAM_SHORTCUT=OFF
	-DCHIAKI_ENABLE_FFMPEG_DECODER=OFF
	-DCHIAKI_ENABLE_PI_DECODER=OFF
	-DCHIAKI_ENABLE_SPEEX=OFF
	-DCHIAKI_GUI_ENABLE_SDL_GAMECONTROLLER=OFF
	-DCHIAKI_LIB_ENABLE_OPUS=ON
	-DCHIAKI_LIB_ENABLE_MBEDTLS=ON
	-DCHIAKI_LIB_MBEDTLS_EXTERNAL_PROJECT=ON
	-DCHIAKI_LIB_JSONC_EXTERNAL_PROJECT=ON
	-DCHIAKI_LIB_MINIUPNPC_EXTERNAL_PROJECT=ON
	-DCHIAKI_USE_SYSTEM_JERASURE=OFF
	-DCHIAKI_USE_SYSTEM_NANOPB=OFF
	-DCHIAKI_USE_SYSTEM_CURL=OFF
	-DPYTHON_EXECUTABLE="$ROOT/.venv/bin/python3"
	# 上游 lib/CMakeLists.txt 在 json-c/miniupnpc 都走外部构建时，未 find_package(PkgConfig)
	# 就调用 pkg_search_module(LIBEVENT)，PKG_CONFIG_VERSION 为空导致配置失败。
	# 预先给出 PKG_CONFIG_VERSION（缓存变量，各目录都能看到）即可，pkg-config 只搜本 slice 前缀。
	-DPKG_CONFIG_VERSION="$(pkg-config --version)"
	# 上游固定的 mbedtls 2.28.0 默认 -Werror，新版 clang 会报 unused-but-set-variable
	-DMBEDTLS_FATAL_WARNINGS=OFF
	# curl 子模块：用系统 Security 框架做 TLS，关掉所有可能从 Homebrew 误链的可选依赖
	-DCURL_USE_OPENSSL=OFF
	-DCURL_USE_SECTRANSP=ON
	-DCURL_USE_LIBPSL=OFF
	-DCURL_USE_LIBSSH2=OFF
	-DCURL_ZLIB=OFF
	-DCURL_BROTLI=OFF
	-DCURL_ZSTD=OFF
	-DUSE_NGHTTP2=OFF
	-DUSE_LIBIDN2=OFF
)

build_slice() {
	local slice="$1"
	local work="$OUT/$slice" log="$LOGS/$slice.log"
	echo "== $slice（日志 $log）"
	{
		"$ROOT/ThirdParty/build-deps.sh" "$slice"
		slice_cmake_args "$slice"
		cmake -S "$CHIAKI" -B "$work/chiaki" -G Ninja "${CMAKE_SLICE_ARGS[@]}" "${CHIAKI_ARGS[@]}"
		cmake --build "$work/chiaki" --target chiaki-lib
	} >"$log" 2>&1 || { echo "失败：$slice，见 $log" >&2; tail -30 "$log" >&2; return 1; }

	# 合并成一个静态库：chiaki 本体 + 它编出的依赖 + Opus/libevent
	local libs=()
	while IFS= read -r a; do libs+=("$a"); done < <(find "$work/chiaki" -name '*.a' -not -path '*/CMakeFiles/*' | sort)
	# libevent.a 只是 core+extra 的合集，按 LibeventConfig 实际链接的三个组件合并，避免重复符号
	libs+=("$work/prefix/lib/libopus.a" "$work/prefix/lib/libevent_core.a" "$work/prefix/lib/libevent_extra.a" "$work/prefix/lib/libevent_pthreads.a")
	mkdir -p "$work/out"
	libtool -static -no_warning_for_no_symbols -o "$work/out/libChiakiCore.a" "${libs[@]}" 2>>"$log"
	printf '%s\n' "${libs[@]}" >"$work/out/merged-libs.txt"

	# 头文件：上游公开头文件（去掉 FFmpeg/树莓派解码器）+ 生成的 config.h + 模块映射
	local hdr="$work/out/Headers"
	rm -rf "$hdr" && mkdir -p "$hdr"
	cp -R "$CHIAKI/lib/include/chiaki" "$hdr/"
	rm -f "$hdr/chiaki/ffmpegdecoder.h" "$hdr/chiaki/pidecoder.h"
	cp "$work/chiaki/lib/include/chiaki/config.h" "$hdr/chiaki/"
	# ecdh.h 的结构体布局取决于 CHIAKI_LIB_ENABLE_MBEDTLS，并直接包含 mbedtls 头文件
	cp -R "$work/chiaki/_deps/mbedtls-src/include/mbedtls" "$work/chiaki/_deps/mbedtls-src/include/psa" "$hdr/"
	{
		echo "// 自动生成：ChiakiCore 伞形头文件。调用方只包含本文件，不要单独包含 chiaki/*.h。"
		echo "// 库按 mbedtls 编译；不先定义此宏，ChiakiECDH 等结构体大小会与库不一致并踩坏内存。"
		echo "#ifndef CHIAKI_LIB_ENABLE_MBEDTLS"
		echo "#define CHIAKI_LIB_ENABLE_MBEDTLS 1"
		echo "#endif"
		(cd "$hdr" && find chiaki -name '*.h' | sort) | sed 's|.*|#include <&>|'
	} >"$hdr/ChiakiCore.h"
	# 链接 curl（Secure Transport）需要的系统框架；CoreServices 只有 macOS 有
	local extra_fw=""
	[ "$slice" = macos ] && extra_fw='    link framework "CoreServices"'
	cat >"$hdr/module.modulemap" <<-EOF
	module ChiakiCore {
	    header "ChiakiCore.h"
	    export *
	    link "ChiakiCore"
	    link framework "Security"
	    link framework "CoreFoundation"
	    link framework "SystemConfiguration"
	$extra_fw
	}
	EOF
	echo "   完成 $work/out/libChiakiCore.a"
}

slices=("$@")
[ ${#slices[@]} -eq 0 ] && slices=("${SLICES[@]}")
for s in "${slices[@]}"; do build_slice "$s"; done

# 只有全部 slice 都齐了才打包
if [ $# -eq 0 ]; then
	XCF="$OUT/ChiakiCore.xcframework"
	rm -rf "$XCF"
	args=()
	for s in "${SLICES[@]}"; do
		args+=(-library "$OUT/$s/out/libChiakiCore.a" -headers "$OUT/$s/out/Headers")
	done
	xcodebuild -create-xcframework "${args[@]}" -output "$XCF"
	echo "xcframework: $XCF"
fi
