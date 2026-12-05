import Foundation
import Network

/// 破解机（GoldHEN 开启 FTP）上直接读取本地用户和 PSN Account ID，免去手动查询。
/// 路径与偏移来自 10-28 店里实测：
///   /system_data/priv/home/<8 位十六进制>/config.dat 偏移 0x100 的 8 字节 = Account ID（chiaki 直接按原字节 base64）
///   /user/home/<同一目录>/username.dat = 用户名
enum ConsoleAccounts {
    static let ftpPort: UInt16 = 2121

    struct LocalUser: Equatable, Identifiable {
        var id: String { directory }
        var directory: String
        var name: String
        var accountID: Data
    }

    enum Failure: Error, Equatable {
        case ftpUnavailable     // 连不上 2121：不是破解机，或 GoldHEN 没开 FTP
        case noUsers            // 连上了但没读到有效账号（例如账号未激活）
    }

    static func fetchUsers(host: String, timeout: Duration = .seconds(8)) async throws -> [LocalUser] {
        let ftp = FTPClient(host: host, port: ftpPort)
        defer { ftp.close() }
        let abort: @Sendable () -> Void = { ftp.close() }
        do {
            try await withTimeout(timeout, onTimeout: abort) { try await ftp.login() }
        } catch {
            Log.core.info("console ftp unavailable: \(error.localizedDescription, privacy: .public)")
            throw Failure.ftpUnavailable
        }
        var users: [LocalUser] = []
        let listing = try await withTimeout(timeout, onTimeout: abort) { try await ftp.list("/system_data/priv/home") }
        for dir in userDirectories(listing: listing) {
            guard let config = try? await withTimeout(timeout, onTimeout: abort, { try await ftp.retrieve("/system_data/priv/home/\(dir)/config.dat") }),
                  let account = accountID(config: config) else { continue }
            let nameData = try? await withTimeout(timeout, onTimeout: abort) { try await ftp.retrieve("/user/home/\(dir)/username.dat") }
            users.append(LocalUser(directory: dir, name: username(nameData ?? Data()) ?? dir, accountID: account))
        }
        guard !users.isEmpty else { throw Failure.noUsers }
        return users
    }

    /// LIST 输出每行最后一列是目录名；用户目录是 8 位十六进制
    static func userDirectories(listing: String) -> [String] {
        listing.split(whereSeparator: \.isNewline).compactMap { line in
            guard let name = line.split(separator: " ").last.map(String.init),
                  name.count == 8, name.allSatisfy(\.isHexDigit) else { return nil }
            return name
        }
    }

    /// 未激活的账号这 8 字节全为 0
    static func accountID(config: Data) -> Data? {
        guard config.count >= 0x108 else { return nil }
        let id = config.subdata(in: config.startIndex + 0x100 ..< config.startIndex + 0x108)
        return id.contains(where: { $0 != 0 }) ? id : nil
    }

    static func username(_ data: Data) -> String? {
        let trimmed = data.prefix { $0 != 0 }
        let name = String(decoding: trimmed, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }
}

struct TimeoutError: Error {}

/// 超时后先调用 onTimeout（例如关掉连接，让卡在网络回调里的任务结束），再抛 TimeoutError。
/// 任务组要等所有子任务结束才返回，所以不能只靠取消。
func withTimeout<T: Sendable>(_ duration: Duration, onTimeout: @escaping @Sendable () -> Void = {},
                              _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: duration)
            onTimeout()
            throw TimeoutError()
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

/// 只够读文件的最小 FTP 客户端：匿名登录、被动模式、LIST、RETR
final class FTPClient: @unchecked Sendable {
    enum FTPError: Error { case unexpectedReply(String), connectionClosed, badPassiveReply }

    private let host: String
    private let port: UInt16
    private var control: NWConnection?
    private var dataConnection: NWConnection?
    private var buffer = Data()
    private let queue = DispatchQueue(label: "anyplay.ftp")

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    func login() async throws {
        let connection = NWConnection(host: .init(host), port: .init(rawValue: port)!, using: .tcp)
        control = connection
        try await Self.start(connection, on: queue)
        try await expect(reply: 220)
        try await send("USER anonymous")
        let user = try await readReply()
        if user.code == 331 {
            try await send("PASS anonymous@")
            try await expect(reply: 230)
        } else if user.code != 230 {
            throw FTPError.unexpectedReply(user.text)
        }
        try await send("TYPE I")
        try await expect(reply: 200)
    }

    func list(_ path: String) async throws -> String {
        String(decoding: try await transfer("LIST \(path)"), as: UTF8.self)
    }

    func retrieve(_ path: String) async throws -> Data {
        try await transfer("RETR \(path)")
    }

    /// 可以从超时回调里调用：取消连接会让挂起的收发立刻返回错误
    func close() {
        control?.cancel()
        dataConnection?.cancel()
    }

    private func transfer(_ command: String) async throws -> Data {
        try await send("PASV")
        let pasv = try await readReply()
        guard pasv.code == 227, let dataPort = Self.passivePort(pasv.text) else { throw FTPError.badPassiveReply }
        // 用控制连接的地址，不信任回复里的 IP（有的服务器报内部地址）
        let data = NWConnection(host: .init(host), port: .init(rawValue: dataPort)!, using: .tcp)
        dataConnection = data
        try await Self.start(data, on: queue)
        defer { data.cancel() }
        try await send(command)
        let start = try await readReply()
        guard start.code == 150 || start.code == 125 else { throw FTPError.unexpectedReply(start.text) }
        let payload = try await Self.readAll(data)
        try await expect(reply: 226)
        return payload
    }

    /// "227 Entering Passive Mode (192,168,50,221,195,80)" → 195*256+80
    static func passivePort(_ reply: String) -> UInt16? {
        guard let open = reply.firstIndex(of: "("), let close = reply.firstIndex(of: ")") else { return nil }
        let parts = reply[reply.index(after: open)..<close].split(separator: ",").compactMap { UInt16($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 6 else { return nil }
        return parts[4] * 256 + parts[5]
    }

    private func send(_ line: String) async throws {
        guard let control else { throw FTPError.connectionClosed }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            control.send(content: Data((line + "\r\n").utf8), completion: .contentProcessed { error in
                if let error { c.resume(throwing: error) } else { c.resume() }
            })
        }
    }

    private func expect(reply code: Int) async throws {
        let reply = try await readReply()
        guard reply.code == code else { throw FTPError.unexpectedReply(reply.text) }
    }

    /// 读一条完整回复；多行回复以 "NNN " 开头的行结束
    private func readReply() async throws -> (code: Int, text: String) {
        while true {
            if let reply = Self.takeReply(from: &buffer) { return reply }
            guard let control else { throw FTPError.connectionClosed }
            let chunk = try await Self.receive(control)
            guard !chunk.isEmpty else { throw FTPError.connectionClosed }
            buffer.append(chunk)
        }
    }

    /// 按字节找行尾（Swift 字符串里 "\r\n" 是一个字符，不能按 "\n" 切）
    static func takeReply(from buffer: inout Data) -> (code: Int, text: String)? {
        var lineStart = buffer.startIndex
        while let newline = buffer[lineStart...].firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[lineStart..<newline], as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            lineStart = buffer.index(after: newline)
            let chars = Array(line)
            if chars.count >= 4, let code = Int(String(chars[0..<3])), chars[3] == " " {
                buffer.removeSubrange(buffer.startIndex..<lineStart)
                return (code, line)
            }
        }
        return nil
    }

    private static func start(_ connection: NWConnection, on queue: DispatchQueue) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            var resumed = false
            connection.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    c.resume()
                case .failed(let error), .waiting(let error):
                    resumed = true
                    connection.cancel()
                    c.resume(throwing: error)
                case .cancelled:
                    resumed = true
                    c.resume(throwing: FTPError.connectionClosed)
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    private static func receive(_ connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { c in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if let error { c.resume(throwing: error) }
                else { c.resume(returning: data ?? (isComplete ? Data() : Data())) }
            }
        }
    }

    private static func readAll(_ connection: NWConnection) async throws -> Data {
        var result = Data()
        while true {
            let (chunk, done): (Data, Bool) = try await withCheckedThrowingContinuation { c in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                    if let error { c.resume(throwing: error) } else { c.resume(returning: (data ?? Data(), isComplete)) }
                }
            }
            result.append(chunk)
            if done || chunk.isEmpty { return result }
        }
    }
}
