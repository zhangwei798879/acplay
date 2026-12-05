#!/bin/bash
# 用 build/ChiakiCore.xcframework 为每个平台编译链接 C 和 Swift 冒烟程序；macOS 上实际运行。
# tvOS/iOS 只验证链接通过（全部符号可解析），运行要等阶段 1 的最小 App 上真机。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
XCF="$ROOT/build/ChiakiCore.xcframework"
OUT="$ROOT/build/smoke"
HERE="$ROOT/Tools/smoke"
mkdir -p "$OUT"

# xcframework 目录名  SDK  目标三元组
TARGETS=(
	"tvos-arm64            appletvos        arm64-apple-tvos17.0"
	"tvos-arm64-simulator  appletvsimulator arm64-apple-tvos17.0-simulator"
	"ios-arm64             iphoneos         arm64-apple-ios17.0"
	"ios-arm64-simulator   iphonesimulator  arm64-apple-ios17.0-simulator"
	"macos-arm64           macosx           arm64-apple-macos14.0"
)

FRAMEWORKS=(-framework Security -framework CoreFoundation -framework SystemConfiguration)

fail=0
for t in "${TARGETS[@]}"; do
	read -r id sdk triple <<<"$t"
	sdkpath="$(xcrun --sdk "$sdk" --show-sdk-path)"
	dir="$XCF/$id"
	fw=("${FRAMEWORKS[@]}")
	[ "$id" = macos-arm64 ] && fw+=(-framework CoreServices)

	if xcrun --sdk "$sdk" clang -target "$triple" -isysroot "$sdkpath" -Wall \
		-I "$dir/Headers" "$HERE/smoke.c" -L "$dir" -lChiakiCore "${fw[@]}" \
		-o "$OUT/smoke-c-$id" 2>"$OUT/link-c-$id.log"; then
		echo "LINK OK   C     $id"
	else
		echo "LINK FAIL C     $id（$OUT/link-c-$id.log）"; fail=1
	fi

	# Swift 走模块映射里的 link 指令，不额外传框架，顺便验证 modulemap 写全了
	if xcrun --sdk "$sdk" swiftc -target "$triple" -sdk "$sdkpath" \
		-I "$dir/Headers" -L "$dir" "$HERE/smoke.swift" \
		-o "$OUT/smoke-swift-$id" 2>"$OUT/link-swift-$id.log"; then
		echo "LINK OK   Swift $id"
	else
		echo "LINK FAIL Swift $id（$OUT/link-swift-$id.log）"; fail=1
	fi
done

echo "--- macOS 运行"
"$OUT/smoke-c-macos-arm64" || fail=1
"$OUT/smoke-swift-macos-arm64" || fail=1

[ $fail -eq 0 ] && echo "ALL SMOKE OK" || { echo "SMOKE HAS FAILURES"; exit 1; }
