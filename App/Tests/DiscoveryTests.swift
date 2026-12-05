import XCTest
@testable import AnyPlay

private func ip(_ s: String) -> UInt32 {
    s.split(separator: ".").reduce(0) { $0 << 8 | UInt32($1)! }
}

private func discovered(_ id: String, _ address: String, standby: Bool = false, seen: Date = Date()) -> DiscoveredHost {
    DiscoveredHost(hostID: id, address: address, name: "PS4-\(id)", firmware: "11.00", ps5: false,
                   standby: standby, target: 1000, lastSeen: seen)
}

private func registered(id: String, hostID: String?, address: String) -> RegisteredHost {
    RegisteredHost(id: id, hostID: hostID, address: address, name: "1号机", ps5: false, target: 1000,
                   registKey: Data(count: 16), rpKey: Data(count: 16), accountID: Data(count: 8))
}

final class SubnetTests: XCTestCase {
    func testSlash24() {
        let list = Subnet.scanAddresses(ip: ip("192.168.1.108"), mask: ip("255.255.255.0"))
        XCTAssertEqual(list.count, 254)
        XCTAssertEqual(list.first, "192.168.1.1")
        XCTAssertEqual(list.last, "192.168.1.254")
    }

    func testWiderNetworkLimitedToOwn24() {
        let list = Subnet.scanAddresses(ip: ip("10.1.2.3"), mask: ip("255.255.0.0"))
        XCTAssertEqual(list.count, 254)
        XCTAssertEqual(list.first, "10.1.2.1")
    }

    func testNarrowNetwork() {
        let list = Subnet.scanAddresses(ip: ip("192.168.1.10"), mask: ip("255.255.255.248"))
        XCTAssertEqual(list, (9...14).map { "192.168.1.\($0)" })
    }

    func testPrivateRanges() {
        XCTAssertTrue(Subnet.isPrivate(ip("10.0.0.1")))
        XCTAssertTrue(Subnet.isPrivate(ip("172.20.1.1")))
        XCTAssertTrue(Subnet.isPrivate(ip("192.168.1.1")))
        XCTAssertFalse(Subnet.isPrivate(ip("172.32.0.1")))
        XCTAssertFalse(Subnet.isPrivate(ip("100.64.0.1")))   // Tailscale 地址段，不扫
    }
}

final class DiscoveryMergeTests: XCTestCase {
    func testExpiresStaleAndUpdatesFresh() {
        let now = Date()
        let current = ["A": discovered("A", "192.168.1.2", seen: now.addingTimeInterval(-20)),
                       "B": discovered("B", "192.168.1.3", seen: now.addingTimeInterval(-3))]
        let merged = DiscoveryService.merge(current: current, results: [discovered("B", "192.168.1.9", standby: true, seen: now)],
                                            now: now, expiry: 12)
        XCTAssertNil(merged["A"])
        XCTAssertEqual(merged["B"]?.address, "192.168.1.9")
        XCTAssertEqual(merged["B"]?.standby, true)
    }
}

final class HostCardsTests: XCTestCase {
    func testStatusesAndOrdering() {
        let regs = [registered(id: "r1", hostID: "AA", address: "192.168.1.221"),
                    registered(id: "r2", hostID: "BB", address: "192.168.1.222")]
        let found = [discovered("AA", "192.168.1.221", standby: true), discovered("CC", "192.168.1.5")]

        let searching = HostCards.build(registered: regs, discovered: [], firstScanDone: false)
        XCTAssertEqual(searching.map(\.status), [.searching, .searching])

        let cards = HostCards.build(registered: regs, discovered: found, firstScanDone: true)
        XCTAssertEqual(cards.map(\.id), ["r1", "r2", "discovered-CC"])
        XCTAssertEqual(cards.map(\.status), [.standby, .offline, .online])
        XCTAssertFalse(cards[2].isPaired)
    }

    func testMatchesByMACWhenIPChanged() {
        let regs = [registered(id: "r1", hostID: "AA", address: "192.168.1.221")]
        let cards = HostCards.build(registered: regs, discovered: [discovered("AA", "192.168.1.30")], firstScanDone: true)
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards[0].status, .online)

        let updates = HostCards.recordUpdates(registered: regs, discovered: [discovered("AA", "192.168.1.30")])
        XCTAssertEqual(updates.first?.address, "192.168.1.30")
    }

    /// 阶段 1 的记录没有 MAC：按地址认出后补上 MAC
    func testLegacyRecordGetsMACBackfilled() {
        let regs = [registered(id: "r1", hostID: nil, address: "192.168.1.221")]
        let updates = HostCards.recordUpdates(registered: regs, discovered: [discovered("AA", "192.168.1.221")])
        XCTAssertEqual(updates.first?.hostID, "AA")
        XCTAssertTrue(HostCards.recordUpdates(registered: updates, discovered: [discovered("AA", "192.168.1.221")]).isEmpty)
    }

    /// 不在家：本地发现不到，用网关查到的名字和状态；卡片标记走网关。本地发现到了就以本地为准
    func testGatewayResultUsedWhenNotFoundLocally() {
        let regs = [registered(id: "r1", hostID: "AA", address: "192.168.1.224"),
                    registered(id: "r2", hostID: "BB", address: "192.168.1.223")]
        var fromGateway = discovered("AA", "192.168.1.224", standby: true)
        fromGateway.name = "4号机器"
        let cards = HostCards.build(registered: regs, discovered: [], firstScanDone: true, remote: ["r1": fromGateway])
        XCTAssertEqual(cards.map(\.status), [.standby, .offline])
        XCTAssertEqual(cards[0].name, "4号机器")
        XCTAssertTrue(cards[0].viaGateway)
        XCTAssertFalse(cards[1].viaGateway)

        let atHome = HostCards.build(registered: regs, discovered: [discovered("AA", "192.168.1.224")],
                                     firstScanDone: true, remote: ["r1": fromGateway])
        XCTAssertEqual(atHome[0].status, .online)
        XCTAssertFalse(atHome[0].viaGateway)
    }

    /// 卡片上的固件版本："09008031" → 9.00，"13020001" → 13.02，"11520011" → 11.52
    func testFirmwareVersion() {
        var host = discovered("AA", "192.168.1.221")
        for (raw, shown) in [("09008031", "9.00"), ("13020001", "13.02"), ("11520011", "11.52")] {
            host.firmware = raw
            XCTAssertEqual(host.firmwareVersion, shown)
        }
        host.firmware = ""
        XCTAssertNil(host.firmwareVersion)
    }

    /// 网关自动发现回包：带口令的才认，地址用回包来源 + 网关端口
    func testGatewayDiscoveryReply() {
        let reply = Data(#"{"acplay_gateway":"0.2.0","port":9310,"token":"0123456789abcdef0123"}"#.utf8)
        let config = GatewayDiscovery.parse(reply, from: "192.168.1.20")
        XCTAssertEqual(config?.address, "192.168.1.20:9310")
        XCTAssertEqual(config?.token, "0123456789abcdef0123")
        XCTAssertNil(GatewayDiscovery.parse(Data(#"{"port":9310,"token":"0123456789abcdef0123"}"#.utf8), from: "192.168.1.20"))
        XCTAssertNil(GatewayDiscovery.parse(Data(#"{"acplay_gateway":"0.2.0","token":"short"}"#.utf8), from: "192.168.1.20"))
        XCTAssertNil(GatewayDiscovery.parse(Data("junk".utf8), from: "192.168.1.20"))
    }

    /// 扫码添加网关：生成的链接能原样解析回来（口令里有特殊字符也行），别的链接、短口令不认
    func testGatewayShareURLRoundTrip() {
        let config = GatewayConfig(address: "100.64.0.1:9310", token: "Ab+/=&?中文0123456789xyz")
        XCTAssertTrue(config.shareURL.absoluteString.hasPrefix("acplay://gateway?"))
        XCTAssertEqual(GatewayConfig(shareURL: config.shareURL), config)
        XCTAssertNil(GatewayConfig(shareURL: URL(string: "https://example.com/gateway?address=1.2.3.4&token=0123456789abcdef")!))
        XCTAssertNil(GatewayConfig(shareURL: URL(string: "acplay://gateway?address=1.2.3.4&token=short")!))
        XCTAssertNil(GatewayConfig(shareURL: URL(string: "acplay://gateway?token=0123456789abcdef")!))
    }

    /// 网关填内网/Tailscale 地址：串流连主机内网 IP；填域名/公网 IP：串流连域名（路由器端口转发）
    func testStreamAddressFollowsGatewayKind() {
        func config(_ a: String) -> GatewayConfig { GatewayConfig(address: a, token: "t") }
        XCTAssertEqual(config("192.168.1.10:9310").streamAddress(for: "192.168.1.224"), "192.168.1.224")
        XCTAssertEqual(config("100.64.0.1:9310").streamAddress(for: "192.168.1.224"), "192.168.1.224")
        XCTAssertEqual(config("fnos-2.tailnet.ts.net:9310").streamAddress(for: "192.168.1.224"), "192.168.1.224")
        XCTAssertEqual(config("shop.example.xyz:9310").streamAddress(for: "192.168.1.224"), "shop.example.xyz")
        XCTAssertEqual(config("http://60.27.1.2:9310/").streamAddress(for: "192.168.1.224"), "60.27.1.2")
    }
}
