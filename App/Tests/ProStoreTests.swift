import StoreKit
import StoreKitTest
import XCTest
@testable import AnyPlay

/// ACPlay Pro 权益（11-20）：规则用纯函数测；购买、试用、退款用本地 StoreKit 配置（App/StoreKit/ACPlay.storekit）走一遍
final class ProStoreTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func days(_ n: Double) -> Date { now.addingTimeInterval(n * 24 * 3600) }

    func testFreeByDefault() {
        let e = ProEntitlement.evaluate([])
        XCTAssertFalse(e.unlocked(now: now))
        XCTAssertFalse(e.trialClaimed)
    }

    func testPurchasedUnlocksForever() {
        let e = ProEntitlement.evaluate([.init(productID: ProProduct.pro, purchaseDate: days(-400), revoked: false)])
        XCTAssertTrue(e.unlocked(now: now))
    }

    func testTrialLastsSevenDays() {
        let e = ProEntitlement.evaluate([.init(productID: ProProduct.trial, purchaseDate: days(-6), revoked: false)])
        XCTAssertTrue(e.unlocked(now: now))
        XCTAssertTrue(e.trialClaimed)
        XCTAssertEqual(e.trialEnds, days(1))
        XCTAssertFalse(e.unlocked(now: days(1.01)))
    }

    func testExpiredTrialStaysClaimed() {
        let e = ProEntitlement.evaluate([.init(productID: ProProduct.trial, purchaseDate: days(-8), revoked: false)])
        XCTAssertFalse(e.unlocked(now: now))
        XCTAssertTrue(e.trialClaimed, "到期后不能再领")
    }

    func testRevokedPurchaseDoesNotUnlock() {
        let e = ProEntitlement.evaluate([.init(productID: ProProduct.pro, purchaseDate: days(-1), revoked: true)])
        XCTAssertFalse(e.unlocked(now: now))
    }

    func testUnknownProductIgnored() {
        let e = ProEntitlement.evaluate([.init(productID: "com.other.thing", purchaseDate: days(-1), revoked: false)])
        XCTAssertEqual(e, ProEntitlement())
    }

    /// 本地商店完整走一遍：商品能读到（价格 $6.99 / 试用 0）→ 领试用 → 买 Pro → 退款后回到免费版。
    /// 每一步限时 20 秒，卡住时直接指出是哪一步
    /// 11-20：配置文件缺 appPolicies 字段时，SKTestSession 读不到商品，早先还出现过测试宿主卡死；补上后 3 秒跑完
    @MainActor
    func testStoreFlowWithLocalConfiguration() async throws {
        let config = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("StoreKit/ACPlay.storekit")
        let session = try SKTestSession(contentsOf: config)
        session.disableDialogs = true
        session.clearTransactions()
        let store = ProStore.shared

        try await step("load products") { await store.loadProducts() }
        let pro = try XCTUnwrap(store.proProduct)
        let trial = try XCTUnwrap(store.trialProduct)
        XCTAssertEqual(pro.price, Decimal(string: "6.99"))
        XCTAssertEqual(trial.price, 0)
        XCTAssertEqual(trial.displayName, "7-day Trial")

        try await step("refresh (empty)") { await store.refresh() }
        XCTAssertFalse(store.isPro)

        var outcome = ProStore.Outcome.cancelled
        try await step("buy trial") { outcome = await store.buy(trial) }
        XCTAssertEqual(outcome, .success)
        XCTAssertTrue(store.isPro)
        XCTAssertTrue(store.entitlement.trialClaimed)
        XCTAssertFalse(store.entitlement.purchased)
        XCTAssertEqual(store.maxHeight, .max)
        XCTAssertEqual(store.maxFPS, .max, "试用期间 60 帧可用")

        try await step("buy pro") { outcome = await store.buy(pro) }
        XCTAssertEqual(outcome, .success)
        XCTAssertTrue(store.entitlement.purchased)
        XCTAssertTrue(ProStore.unlockedSnapshot)

        // 退款：撤销两笔交易后回到免费版，画质上限回到 720p
        for transaction in session.allTransactions() {
            try session.refundTransaction(identifier: UInt(transaction.identifier))
        }
        // 退款在 StoreKit 测试环境里是异步生效的：最多等 5 秒
        for _ in 0..<10 where store.isPro {
            try await step("refresh (refunded)") { await store.refresh() }
            if store.isPro { try await Task.sleep(for: .milliseconds(500)) }
        }
        XCTAssertFalse(store.isPro)
        XCTAssertEqual(store.maxHeight, ProProduct.freeMaxHeight)
        XCTAssertEqual(store.maxFPS, 30, "免费版 30 帧")
        XCTAssertFalse(ProStore.unlockedSnapshot)
        session.clearTransactions()
    }

    @MainActor
    private func step(_ name: String, _ work: @escaping @MainActor () async -> Void) async throws {
        let done = expectation(description: name)
        let task = Task { @MainActor in await work(); done.fulfill() }
        await fulfillment(of: [done], timeout: 20)
        task.cancel()
    }
}
