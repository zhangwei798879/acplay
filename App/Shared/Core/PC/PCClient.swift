import Foundation
import Security

/// 本机作为 Moonlight 客户端的身份：自签证书 + 私钥 + 16 位十六进制 uniqueid，首次使用时生成，存钥匙串。
/// 同一台设备连所有 PC 都用这一个身份（与 Moonlight 官方客户端一致）。
struct PCIdentity {
    let certPEM: String
    let keyPEM: String
    let uniqueID: String

    private static let certKey = "pc-client-cert"
    private static let keyKey = "pc-client-key"
    private static let idKey = "pc-client-uniqueid"

    static func loadOrCreate(secrets: SecretStore = KeychainStore()) -> PCIdentity? {
        if let cert = secrets.read(certKey).flatMap({ String(data: $0, encoding: .utf8) }),
           let key = secrets.read(keyKey).flatMap({ String(data: $0, encoding: .utf8) }),
           let id = secrets.read(idKey).flatMap({ String(data: $0, encoding: .utf8) }) {
            return PCIdentity(certPEM: cert, keyPEM: key, uniqueID: id)
        }
        var certPtr: UnsafeMutablePointer<CChar>?
        var keyPtr: UnsafeMutablePointer<CChar>?
        guard ml_generate_identity(&certPtr, &keyPtr), let certPtr, let keyPtr else { return nil }
        defer { ml_free(certPtr); ml_free(keyPtr) }
        let identity = PCIdentity(certPEM: String(cString: certPtr), keyPEM: String(cString: keyPtr),
                                  uniqueID: PCCrypto.randomBytes(8).hex)
        secrets.write(Data(identity.certPEM.utf8), for: certKey)
        secrets.write(Data(identity.keyPEM.utf8), for: keyKey)
        secrets.write(Data(identity.uniqueID.utf8), for: idKey)
        return identity
    }

    /// 给 URLSession 做 TLS 客户端证书
    func secIdentity() -> SecIdentity? {
        let password = "anyplay"
        var der: UnsafeMutablePointer<UInt8>?
        var len = 0
        guard ml_make_pkcs12(certPEM, keyPEM, password, &der, &len), let der else { return nil }
        defer { ml_free(der) }
        let data = Data(bytes: der, count: len)
        var items: CFArray?
        var options: [String: Any] = [kSecImportExportPassphrase as String: password]
        // macOS 默认会把导入的私钥存进登录钥匙串，之后每次用都弹授权框（实测）；iOS/tvOS 本来就只在内存里
        if #available(macOS 15, iOS 18, tvOS 18, *) { options[kSecImportToMemoryOnly as String] = true }
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess, let first = (items as? [[String: Any]])?.first,
              let identity = first[kSecImportItemIdentity as String] else {
            Log.core.error("pkcs12 import failed: \(status)")
            return nil
        }
        return (identity as! SecIdentity)
    }
}

/// OpenSSL 工具的 Swift 包装
enum PCCrypto {
    static func randomBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        _ = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        return data
    }

    static func sha256(_ data: Data) -> Data {
        var out = [UInt8](repeating: 0, count: 32)
        data.withUnsafeBytes { ml_sha256($0.bindMemory(to: UInt8.self).baseAddress, data.count, &out) }
        return Data(out)
    }

    static func sha1(_ data: Data) -> Data {
        var out = [UInt8](repeating: 0, count: 20)
        data.withUnsafeBytes { ml_sha1($0.bindMemory(to: UInt8.self).baseAddress, data.count, &out) }
        return Data(out)
    }

    static func aes(_ encrypt: Bool, key: Data, _ data: Data) -> Data? {
        var out = [UInt8](repeating: 0, count: data.count)
        let ok = key.withUnsafeBytes { k in
            data.withUnsafeBytes { d in
                ml_aes128_ecb(encrypt, k.bindMemory(to: UInt8.self).baseAddress, d.bindMemory(to: UInt8.self).baseAddress, data.count, &out)
            }
        }
        return ok ? Data(out) : nil
    }

    static func sign(_ data: Data, keyPEM: String) -> Data? {
        var out = [UInt8](repeating: 0, count: 512)
        var len = 0
        let ok = data.withUnsafeBytes { ml_sign_sha256(keyPEM, $0.bindMemory(to: UInt8.self).baseAddress, data.count, &out, &len) }
        return ok ? Data(out.prefix(len)) : nil
    }

    static func verify(_ data: Data, signature: Data, certPEM: String) -> Bool {
        data.withUnsafeBytes { d in
            signature.withUnsafeBytes { s in
                ml_verify_sha256(certPEM, d.bindMemory(to: UInt8.self).baseAddress, data.count,
                                 s.bindMemory(to: UInt8.self).baseAddress, signature.count)
            }
        }
    }

    static func certSignature(_ certPEM: String) -> Data? {
        var out = [UInt8](repeating: 0, count: 512)
        var len = 0
        return ml_cert_signature(certPEM, &out, &len) ? Data(out.prefix(len)) : nil
    }

    static func der(fromPEM pem: String) -> Data? {
        var der: UnsafeMutablePointer<UInt8>?
        var len = 0
        guard ml_pem_to_der(pem, &der, &len), let der else { return nil }
        defer { ml_free(der) }
        return Data(bytes: der, count: len)
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }

    init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}

/// Sunshine / GeForce Experience 的 HTTP 接口（Moonlight 协议）
final class PCClient: NSObject, URLSessionDelegate {
    static let httpPort = 47989
    static let httpsPort = 47984

    struct ServerInfo: Equatable {
        var hostname: String
        var uniqueID: String
        var mac: String
        var appVersion: String          // 例如 "7.1.431.-1"，配对和串流按大版本区分
        var gfeVersion: String
        var state: String               // SUNSHINE_SERVER_FREE / ..._BUSY
        var paired: Bool
        var currentGame: Int
        var codecModeSupport: Int
        var httpsPort: Int

        var majorVersion: Int { Int(appVersion.split(separator: ".").first ?? "") ?? 0 }
        var busy: Bool { state.hasSuffix("_BUSY") }
    }

    struct App: Equatable, Identifiable {
        var id: Int
        var title: String
        var hdrSupported: Bool
    }

    enum Failure: Error, Equatable {
        case http(Int), badResponse, declined, busy, wrongPIN, certificate, crypto
    }

    let address: String
    private let identity: PCIdentity
    /// 配对时拿到的服务器证书；之后的 HTTPS 只信任这一张
    var pinnedServerCertDER: Data?
    /// 没有固定证书时接受任意服务器证书并记下（只用来问"还认不认我"，见 checkStillPaired）
    private var trustOnFirstUse = false
    private(set) var seenServerCertDER: Data?
    private lazy var session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)

    init(address: String, identity: PCIdentity, pinnedServerCertDER: Data? = nil) {
        self.address = address
        self.identity = identity
        self.pinnedServerCertDER = pinnedServerCertDER
    }

    private var hostPart: String { address.contains(":") ? "[\(address)]" : address }

    // MARK: 查询

    func serverInfo(https: Bool = false, timeout: TimeInterval = 10) async throws -> ServerInfo {
        let xml = try await get("serverinfo", https: https, query: [:], timeout: timeout)
        guard let info = Self.parseServerInfo(xml) else { throw Failure.badResponse }
        return info
    }

    /// 用本机证书走 HTTPS 问一次：电脑如果还认这台设备，返回它的证书（PEM），可以直接免配对
    func checkStillPaired() async -> String? {
        if pinnedServerCertDER == nil { trustOnFirstUse = true }
        guard let info = try? await serverInfo(https: true), info.paired,
              let der = pinnedServerCertDER ?? seenServerCertDER else { return nil }
        let body = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN CERTIFICATE-----\n\(body)\n-----END CERTIFICATE-----\n"
    }

    func appList() async throws -> [App] {
        Self.parseAppList(try await get("applist", https: true, query: [:]))
    }

    // MARK: 配对（用户在 PC 的 Sunshine 网页里输入 App 显示的 4 位 PIN）

    func pair(pin: String, deviceName: String, serverMajorVersion: Int) async throws -> (serverCertPEM: String, serverCertDER: Data) {
        let salt = PCCrypto.randomBytes(16)
        let saltedPIN = salt + Data(pin.utf8)
        let common = ["devicename": deviceName, "updateState": "1"]

        // 第 1 步：交换证书。Sunshine 会在这里等用户在网页里输入 PIN，可能等很久
        let step1 = try await get("pair", https: false, query: common.merging(
            ["phrase": "getservercert", "salt": salt.hex, "clientcert": Data(identity.certPEM.utf8).hex]) { $1 }, timeout: 120)
        guard Self.isPaired(step1) else { throw Failure.declined }
        guard let plainCertHex = Self.tag("plaincert", in: step1), let certData = Data(hex: plainCertHex),
              let serverCertPEM = String(data: certData, encoding: .utf8),
              let serverCertDER = PCCrypto.der(fromPEM: serverCertPEM) else { throw Failure.busy }
        pinnedServerCertDER = serverCertDER

        let sha256 = serverMajorVersion >= 7
        let hash: (Data) -> Data = { sha256 ? PCCrypto.sha256($0) : PCCrypto.sha1($0) }
        let hashLength = sha256 ? 32 : 20
        let aesKey = hash(saltedPIN).prefix(16)

        // 第 2 步：客户端挑战
        let challenge = PCCrypto.randomBytes(16)
        guard let encChallenge = PCCrypto.aes(true, key: aesKey, challenge) else { throw Failure.crypto }
        let step2 = try await get("pair", https: false, query: common.merging(["clientchallenge": encChallenge.hex]) { $1 })
        guard Self.isPaired(step2), let respHex = Self.tag("challengeresponse", in: step2), let enc = Data(hex: respHex),
              let dec = PCCrypto.aes(false, key: aesKey, enc), dec.count >= hashLength + 16 else { throw Failure.declined }
        let serverResponse = dec.prefix(hashLength)
        let serverChallenge = dec.subdata(in: hashLength..<(hashLength + 16))

        // 第 3 步：回应服务器挑战
        let clientSecret = PCCrypto.randomBytes(16)
        guard let clientCertSig = PCCrypto.certSignature(identity.certPEM) else { throw Failure.crypto }
        var padded = hash(serverChallenge + clientCertSig + clientSecret)
        padded.append(Data(count: 32 - padded.count))
        guard let encResponse = PCCrypto.aes(true, key: aesKey, padded) else { throw Failure.crypto }
        let step3 = try await get("pair", https: false, query: common.merging(["serverchallengeresp": encResponse.hex]) { $1 })
        guard Self.isPaired(step3), let secretHex = Self.tag("pairingsecret", in: step3),
              let serverPairing = Data(hex: secretHex), serverPairing.count > 16 else { throw Failure.declined }
        let serverSecret = serverPairing.prefix(16)
        let serverSignature = serverPairing.dropFirst(16)
        guard PCCrypto.verify(Data(serverSecret), signature: Data(serverSignature), certPEM: serverCertPEM) else {
            throw Failure.certificate
        }
        guard let serverCertSig = PCCrypto.certSignature(serverCertPEM),
              hash(challenge + serverCertSig + serverSecret) == serverResponse else {
            throw Failure.wrongPIN
        }

        // 第 4 步：发出客户端密钥和签名
        guard let signature = PCCrypto.sign(clientSecret, keyPEM: identity.keyPEM) else { throw Failure.crypto }
        let step4 = try await get("pair", https: false, query: common.merging(["clientpairingsecret": (clientSecret + signature).hex]) { $1 })
        guard Self.isPaired(step4) else { throw Failure.declined }

        // 第 5 步：经 HTTPS 确认（双方证书都要对）
        let step5 = try await get("pair", https: true, query: common.merging(["phrase": "pairchallenge"]) { $1 })
        guard Self.isPaired(step5) else { throw Failure.declined }
        return (serverCertPEM, serverCertDER)
    }

    func unpair() async {
        _ = try? await get("unpair", https: false, query: [:])
    }

    // MARK: 启动 / 结束游戏

    struct LaunchResult {
        var sessionURL: String?
    }

    /// verb："launch"（新开）或 "resume"（主机上已有游戏在跑时）
    func launch(verb: String, appID: Int, width: Int, height: Int, fps: Int,
                riKey: Data, riKeyID: Int32, hdr: Bool) async throws -> LaunchResult {
        var query: [String: String] = [
            "appid": "\(appID)",
            "mode": "\(width)x\(height)x\(fps)",
            "additionalStates": "1",
            "sops": "1",
            "rikey": riKey.hex,
            "rikeyid": "\(riKeyID)",
            "localAudioPlayMode": "0",
            "surroundAudioInfo": "196610",   // 立体声：声道数 2 | (声道掩码 0x3 << 16)
            "remoteControllersBitmap": "1",
            "gcmap": "1",
            "gcpersist": "0",
        ]
        if hdr { query["hdrMode"] = "1"; query["clientHdrCapVersion"] = "0" }
        let xml = try await get(verb, https: true, query: query, timeout: 30)
        guard Self.tag(verb == "launch" ? "gamesession" : "resume", in: xml) != "0" else { throw Failure.declined }
        return LaunchResult(sessionURL: Self.tag("sessionUrl0", in: xml))
    }

    func quitApp() async {
        _ = try? await get("cancel", https: true, query: [:])
    }

    // MARK: HTTP

    private func get(_ path: String, https: Bool, query: [String: String], timeout: TimeInterval = 10) async throws -> String {
        var components = URLComponents()
        components.scheme = https ? "https" : "http"
        components.host = address
        components.port = https ? Self.httpsPort : Self.httpPort
        components.path = "/" + path
        components.queryItems = ([URLQueryItem(name: "uniqueid", value: identity.uniqueID),
                                  URLQueryItem(name: "uuid", value: UUID().uuidString)]
                                 + query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) })
        guard let url = components.url else { throw Failure.badResponse }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Failure.http(status) }
        let xml = String(decoding: data, as: UTF8.self)
        if let code = Self.attribute("status_code", in: xml), code != "200" {
            Log.core.error("pc \(path, privacy: .public) status \(code, privacy: .public)")
            throw Failure.http(Int(code) ?? 0)
        }
        return xml
    }

    // 客户端证书 + 服务器证书固定
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodClientCertificate:
            if let id = identity.secIdentity() {
                completionHandler(.useCredential, URLCredential(identity: id, certificates: nil, persistence: .forSession))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        case NSURLAuthenticationMethodServerTrust:
            if pinnedServerCertDER == nil, trustOnFirstUse, let trust = challenge.protectionSpace.serverTrust,
               let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first {
                seenServerCertDER = SecCertificateCopyData(leaf) as Data
                completionHandler(.useCredential, URLCredential(trust: trust))
                return
            }
            guard let trust = challenge.protectionSpace.serverTrust,
                  let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
                  let pinned = pinnedServerCertDER, SecCertificateCopyData(leaf) as Data == pinned else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            completionHandler(.useCredential, URLCredential(trust: trust))
        default:
            completionHandler(.performDefaultHandling, nil)
        }
    }

    // MARK: XML（返回很简单，用最小的解析）

    static func tag(_ name: String, in xml: String) -> String? {
        guard let open = xml.range(of: "<\(name)>"), let close = xml.range(of: "</\(name)>", range: open.upperBound..<xml.endIndex) else { return nil }
        return String(xml[open.upperBound..<close.lowerBound])
    }

    static func attribute(_ name: String, in xml: String) -> String? {
        guard let start = xml.range(of: "\(name)=\"") else { return nil }
        guard let end = xml.range(of: "\"", range: start.upperBound..<xml.endIndex) else { return nil }
        return String(xml[start.upperBound..<end.lowerBound])
    }

    static func isPaired(_ xml: String) -> Bool { tag("paired", in: xml) == "1" }

    static func parseServerInfo(_ xml: String) -> ServerInfo? {
        guard let uniqueID = tag("uniqueid", in: xml) else { return nil }
        return ServerInfo(
            hostname: tag("hostname", in: xml) ?? "PC",
            uniqueID: uniqueID,
            mac: tag("mac", in: xml) ?? "",
            appVersion: tag("appversion", in: xml) ?? "",
            gfeVersion: tag("GfeVersion", in: xml) ?? "",
            state: tag("state", in: xml) ?? "",
            paired: tag("PairStatus", in: xml) == "1",
            currentGame: Int(tag("currentgame", in: xml) ?? "") ?? 0,
            codecModeSupport: Int(tag("ServerCodecModeSupport", in: xml) ?? "") ?? 0,
            httpsPort: Int(tag("HttpsPort", in: xml) ?? "") ?? httpsPort)
    }

    static func parseAppList(_ xml: String) -> [App] {
        xml.components(separatedBy: "<App>").dropFirst().compactMap { chunk in
            guard let id = tag("ID", in: chunk).flatMap(Int.init), let title = tag("AppTitle", in: chunk) else { return nil }
            return App(id: id, title: title, hdrSupported: tag("IsHdrSupported", in: chunk) == "1")
        }
    }
}
