import Foundation

/// 首页一张主机卡片的数据：已配对主机（可能在线/待机/离线），或发现了但还没配对的主机
struct HostCard: Identifiable, Equatable {
    enum Status: Equatable {
        case searching   // 第一轮扫描还没结束
        case online
        case standby
        case offline
    }

    var id: String
    var name: String
    var status: Status
    var registered: RegisteredHost?
    var discovered: DiscoveredHost?
    /// 状态来自家里的网关（人不在家）：开机、唤醒都要经网关，本地唤醒包到不了
    var viaGateway = false

    var isPaired: Bool { registered != nil }
}

enum HostCards {
    /// 已配对主机在前（保持配对顺序），未配对的发现主机在后（按名字排序）
    /// remote：配了网关时，本地发现不到的已配对主机由网关查到的结果（键：RegisteredHost.id）
    static func build(registered: [RegisteredHost], discovered: [DiscoveredHost], firstScanDone: Bool,
                      remote: [String: DiscoveredHost] = [:]) -> [HostCard] {
        var unmatched = Dictionary(uniqueKeysWithValues: discovered.map { ($0.hostID, $0) })
        var cards: [HostCard] = []
        for host in registered {
            let local = self.match(host, in: discovered)
            if let local { unmatched[local.hostID] = nil }
            let viaGateway = local == nil && remote[host.id] != nil
            let match = local ?? remote[host.id]
            let status: HostCard.Status
            if let match {
                status = match.standby ? .standby : .online
            } else {
                status = firstScanDone ? .offline : .searching
            }
            // 名字：用户起的 > 主机现在报的（主机上改了名会跟着变）> 配对时记下的
            let name = host.alias.flatMap { $0.isEmpty ? nil : $0 } ?? match.flatMap { $0.name.isEmpty ? nil : $0.name } ?? host.name
            cards.append(HostCard(id: host.id, name: name, status: status, registered: host, discovered: match,
                                  viaGateway: viaGateway))
        }
        cards += unmatched.values.sorted { $0.name < $1.name }.map {
            HostCard(id: "discovered-\($0.hostID)", name: $0.name, status: $0.standby ? .standby : .online,
                     registered: nil, discovered: $0)
        }
        return cards
    }

    /// 先按 MAC 认，没有 MAC（阶段 1 的记录）再按地址认
    static func match(_ host: RegisteredHost, in discovered: [DiscoveredHost]) -> DiscoveredHost? {
        if let id = host.hostID?.uppercased(), let byID = discovered.first(where: { $0.hostID == id }) {
            return byID
        }
        return discovered.first { $0.address == host.address }
    }

    /// 发现结果与配对记录不一致时要写回的更新：IP 变了（DHCP），或旧记录补上 MAC
    static func recordUpdates(registered: [RegisteredHost], discovered: [DiscoveredHost]) -> [RegisteredHost] {
        registered.compactMap { host in
            guard let match = match(host, in: discovered) else { return nil }
            var updated = host
            updated.address = match.address
            if updated.hostID == nil { updated.hostID = match.hostID }
            return updated == host ? nil : updated
        }
    }
}
