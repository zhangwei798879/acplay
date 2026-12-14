# ACPlay

ACPlay streams games from your own console or PC to iPhone, iPad, Apple TV, Mac and Android on your home network, with optional remote play through a gateway you run yourself.

[![Download on the App Store](https://developer.apple.com/assets/elements/badges/download-on-the-app-store.svg)](https://apps.apple.com/app/id6842929050)

This repository is the complete corresponding source of the ACPlay apps, published under the **GNU Affero General Public License v3.0** (see `LICENSE`). ACPlay builds on these open-source projects, included as git submodules:

- [chiaki-ng](https://github.com/streetpea/chiaki-ng) (AGPL-3.0): console remote-play protocol
- [moonlight-common-c](https://github.com/moonlight-stream/moonlight-common-c) (GPL-3.0): PC streaming with Sunshine

ACPlay is not affiliated with or endorsed by Sony Interactive Entertainment. All trademarks belong to their owners.

**Name and logo:** the AGPL covers the code only. The name "ACPlay", "随玩" and the ACPlay icon are not licensed for reuse (AGPL-3.0 section 7(e)); if you publish a modified version, please give it a different name and icon.

## Layout

| Path | What it is |
|---|---|
| `App/` | Swift / SwiftUI app for iOS, iPadOS, tvOS and macOS (XcodeGen project in `App/project.yml`) |
| `Android/` | Android app (Kotlin, Jetpack Compose) |
| `ChiakiCore/` | Scripts that build chiaki-ng into `ChiakiCore.xcframework` |
| `ThirdParty/` | Scripts for moonlight-common-c and other native dependencies |
| `Gateway/` | Optional home gateway (Python, Docker) for remote play |
| `Tools/` | Smoke tests and i18n helpers |
| `docs/BUILD.md` | Build instructions |

## Build

```bash
git clone --recurse-submodules https://github.com/zhangwei798879/acplay.git
```

Then follow `docs/BUILD.md`. Builds from this repository are not signed for the App Store; use your own Apple developer team when building for a device.

## Privacy and support

Privacy policy and help: https://zhangwei798879.github.io/acplay/

---

随玩（ACPlay）把你自己的主机或电脑上的游戏串流到 iPhone、iPad、Apple TV、Mac 和安卓。本仓库是 App 的完整对应源代码，按 GNU AGPL v3 公开。
