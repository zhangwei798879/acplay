# ChiakiCore 构建

## 一次性准备
```bash
brew install cmake ninja pkg-config protobuf
/usr/bin/python3 -m venv .venv && .venv/bin/pip install protobuf grpcio-tools
git submodule update --init ChiakiCore/chiaki-ng
git -C ChiakiCore/chiaki-ng submodule update --init third-party/nanopb third-party/jerasure third-party/gf-complete third-party/curl
```

## 构建与验证
```bash
ChiakiCore/build-apple.sh          # 全部 5 个目标 + 打包，干净构建约 6 分钟
ChiakiCore/build-apple.sh macos    # 只编单个目标（不打包）
Tools/smoke/run-smoke.sh           # 各平台 C/Swift 链接 + macOS 实际运行
```
产物：`build/ChiakiCore.xcframework`（tvos-arm64、tvos-arm64-simulator、ios-arm64、ios-arm64-simulator、macos-arm64，约 32 MB）。日志：`build/logs/<slice>.log`。

## 三平台编译与单元测试（阶段 2 M1 起）
```bash
cd App && xcodegen generate && cd ..
for p in tvOS iOS macOS; do xcodebuild -project App/AnyPlay.xcodeproj -scheme AnyPlay-$p -destination "generic/platform=$p" -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO build; done
xcodebuild -project App/AnyPlay.xcodeproj -scheme AnyPlay-macOS -destination 'platform=macOS,arch=arm64' -derivedDataPath build/DerivedData test
```
- macOS 只编 arm64（ChiakiCore 没有 x86_64 slice），本机运行签名为 `-`。
- 平台差异集中在 `Shared/Core/Platform.swift` 和 `Shared/UI/PlatformViews.swift`。

## tvOS App（阶段 1 最小验证版）
```bash
cd App && xcodegen generate
xcodebuild -project App/AnyPlay.xcodeproj -scheme AnyPlay-tvOS -destination 'id=00008110-000154E13662401E' -derivedDataPath build/DerivedData -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
xcrun devicectl device install app --device 00008110-000154E13662401E build/DerivedData/Build/Products/Debug-appletvos/AnyPlay.app
xcrun devicectl device process launch --device 00008110-000154E13662401E --terminate-existing --console com.example.anyplay
xcrun devicectl device capture screenshot --device 00008110-000154E13662401E --destination build/shots/x.png
```
- 设备：次卧 Apple TV 4K 第三代（AppleTV14,1，tvOS 27.0），已与本机配对、开发者模式开启。
- 签名：免费个人账号（团队 33A98HVXXQ），描述文件 7 天过期，过期后重新执行上面的构建与安装。
- `--console` 可看 App 日志（subsystem `anyplay`，含 chiaki 内部日志）。

## 组成
- chiaki-ng v1.10.0 的 `lib/`（含远程串流代码，上游无条件编译）
- 上游自带/拉取：nanopb、jerasure、gf-complete、curl 8.11（TLS 用系统 Secure Transport）、mbedtls 2.28.0、json-c 0.17、miniupnpc 2.2.8
- `ThirdParty/build-deps.sh` 自编：Opus 1.5.2、libevent 2.1.12（sha256 已锁定）
- 不含 FFmpeg（视频走 VideoToolbox）、不含 Qt 界面

## 使用方须知
- **只包含 `ChiakiCore.h`**（Swift 用 `import ChiakiCore`）。它先定义 `CHIAKI_LIB_ENABLE_MBEDTLS`；单独包含 `chiaki/ecdh.h` 等会让 `ChiakiECDH` 结构体大小与库不一致，运行时踩坏内存（冒烟测试实际复现过）。
- 模块映射已声明链接：ChiakiCore、Security、CoreFoundation、SystemConfiguration（macOS 另加 CoreServices）。

## 已知坑（都用 CMake 参数解决，未改上游）
| 现象 | 原因 | 处理 |
| --- | --- | --- |
| `FindPkgConfig ... Unknown arguments` | 上游 json-c/miniupnpc 走外部构建时，未 `find_package(PkgConfig)` 就调 `pkg_search_module(LIBEVENT)` | 传 `-DPKG_CONFIG_VERSION=<版本>` |
| mbedtls `bignum.c` 编译报错 | mbedtls 2.28.0 默认 `-Werror`，新 clang 报 unused-but-set-variable | `-DMBEDTLS_FATAL_WARNINGS=OFF` |
| macOS 找不到 SystemConfiguration | 查找根限制在依赖前缀 | 把 SDK 路径加入 `CMAKE_FIND_ROOT_PATH` |
| chiaki 目标文件 minos 为 13.0（模拟器 14.0） | 上游 CMake 对所有苹果平台强制 `CMAKE_OSX_DEPLOYMENT_TARGET 13.0` | 无需处理：低于 App 的 17.0 / 14.0，链接兼容；自编依赖仍按 17.0 / 14.0 |
| Swift 大量 umbrella 警告 | mbedtls 头文件在模块目录里 | 模块映射用 `header` 而非 `umbrella header` |

## 未覆盖
- 只编 arm64；Intel Mac 与 x86_64 模拟器未编（需要时在 `ChiakiCore/slices.sh` 加）。
- tvOS/iOS 只验证了链接，未在设备或模拟器上运行（本机没有 tvOS 模拟器运行时）；实际运行留给阶段 1 的最小 tvOS App。
