import Foundation

/// 在家自动找到 NAS 上的 ACPlay 网关并拿到口令，顾客不用手填（11-15 用户：配置要简单）。
/// 向本网段每个地址的网关端口发一个 UDP 查找包——和主机发现一样逐个地址发，不用广播，
/// 免得 iOS 要组播权限。网关只回局域网 / Tailscale 来源（Gateway/acplay_gateway.py discovery_responder）。
enum GatewayDiscovery {
    static let port: UInt16 = 9310
    static let probe = Array("ACPLAY-GATEWAY-DISCOVER".utf8)

    static func find(timeout: TimeInterval = 1.5) async -> GatewayConfig? {
        let addresses = Subnet.localInterfaces().flatMap { Subnet.scanAddresses(ip: $0.ip, mask: $0.mask) }
        guard !addresses.isEmpty else { return nil }
        return await Task.detached(priority: .utility) { sweep(addresses, timeout: timeout) }.value
    }

    /// 网关回包：{"acplay_gateway": 版本, "port": 9310, "token": 口令}
    static func parse(_ data: Data, from address: String) -> GatewayConfig? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["acplay_gateway"] != nil,
              let token = json["token"] as? String, token.count >= 16 else { return nil }
        let port = json["port"] as? Int ?? Int(Self.port)
        return GatewayConfig(address: "\(address):\(port)", token: token)
    }

    private static func sweep(_ addresses: [String], timeout: TimeInterval) -> GatewayConfig? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        for address in addresses {
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            guard inet_pton(AF_INET, address, &addr.sin_addr) == 1 else { continue }
            _ = probe.withUnsafeBytes { bytes in
                withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 1024)
        while Date() < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let waitMs = Int32(max(1, deadline.timeIntervalSinceNow * 1000))
            guard poll(&pfd, 1, waitMs) > 0 else { break }
            var from = sockaddr_in()
            var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &fromLen) }
            }
            guard n > 0 else { continue }
            let ip = Subnet.format(UInt32(bigEndian: from.sin_addr.s_addr))
            if let config = parse(Data(buffer[0..<n]), from: ip) { return config }
        }
        return nil
    }
}
