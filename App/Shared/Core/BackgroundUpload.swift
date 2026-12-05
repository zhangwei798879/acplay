import Foundation
import Network
import UniformTypeIdentifiers

/// 扫码上传背景（第 3 阶段，11-20）：选择页点"扫码上传"，本机在局域网临时开一个上传页，二维码里是
/// http://<本机局域网地址>:<随机端口>/<一次性口令>。手机连同一个 Wi-Fi 扫码，在浏览器里选文件上传，
/// 存成自定义背景（CustomBackground.save）。不经过任何外部服务器；传成功一次、关掉页面或 10 分钟没用就停。
/// 上传页是 Resources/Backgrounds/bg-upload.html（和安卓共用，协议写在文件开头）
@MainActor
final class BackgroundUploadServer: ObservableObject {
    enum State: Equatable {
        case starting
        case waiting(url: String)
        case receiving(progress: Double)
        case done
        case failed(String)
    }

    @Published private(set) var state = State.starting

    private var listener: NWListener?
    /// 二维码里的地址；服务没开好时为 nil
    @Published private(set) var pageURL: String?
    private var timeout: Task<Void, Never>?
    /// 每次开服务都换新口令：旧二维码一律失效
    private var token = ""
    private let queue = DispatchQueue(label: "acplay.background-upload")

    func start() {
        guard listener == nil else { return }
        token = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        state = .starting
        guard let address = Self.lanAddress() else {
            state = .failed(String(localized: "没有连接 Wi-Fi 或有线网络，无法扫码上传"))
            return
        }
        let listener: NWListener
        do { listener = try NWListener(using: .tcp, on: .any) } catch {
            state = .failed(String(localized: "无法开启上传服务：\(error.localizedDescription)"))
            return
        }
        self.listener = listener
        let token = token
        listener.stateUpdateHandler = { [weak self] newState in
            Task { @MainActor in
                guard let self else { return }
                switch newState {
                case .ready:
                    if let port = listener.port {
                        let url = "http://\(address):\(port.rawValue)/\(token)"
                        self.pageURL = url
                        self.state = .waiting(url: url)
                    }
                case .failed(let error):
                    self.state = .failed(String(localized: "无法开启上传服务：\(error.localizedDescription)"))
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            UploadConnection(connection: connection, token: token, queue: self?.queue ?? .global(),
                             progress: { value in Task { @MainActor in self?.state = .receiving(progress: value) } },
                             finished: { error in Task { @MainActor in self?.finish(error) } }).start()
        }
        listener.start(queue: queue)
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(600))
            guard !Task.isCancelled else { return }
            self?.stop()
            self?.state = .failed(String(localized: "已超过 10 分钟，上传已关闭。需要的话重新点\u{201C}扫码上传\u{201D}"))
        }
    }

    /// 关掉服务并收起二维码（服务关了二维码还挂着，手机扫了会打不开，11-20 Apple TV 实测）
    func stop() {
        listener?.cancel()
        listener = nil
        pageURL = nil
        timeout?.cancel()
        timeout = nil
    }

    private func finish(_ error: String?) {
        if error != nil {
            // 失败（太大、格式不对、传到一半断了）在手机上会看到原因，可以重试，服务继续开着
            state = .waiting(url: pageURL ?? "")
            return
        }
        state = .done
        stop()
    }

    /// 本机的局域网 IPv4：优先 Wi-Fi / 有线（en*），跳过回环、蜂窝（pdp_ip*）和代理 / VPN 隧道（utun*、ipsec*）
    nonisolated static func lanAddress() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var candidates: [(name: String, ip: String)] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let addr = entry.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  entry.ifa_flags & UInt32(IFF_UP) != 0, entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            let name = String(cString: entry.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if ip.hasPrefix("169.254.") { continue }
            candidates.append((name, ip))
        }
        return (candidates.first { $0.name == "en0" } ?? candidates.first)?.ip
    }
}

/// 一个 HTTP 连接：只认 GET /<口令>（上传页）和 POST /<口令>/upload（文件原样做请求体），其余 404
private final class UploadConnection {
    private let connection: NWConnection
    private let token: String
    private let queue: DispatchQueue
    private let progress: (Double) -> Void
    private let finished: (String?) -> Void

    private var header = Data()
    private var file: FileHandle?
    private var fileURL: URL?
    private var mime = ""
    private var expected = 0
    private var received = 0
    private var lastReport = 0.0

    init(connection: NWConnection, token: String, queue: DispatchQueue,
         progress: @escaping (Double) -> Void, finished: @escaping (String?) -> Void) {
        self.connection = connection
        self.token = token
        self.queue = queue
        self.progress = progress
        self.finished = finished
    }

    func start() {
        connection.start(queue: queue)
        readHeader()
    }

    private func readHeader() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, done, error in
            if let data { header.append(data) }
            if let end = header.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: header[..<end.lowerBound], as: UTF8.self)
                let rest = header[end.upperBound...]
                route(head, body: Data(rest))
            } else if done || error != nil || header.count > 32 * 1024 {
                connection.cancel()
            } else {
                readHeader()
            }
        }
    }

    private func route(_ head: String, body: Data) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2 else { return reply(400, json: ["error": "bad request"]) }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let method = String(parts[0])
        let path = String(parts[1])
        if method == "GET", path == "/\(token)" || path == "/\(token)/" {
            guard let url = Bundle.main.url(forResource: "bg-upload", withExtension: "html"),
                  let page = try? Data(contentsOf: url) else { return reply(500, json: ["error": "page missing"]) }
            return send(200, type: "text/html; charset=utf-8", body: page)
        }
        guard method == "POST", path == "/\(token)/upload" else { return reply(404, json: ["error": "not found"]) }
        expected = Int(headers["content-length"] ?? "") ?? 0
        guard expected > 0 else { return reply(411, json: ["error": "length required"]) }
        guard expected <= CustomBackground.maxBytes else { return reply(413, json: ["error": "file too large (50 MB max)"]) }
        mime = headers["content-type"] ?? ""
        let name = (headers["x-file-name"] ?? "").removingPercentEncoding ?? ""
        let ext = UTType(mimeType: mime)?.preferredFilenameExtension ?? (name as NSString).pathExtension
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(ext.isEmpty ? "bin" : ext)
        guard FileManager.default.createFile(atPath: url.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: url) else { return reply(500, json: ["error": "cannot write"]) }
        fileURL = url
        file = handle
        write(body)
        if received >= expected { complete() } else { readBody() }
    }

    private func readBody() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [self] data, _, done, error in
            if let data { write(data) }
            if received >= expected {
                complete()
            } else if done || error != nil {
                cleanup()
                connection.cancel()
                finished("connection closed")
            } else {
                readBody()
            }
        }
    }

    private func write(_ data: Data) {
        guard !data.isEmpty else { return }
        try? file?.write(contentsOf: data)
        received += data.count
        let value = Double(received) / Double(max(expected, 1))
        if value - lastReport >= 0.02 || received >= expected {
            lastReport = value
            progress(min(value, 1))
        }
    }

    private func complete() {
        try? file?.close()
        file = nil
        guard let url = fileURL else { return }
        let type = UTType(mimeType: mime) ?? UTType(filenameExtension: url.pathExtension) ?? .data
        // 在主线程保存：首页和选择页靠 UserDefaults（@AppStorage）刷新
        DispatchQueue.main.async { [self] in
            var message: String?
            do { try CustomBackground.save(from: url, type: type) } catch {
                message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            }
            try? FileManager.default.removeItem(at: url)
            queue.async { [self] in
                if let message { reply(415, json: ["error": message]) } else { reply(200, json: ["ok": true]) }
                finished(message)
            }
        }
    }

    private func cleanup() {
        try? file?.close()
        file = nil
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
    }

    private func reply(_ status: Int, json: [String: Any]) {
        let body = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
        send(status, type: "application/json", body: body)
    }

    private func send(_ status: Int, type: String, body: Data) {
        let reason = [200: "OK", 400: "Bad Request", 404: "Not Found", 411: "Length Required", 413: "Payload Too Large",
                      415: "Unsupported Media Type", 500: "Internal Server Error"][status] ?? "OK"
        var response = Data("HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { [connection] _ in connection.cancel() })
    }
}
