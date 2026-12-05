import Foundation

/// 配对（注册）：主机地址 + PSN Account ID（8 字节）+ 主机屏幕上的 8 位 PIN。
enum Pairing {
    enum Failure: Error {
        case badAddress, badAccountID, badPIN, startFailed, rejected, canceled

        /// 说人话（说明书 1.5 节），原始信息只进日志
        var message: String {
            switch self {
            case .badAddress: return String(localized: "主机地址格式不对，应类似 192.168.1.20")
            case .badAccountID: return String(localized: "Account ID 不对：应为 base64 格式，解码后 8 个字节")
            case .badPIN: return String(localized: "PIN 应为主机屏幕上显示的 8 位数字")
            case .startFailed: return String(localized: "无法开始配对，请检查网络后重试")
            case .rejected: return String(localized: "主机拒绝了配对：请确认 PIN 没有过期，并且选的是主机上当前登录的用户")
            case .canceled: return String(localized: "配对已取消")
            }
        }
    }

    struct Probe {
        var found: Bool
        var standby: Bool
        var ps5: Bool
        var target: Int32
        var name: String
        var firmware: String
        var hostID: String
        var titleID: String
        var titleName: String
    }

    /// 单播探测主机（阻塞，后台线程调用）。先按 PS4 端口试，再按 PS5 端口试。
    static func probe(address: String) -> Probe? {
        for ps5 in [false, true] {
            var r = APDiscoveryResult()
            if ap_discover(address, ps5, 2500, &r) {
                return Probe(found: true, standby: r.standby, ps5: r.ps5, target: r.target,
                             name: string(from: r.name), firmware: string(from: r.firmware),
                             hostID: string(from: r.host_id).uppercased(),
                             titleID: string(from: r.running_title_id), titleName: string(from: r.running_title_name))
            }
        }
        return nil
    }

    static func validate(address: String, accountID: String, pin: String) -> Result<(Data, UInt32), Failure> {
        guard isValidAddress(address) else { return .failure(.badAddress) }
        guard let account = parseAccountID(accountID) else { return .failure(.badAccountID) }
        guard let pinValue = parsePIN(pin) else { return .failure(.badPIN) }
        return .success((account, pinValue))
    }

    static func isValidAddress(_ address: String) -> Bool {
        var addr = in_addr()
        return inet_pton(AF_INET, address.trimmingCharacters(in: .whitespaces), &addr) == 1
    }

    /// base64，解码后 8 字节
    static func parseAccountID(_ text: String) -> Data? {
        guard let data = Data(base64Encoded: text.trimmingCharacters(in: .whitespaces)), data.count == 8 else { return nil }
        return data
    }

    /// 允许中间有空格；必须正好 8 位数字
    static func parsePIN(_ text: String) -> UInt32? {
        let digits = text.filter(\.isNumber)
        guard digits.count == 8, text.allSatisfy({ $0.isNumber || $0.isWhitespace }) else { return nil }
        return UInt32(digits)
    }

    /// 发起注册；回调在主线程
    static func register(address: String, target: Int32, ps5: Bool, name: String,
                         accountID: Data, pin: UInt32,
                         completion: @escaping (Result<RegisteredHost, Failure>) -> Void) {
        final class Box {
            let completion: (Result<RegisteredHost, Failure>) -> Void
            let address: String, ps5: Bool, name: String, accountID: Data
            var regist: OpaquePointer?
            init(_ c: @escaping (Result<RegisteredHost, Failure>) -> Void, _ a: String, _ p: Bool, _ n: String, _ id: Data) {
                completion = c; address = a; ps5 = p; name = n; accountID = id
            }
        }
        let box = Box(completion, address, ps5, name, accountID)
        let ctx = Unmanaged.passRetained(box).toOpaque()
        let account = [UInt8](accountID)

        let regist = ap_regist_start(address, target, account, pin, { result, host, ctx in
            guard let ctx else { return }
            let box = Unmanaged<Box>.fromOpaque(ctx).takeRetainedValue()
            var outcome: Result<RegisteredHost, Failure>
            if result == 0, let host {
                let h = host.pointee
                let nickname = Pairing.string(from: h.nickname)
                let mac = withUnsafeBytes(of: h.server_mac) { $0.map { String(format: "%02X", $0) }.joined() }
                outcome = .success(RegisteredHost(
                    hostID: mac == "000000000000" ? nil : mac,
                    address: box.address,
                    name: nickname.isEmpty ? box.name : nickname,
                    ps5: box.ps5,
                    target: h.target,
                    registKey: withUnsafeBytes(of: h.regist_key) { Data($0) },
                    rpKey: withUnsafeBytes(of: h.rp_key) { Data($0) },
                    accountID: box.accountID))
            } else {
                outcome = .failure(result == 2 ? .canceled : .rejected)
            }
            DispatchQueue.main.async {
                // 回调在 chiaki 的注册线程里，释放必须回到别的线程做
                ap_regist_free(box.regist)
                box.completion(outcome)
            }
        }, ctx)

        if let regist {
            Unmanaged<Box>.fromOpaque(ctx).takeUnretainedValue().regist = regist
        } else {
            Unmanaged<Box>.fromOpaque(ctx).release()
            completion(.failure(.startFailed))
        }
    }

    static func wake(_ host: RegisteredHost) -> Bool {
        var key = [CChar](repeating: 0, count: 16)
        host.registKey.prefix(16).enumerated().forEach { key[$0.offset] = CChar(bitPattern: $0.element) }
        return ap_wakeup(host.address, key, host.ps5)
    }

    static func string<T>(from tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
    }
}
