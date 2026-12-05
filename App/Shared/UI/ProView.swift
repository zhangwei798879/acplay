import StoreKit
import SwiftUI

/// ACPlay Pro 介绍和购买页（首页"更多"→"ACPlay Pro"；免费用户点电脑串流入口也会打开）。
/// 按审核指南 3.1.1：写清买到什么和价格，有"恢复购买"；试用是价格为 0 的"7-day Trial"内购
struct ProView: View {
    var onDone: () -> Void
    @ObservedObject private var store = ProStore.shared
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack {
                Text("ACPlay Pro").font(.largeTitle).bold()
                Spacer()
                Button("完成") { onDone() }
            }

            status

            VStack(alignment: .leading, spacing: 12) {
                feature("sparkles.tv", "PS5 / PS4 串流 1080p、60 帧，PS5 用 HEVC 高画质（免费版最高 720p 30 帧）")
                feature("desktopcomputer", "串流电脑（Sunshine），支持键鼠、触控板手势和屏幕键盘")
                feature("ipad.and.iphone", "一次购买，iPhone、iPad、Apple TV、Mac 通用，可与家人共享")
                feature("gamecontroller", "手柄、震动、按键映射、网络体检一直免费，不需要 Pro")
            }

            if !store.entitlement.purchased {
                actions
            }

            if let message {
                Text(message).foregroundStyle(.secondary)
            }

            Button("恢复购买") {
                Task { message = text(for: await store.restore(), restoring: true) }
            }
            .disabled(store.busy)
            Text("一次性购买，不是订阅，不会自动续费。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(.pagePadding)
        .task { if store.proProduct == nil { await store.loadProducts() } }
    }

    @ViewBuilder
    private var status: some View {
        if store.entitlement.purchased {
            Label("已解锁 ACPlay Pro，感谢支持！", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
        } else if let ends = store.entitlement.trialEnds, ends > Date() {
            Label("试用中，\(ends.formatted(date: .abbreviated, time: .shortened)) 到期", systemImage: "clock")
                .foregroundStyle(Theme.accent)
        } else if store.entitlement.trialClaimed {
            Text("试用已结束，现在是免费版。").foregroundStyle(.secondary)
        } else {
            Text("现在是免费版。").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var actions: some View {
        #if DEBUG
        // 调试：-AnyPlayIAPPreview '$6.99' 商店还给不出商品时，按正式版同样的样式画出两个购买按钮（内购审核截图用，按钮不连商店）
        if store.proProduct == nil, let price = UserDefaults.standard.string(forKey: "AnyPlayIAPPreview") {
            HStack(spacing: 20) {
                Button {} label: { Text("解锁 Pro（\(price)）").bold() }
                    .buttonStyle(.borderedProminent)
                Button("免费试用 7 天") {}
            }
        } else {
            liveActions
        }
        #else
        liveActions
        #endif
    }

    @ViewBuilder
    private var liveActions: some View {
        if let product = store.proProduct {
            HStack(spacing: 20) {
                Button {
                    Task { message = text(for: await store.buy(product), restoring: false) }
                } label: {
                    Text("解锁 Pro（\(product.displayPrice)）").bold()
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.busy)

                if let trial = store.trialProduct, !store.entitlement.trialClaimed {
                    Button("免费试用 7 天") {
                        Task { message = text(for: await store.buy(trial), restoring: false) }
                    }
                    .disabled(store.busy)
                }
                if store.busy { ProgressView() }
            }
        } else if store.loadFailed {
            Text("暂时连不上 App Store，请检查网络后重新打开本页。").foregroundStyle(.secondary)
        } else {
            ProgressView()
        }
    }

    private func feature(_ icon: String, _ text: LocalizedStringKey) -> some View {
        Label { Text(text) } icon: { Image(systemName: icon).foregroundStyle(Theme.accent) }
    }

    private func text(for outcome: ProStore.Outcome, restoring: Bool) -> String? {
        switch outcome {
        case .success:
            if store.entitlement.purchased { return String(localized: "已解锁 ACPlay Pro") }
            if store.isPro { return String(localized: "试用已开始，7 天内 Pro 功能全部可用") }
            return restoring ? String(localized: "这个 Apple ID 没有找到 ACPlay Pro 的购买记录") : nil
        case .cancelled: return nil
        case .pending: return String(localized: "购买等待批准（例如需要家长同意），批准后会自动解锁")
        case .failed(let reason): return String(localized: "没有完成：\(reason)")
        }
    }
}
