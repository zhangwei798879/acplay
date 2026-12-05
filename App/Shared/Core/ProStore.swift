import Foundation
import StoreKit

/// ACPlay Pro（11-20，方案见 release/PRICING.md、release/CODE_CHANGES_FOR_LAUNCH.md 第 4、5、13 项）：
/// 免费下载；Pro 一次性买断（非消耗型 com.zhangwei.acplay.pro，iPhone / iPad / Apple TV / Mac 通用，开家人共享）；
/// 另有价格为 0 的 7 天试用（非消耗型 com.zhangwei.acplay.trial7，指南 3.1.1 要求命名"7-day Trial"），
/// 领取后 7 天内 Pro 全开，到期回到免费版，同一 Apple ID 只能领一次（交易已存在就不再提供）。
/// 免费版：PS 串流最高 720p、30 帧，PS5 不用 HEVC；1080p、60 帧、HEVC 和电脑串流要 Pro（11-20 上架对话按
/// release/PRICING.md 表格定）。试用期间全部解锁。手柄、震动、按键映射等都免费。
enum ProProduct {
    static let pro = "com.zhangwei.acplay.pro"
    static let trial = "com.zhangwei.acplay.trial7"
    static let trialDays = 7
    /// 免费版画质上限
    static let freeMaxHeight = 720
    static let freeMaxFPS = 30
}

/// 从交易记录算出当前权益（纯函数，单元测试用）
struct ProEntitlement: Equatable {
    var purchased = false
    /// 领过试用时的到期时间（不管是否已过期）；没领过为 nil
    var trialEnds: Date?

    func unlocked(now: Date) -> Bool { purchased || (trialEnds.map { now < $0 } ?? false) }
    var trialClaimed: Bool { trialEnds != nil }

    struct Record {
        let productID: String
        let purchaseDate: Date
        let revoked: Bool
    }

    static func evaluate(_ records: [Record]) -> ProEntitlement {
        var result = ProEntitlement()
        for r in records where !r.revoked {
            switch r.productID {
            case ProProduct.pro:
                result.purchased = true
            case ProProduct.trial:
                let ends = r.purchaseDate.addingTimeInterval(TimeInterval(ProProduct.trialDays * 24 * 3600))
                result.trialEnds = max(result.trialEnds ?? ends, ends)
            default:
                break
            }
        }
        return result
    }
}

@MainActor
final class ProStore: ObservableObject {
    static let shared = ProStore()

    @Published private(set) var entitlement = ProEntitlement()
    @Published private(set) var proProduct: Product?
    @Published private(set) var trialProduct: Product?
    /// 商店暂时连不上（没网、地区不支持）时为 true，页面上提示稍后再试
    @Published private(set) var loadFailed = false
    @Published private(set) var busy = false

    /// 串流会话在后台线程读（是否允许 1080p / HEVC）；只在主线程写
    nonisolated(unsafe) private(set) static var unlockedSnapshot = false

    private var updates: Task<Void, Never>?
    private var expiryTimer: Task<Void, Never>?

    var isPro: Bool { entitlement.unlocked(now: Date()) }
    /// 免费版的画质上限；Pro 不限（由主机设置决定）
    var maxHeight: Int { isPro ? .max : ProProduct.freeMaxHeight }
    var maxFPS: Int { isPro ? .max : ProProduct.freeMaxFPS }

    private init() {}

    /// App 启动时调用：读已有权益、拉商品信息、监听新交易（家人共享、其他设备买的、退款）
    func start() {
        guard updates == nil else { return }
        #if DEBUG
        // 调试：-AnyPlayPro YES 当作已购买（截图、测串流用，不经过商店）
        if UserDefaults.standard.bool(forKey: "AnyPlayPro") { apply(ProEntitlement(purchased: true)) }
        #endif
        updates = Task {
            for await result in Transaction.updates {
                if case .verified(let transaction) = result { await transaction.finish() }
                await refresh()
            }
        }
        Task {
            await refresh()
            await loadProducts()
        }
    }

    func refresh() async {
        var records: [ProEntitlement.Record] = []
        for await result in Transaction.currentEntitlements {
            guard case .verified(let t) = result else { continue }
            records.append(.init(productID: t.productID, purchaseDate: t.purchaseDate, revoked: t.revocationDate != nil))
        }
        var value = ProEntitlement.evaluate(records)
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "AnyPlayPro") { value.purchased = true }
        #endif
        apply(value)
    }

    private func apply(_ value: ProEntitlement) {
        entitlement = value
        Self.unlockedSnapshot = value.unlocked(now: Date())
        // 试用到期那一刻自动回到免费版
        expiryTimer?.cancel()
        if !value.purchased, let ends = value.trialEnds, ends > Date() {
            expiryTimer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(ends.timeIntervalSinceNow + 1))
                guard !Task.isCancelled else { return }
                self?.objectWillChange.send()
                Self.unlockedSnapshot = self?.isPro ?? false
            }
        }
    }

    func loadProducts() async {
        do {
            let products = try await Product.products(for: [ProProduct.pro, ProProduct.trial])
            proProduct = products.first { $0.id == ProProduct.pro }
            trialProduct = products.first { $0.id == ProProduct.trial }
            loadFailed = proProduct == nil
        } catch {
            Log.core.error("store products failed: \(String(describing: error), privacy: .public)")
            loadFailed = true
        }
    }

    enum Outcome: Equatable { case success, cancelled, pending, failed(String) }

    func buy(_ product: Product) async -> Outcome {
        busy = true
        defer { busy = false }
        do {
            switch try await product.purchase() {
            case .success(let result):
                guard case .verified(let transaction) = result else { return .failed(String(localized: "购买校验失败，请稍后再试")) }
                await transaction.finish()
                await refresh()
                return .success
            case .userCancelled:
                return .cancelled
            case .pending:
                return .pending
            @unknown default:
                return .failed(String(localized: "购买没有完成，请稍后再试"))
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// 恢复购买：向 App Store 同步一次（会要求登录 Apple ID），再重新读权益
    func restore() async -> Outcome {
        busy = true
        defer { busy = false }
        do {
            try await AppStore.sync()
            await refresh()
            return .success
        } catch StoreKitError.userCancelled {
            return .cancelled
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
