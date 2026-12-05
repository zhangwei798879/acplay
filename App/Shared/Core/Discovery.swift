import Combine
import Foundation
import Network
import os

/// 局域网里找到的一台主机（来自发现回应）
struct DiscoveredHost: Equatable, Identifiable {
    var id: String { hostID }
    var hostID: String       // 大写十六进制 MAC
    var address: String
    var name: String
    var firmware: String
    var ps5: Bool
    var standby: Bool
    var target: Int32
    var lastSeen: Date

    /// 发现回应里的系统版本 "09008031" → "9.00"，"13020001" → "13.02"（玩家很关心固件版本）
    var firmwareVersion: String? {
        guard firmware.count >= 4, let major = Int(firmware.prefix(2)) else { return nil }
        return "\(major).\(firmware.dropFirst(2).prefix(2))"
    }
}

/// 本机所在网段的扫描地址
enum Subnet {
    /// ip/mask 为主机字节序。网段大于 /24 时只扫本机所在的 /24，控制在 254 个地址以内
    static func scanAddresses(ip: UInt32, mask: UInt32) -> [String] {
        let effectiveMask = max(mask, 0xFFFF_FF00)
        let network = ip & effectiveMask
        let broadcast = network | ~effectiveMask
        guard broadcast > network + 1 else { return [] }
        return (network + 1 ..< broadcast).map(format)
    }

    static func format(_ ip: UInt32) -> String {
        "\(ip >> 24 & 0xFF).\(ip >> 16 & 0xFF).\(ip >> 8 & 0xFF).\(ip & 0xFF)"
    }

    /// 私有地址（10/8、172.16/12、192.168/16）才扫，避免误扫公网
    static func isPrivate(_ ip: UInt32) -> Bool {
        ip >> 24 == 10 || ip >> 20 == 0xAC1 || ip >> 16 == 0xC0A8
    }

    /// 已启用的局域网 IPv4 接口；排除回环、点对点隧道（Tailscale 的 utun 等）和蜂窝
    static func localInterfaces() -> [(ip: UInt32, mask: UInt32)] {
        var result: [(UInt32, UInt32)] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        let skipped = ["lo", "utun", "ipsec", "awdl", "llw", "pdp_ip", "gif", "stf", "anpi", "ap"]
        for ifa in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ifa.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0,
                  flags & IFF_LOOPBACK == 0, flags & IFF_POINTOPOINT == 0,
                  let addr = ifa.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  let netmask = ifa.pointee.ifa_netmask else { continue }
            let name = String(cString: ifa.pointee.ifa_name)
            if skipped.contains(where: { name.hasPrefix($0) }) { continue }
            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let mask = netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            if isPrivate(ip) { result.append((ip, mask)) }
        }
        return result
    }
}

/// 周期扫描本网段，维护在线主机列表。超过 expiry 没回应的主机移除（视为离线）。
@MainActor
final class DiscoveryService: ObservableObject {
    @Published private(set) var hosts: [String: DiscoveredHost] = [:]
    /// 第一轮扫描结束前，首页显示"查找中"而不是"离线"
    @Published private(set) var firstScanDone = false
    /// 调试用：最近一次扫描用了哪些网卡、扫了多少地址、找到几台（DEBUG 版首页显示）
    @Published private(set) var lastScanInfo = ""
    /// 一台都没找到、且发包报 "No route to host"：iOS/macOS 上几乎都是没给"本地网络"权限
    @Published private(set) var localNetworkBlocked = false

    static let interval: TimeInterval = 5
    static let expiry: TimeInterval = 12

    /// 额外要探测的地址（已配对主机的地址，可能不在本网段）
    var extraAddresses: () -> [String] = { [] }

    private var loop: Task<Void, Never>?

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.scanOnce()
                try? await Task.sleep(for: .seconds(Self.interval))
            }
        }
    }

    #if DEBUG
    /// 排查用：用 Network 框架向一个地址发一个 PS4 发现包，看系统是否放行、能否收到回应
    @Published private(set) var nwProbeResult = ""

    func nwProbe(_ address: String) {
        let connection = NWConnection(host: .init(address), port: 987, using: .udp)
        nwProbeResult = "NW 探测 \(address)…"
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                switch state {
                case .ready:
                    connection.send(content: Data("SRCH * HTTP/1.1\ndevice-discovery-protocol-version:00020020\n".utf8),
                                    completion: .contentProcessed { error in
                        Task { @MainActor in self?.nwProbeResult = "NW 发送：\(error.map { "\($0)" } ?? "成功")" }
                    })
                    connection.receiveMessage { data, _, _, error in
                        Task { @MainActor in
                            self?.nwProbeResult += "；回应：\(data.map { "\($0.count) 字节" } ?? (error.map { "\($0)" } ?? "无"))"
                            connection.cancel()
                        }
                    }
                case .waiting(let error), .failed(let error):
                    self?.nwProbeResult = "NW 连接：\(error)"
                default:
                    break
                }
            }
        }
        connection.start(queue: .main)
    }
    #endif

    func stop() {
        loop?.cancel()
        loop = nil
    }

    private var primed = false

    func scanOnce() async {
        #if DEBUG
        if let demo = DemoMode.discovered {
            hosts = Dictionary(uniqueKeysWithValues: demo.map { ($0.hostID, $0) })
            firstScanDone = true
            return
        }
        #endif
        let interfaces = Subnet.localInterfaces()
        if !primed, let first = interfaces.first {
            primed = true
            await Self.primeLocalNetwork(Subnet.format((first.ip & first.mask) | 1))
        }
        var addresses = interfaces.flatMap { Subnet.scanAddresses(ip: $0.ip, mask: $0.mask) }
        addresses += extraAddresses().filter { !addresses.contains($0) }
        let found = await Self.scan(addresses)
        let sendError = Log.lastDiscoverySendError.withLock { error in
            defer { error = nil }   // 每轮重新判断
            return error
        }
        lastScanInfo = "网卡 " + (interfaces.isEmpty ? "无" : interfaces.map { "\(Subnet.format($0.ip))/\(Subnet.format($0.mask))" }.joined(separator: ", "))
            + "，扫描 \(addresses.count) 个地址，找到 \(found.count) 台"
            + (sendError.map { "；最近发送错误：\($0)" } ?? "；发送无错误")
        if !firstScanDone {
            let nets = interfaces.map { "\(Subnet.format($0.ip))/\(Subnet.format($0.mask))" }.joined(separator: ", ")
            Log.core.info("discovery first scan: interfaces [\(nets, privacy: .public)] addresses=\(addresses.count) found=\(found.count)")
        }
        localNetworkBlocked = found.isEmpty && (sendError?.contains("No route to host") ?? false)
        hosts = Self.merge(current: hosts, results: found, now: Date(), expiry: Self.expiry)
        firstScanDone = true
    }

    /// iPhone 实测（10-29）：本地网络权限是开着的，但 chiaki 的 BSD socket 发包一直报 "No route to host"；
    /// 用 Network 框架向局域网发过一次包之后，BSD socket 立刻放行。所以第一次扫描前先这样"敲一下门"。
    /// 目标是本网段 .1（通常是路由器），端口 987；不关心有没有回应，最多等 1 秒。
    private nonisolated static func primeLocalNetwork(_ address: String) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let connection = NWConnection(host: .init(address), port: 987, using: .udp)
            let finished = OSAllocatedUnfairLock(initialState: false)
            let finish = {
                guard finished.withLock({ done in defer { done = true }; return !done }) else { return }
                connection.cancel()
                continuation.resume()
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.send(content: Data([0]), completion: .contentProcessed { _ in finish() })
                case .failed, .waiting, .cancelled:
                    finish()
                default:
                    break
                }
            }
            connection.start(queue: DispatchQueue(label: "anyplay.prime"))
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { finish() }
        }
    }

    /// 合并一轮结果：新回应覆盖旧值（地址、待机状态可能变），过期的移除
    nonisolated static func merge(current: [String: DiscoveredHost], results: [DiscoveredHost],
                                  now: Date, expiry: TimeInterval) -> [String: DiscoveredHost] {
        var merged = current.filter { now.timeIntervalSince($0.value.lastSeen) < expiry }
        for host in results { merged[host.hostID] = host }
        return merged
    }

    private nonisolated static func scan(_ addresses: [String]) async -> [DiscoveredHost] {
        guard !addresses.isEmpty else { return [] }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                final class Collector { let lock = NSLock(); var hosts: [String: DiscoveredHost] = [:] }
                let collector = Collector()
                let ctx = Unmanaged.passUnretained(collector).toOpaque()
                withArrayOfCStrings(addresses) { pointers in
                    _ = ap_discover_scan(pointers, Int32(addresses.count), 2, 700, { result, ctx in
                        guard let result, let ctx else { return }
                        let r = result.pointee
                        let host = DiscoveredHost(
                            hostID: Pairing.string(from: r.host_id).uppercased(),
                            address: Pairing.string(from: r.address),
                            name: Pairing.string(from: r.name),
                            firmware: Pairing.string(from: r.firmware),
                            ps5: r.ps5, standby: r.standby, target: r.target, lastSeen: Date())
                        guard !host.hostID.isEmpty else { return }
                        let collector = Unmanaged<Collector>.fromOpaque(ctx).takeUnretainedValue()
                        collector.lock.lock()
                        collector.hosts[host.hostID] = host
                        collector.lock.unlock()
                    }, ctx)
                }
                continuation.resume(returning: Array(collector.hosts.values))
            }
        }
    }
}

/// 把 [String] 临时转成 C 的 const char *const * 数组
func withArrayOfCStrings<R>(_ strings: [String], _ body: (UnsafePointer<UnsafePointer<CChar>?>) -> R) -> R {
    let duplicated = strings.map { strdup($0) }
    defer { duplicated.forEach { free($0) } }
    let pointers = duplicated.map { UnsafePointer($0) }
    return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
}
