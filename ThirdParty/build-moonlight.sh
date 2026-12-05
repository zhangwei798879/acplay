#!/bin/bash
# 交叉编译 PC 串流用的 moonlight-common-c（GPL-3.0）及其加密依赖 OpenSSL 3.5 LTS（Apache-2.0），
# 打包成 build/MoonlightCore.xcframework。
#
# 为什么用 OpenSSL：当前 moonlight-common-c 的 mbedtls 后端走 PSA 分段 AEAD 接口，
# chiaki-ng 带的 mbedtls 2.28 没有实现这些接口；再引一份 mbedtls 3.x 又会和 ChiakiCore 的 mbedtls 符号冲突。
# OpenSSL 的符号与 mbedtls 不重名，官方 Moonlight iOS 也用 OpenSSL。
#
# 用法：ThirdParty/build-moonlight.sh [slice ...]   不带参数时编全部并打包
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/ChiakiCore/slices.sh"

OPENSSL_VER=3.5.9
OPENSSL_SHA256=603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a
SRC="$ROOT/build/src"
MOONLIGHT="$ROOT/ThirdParty/moonlight-common-c"
mkdir -p "$SRC" "$ROOT/build/logs"

tarball="$SRC/openssl-$OPENSSL_VER.tar.gz"
[ -f "$tarball" ] || curl -fL --retry 3 -o "$tarball" "https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VER/openssl-$OPENSSL_VER.tar.gz"
echo "$OPENSSL_SHA256  $tarball" | shasum -a 256 -c - >/dev/null || { echo "校验失败: $tarball" >&2; exit 1; }

slice_clang_target() { # slice → clang -target 与 SDK 名
	case "$1" in
		tvos-device) echo "arm64-apple-tvos17.0 appletvos" ;;
		tvos-sim)    echo "arm64-apple-tvos17.0-simulator appletvsimulator" ;;
		ios-device)  echo "arm64-apple-ios17.0 iphoneos" ;;
		ios-sim)     echo "arm64-apple-ios17.0-simulator iphonesimulator" ;;
		macos)       echo "arm64-apple-macos14.0 macosx" ;;
	esac
}

build_openssl() {
	local slice="$1" prefix="$2"
	[ -f "$prefix/lib/libcrypto.a" ] && return 0
	read -r target sdkname <<<"$(slice_clang_target "$slice")"
	local sdk; sdk="$(xcrun --sdk "$sdkname" --show-sdk-path)"
	local work="$ROOT/build/$slice/openssl-src"
	rm -rf "$work"; mkdir -p "$work"
	tar -xzf "$tarball" -C "$work" --strip-components=1
	# darwin64-arm64-cc 是 macOS 配置；用 -target / -isysroot 改成目标平台（同为 arm64 Mach-O，汇编通用）
	( cd "$work" &&
	  CC="xcrun clang -target $target -isysroot $sdk" ./Configure darwin64-arm64-cc \
		no-shared no-tests no-apps no-docs no-engine no-dso no-ui-console no-async \
		--prefix="$prefix" --libdir=lib &&
	  make -j"$(sysctl -n hw.ncpu)" build_libs &&
	  make install_dev ) > "$ROOT/build/logs/openssl-$slice.log" 2>&1
}

build_slice() {
	local slice="$1"
	local prefix="$ROOT/build/$slice/moonlight-prefix"
	local out="$ROOT/build/$slice/moonlight-out"
	mkdir -p "$prefix"
	echo "== $slice: OpenSSL $OPENSSL_VER"
	build_openssl "$slice" "$prefix"

	echo "== $slice: moonlight-common-c"
	slice_cmake_args "$slice"
	cmake -S "$MOONLIGHT" -B "$ROOT/build/$slice/moonlight" -G Ninja "${CMAKE_SLICE_ARGS[@]}" \
		-DCMAKE_FIND_ROOT_PATH="$prefix;$(xcrun --sdk "$(slice_clang_target "$slice" | cut -d' ' -f2)" --show-sdk-path)" \
		-DOPENSSL_ROOT_DIR="$prefix" -DOPENSSL_USE_STATIC_LIBS=ON \
		-DBUILD_SHARED_LIBS=OFF > "$ROOT/build/logs/moonlight-$slice.log" 2>&1
	cmake --build "$ROOT/build/$slice/moonlight" >> "$ROOT/build/logs/moonlight-$slice.log" 2>&1

	rm -rf "$out"; mkdir -p "$out/Headers/moonlight"
	local libs; libs=$(find "$ROOT/build/$slice/moonlight" -name "*.a")
	libtool -static -o "$out/libMoonlightCore.a" $libs "$prefix/lib/libcrypto.a" 2>/dev/null
	# 放进子目录：ChiakiCore 的头文件根目录也有 module.modulemap，同名会在 Xcode 拷贝头文件时冲突
	cp "$MOONLIGHT/src/Limelight.h" "$out/Headers/moonlight/"
	# 配对要用 OpenSSL 生成证书、做 AES/RSA，桥接层直接包含这些头文件
	cp -R "$prefix/include/openssl" "$out/Headers/"
	cat > "$out/Headers/moonlight/module.modulemap" <<'EOF'
module MoonlightCore {
    header "Limelight.h"
    link "MoonlightCore"
    export *
}
EOF
}

slices=("$@")
[ ${#slices[@]} -eq 0 ] && slices=("${SLICES[@]}")
for s in "${slices[@]}"; do build_slice "$s"; done

if [ $# -eq 0 ]; then
	rm -rf "$ROOT/build/MoonlightCore.xcframework"
	args=()
	for s in "${SLICES[@]}"; do
		args+=(-library "$ROOT/build/$s/moonlight-out/libMoonlightCore.a" -headers "$ROOT/build/$s/moonlight-out/Headers")
	done
	xcodebuild -create-xcframework "${args[@]}" -output "$ROOT/build/MoonlightCore.xcframework"
	echo "产物：build/MoonlightCore.xcframework"
fi
