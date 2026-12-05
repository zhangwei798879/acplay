# 构建目标（slice）定义，供 build-apple.sh 和 ThirdParty/build-deps.sh 共用。
# 最低系统版本按 PROJECT_BRIEF.md 第 3 节：tvOS 17、iOS 17、macOS 14。
# 只编 arm64（Apple Silicon 开发机）；需要 Intel Mac / x86_64 模拟器时在这里加。

SLICES=(tvos-device tvos-sim ios-device ios-sim macos)

# 设置 CMAKE_SLICE_ARGS（数组）。依赖只从 build/<slice>/prefix 和 SDK 里找，
# 避免误链 Homebrew 的 macOS 库。
slice_cmake_args() {
	local slice="$1" system sysroot min
	case "$slice" in
		tvos-device) system=tvOS; sysroot=appletvos;        min=17.0 ;;
		tvos-sim)    system=tvOS; sysroot=appletvsimulator; min=17.0 ;;
		ios-device)  system=iOS;  sysroot=iphoneos;         min=17.0 ;;
		ios-sim)     system=iOS;  sysroot=iphonesimulator;  min=17.0 ;;
		macos)       system="";   sysroot=macosx;           min=14.0 ;;
		*) echo "未知 slice: $slice" >&2; return 1 ;;
	esac
	local prefix="$ROOT/build/$slice/prefix"
	# SDK 也要在查找根里，否则 macOS 上找不到 SystemConfiguration 等系统框架
	local sdk; sdk="$(xcrun --sdk "$sysroot" --show-sdk-path)"
	CMAKE_SLICE_ARGS=(
		-DCMAKE_BUILD_TYPE=Release
		-DCMAKE_OSX_SYSROOT="$sysroot"
		-DCMAKE_OSX_ARCHITECTURES=arm64
		-DCMAKE_OSX_DEPLOYMENT_TARGET="$min"
		-DCMAKE_POLICY_VERSION_MINIMUM=3.5
		-DCMAKE_POSITION_INDEPENDENT_CODE=ON
		-DCMAKE_FIND_ROOT_PATH="$prefix;$sdk"
		-DCMAKE_FIND_ROOT_PATH_MODE_PROGRAM=NEVER
		-DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=ONLY
		-DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=ONLY
		-DCMAKE_FIND_ROOT_PATH_MODE_PACKAGE=ONLY
		-DCMAKE_PREFIX_PATH="$prefix"
	)
	[ -n "$system" ] && CMAKE_SLICE_ARGS+=(-DCMAKE_SYSTEM_NAME="$system")
	# pkg-config 只看本 slice 的前缀
	export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig"
	export PKG_CONFIG_PATH=""
	return 0
}
