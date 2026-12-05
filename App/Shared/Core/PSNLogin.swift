import Foundation

/// 正版主机的 PSN Account ID：网页登录 PlayStation Network → 拿到授权码 → 换 access token → 查 user_id。
/// 流程与 chiaki-ng（gui/src/psnaccountid.cpp）一致，用的是 Sony 遥控游玩官方客户端的 client id。
/// 注意：商业发布是否可以沿用这组凭证有法律和审核风险，见 docs/STAGE2_PLAN.md。
enum PSNLogin {
    static let clientID = "ba495a24-818c-472b-b12d-ff231c1b5745"
    static let clientSecret = "mvaiZkRsAsI1IBkY"
    static let redirectURI = "https://remoteplay.dl.playstation.net/remoteplay/redirect"
    static let tokenURL = URL(string: "https://auth.api.sonyentertainmentnetwork.com/2.0/oauth/token")!
    static let scope = "psn:clientapp referenceDataService:countryConfig.read pushNotification:webSocket.desktop.connect sessionManager:remotePlaySession.system.update"

    enum Failure: Error, Equatable {
        case noCode, http(Int), badResponse
    }

    static func loginURL(locale: Locale = .current) -> URL {
        var c = URLComponents(string: "https://auth.api.sonyentertainmentnetwork.com/2.0/oauth/authorize")!
        let lang = locale.language.languageCode?.identifier ?? "en"
        let region = locale.region?.identifier ?? "US"
        c.queryItems = [
            .init(name: "service_entity", value: "urn:service-entity:psn"),
            .init(name: "response_type", value: "code"),
            .init(name: "client_id", value: clientID),
            .init(name: "redirect_uri", value: redirectURI),
            .init(name: "scope", value: scope),
            .init(name: "request_locale", value: "\(lang)_\(region)"),
            .init(name: "ui", value: "pr"),
            .init(name: "service_logo", value: "ps"),
            .init(name: "layout_type", value: "popup"),
            .init(name: "smcid", value: "remoteplay"),
            .init(name: "prompt", value: "always"),
            .init(name: "PlatformPrivacyWs1", value: "minimal"),
        ]
        return c.url!
    }

    /// 登录页最后会跳到 redirectURI?code=...；拦下这个跳转取授权码
    static func authorizationCode(from url: URL) -> String? {
        guard url.absoluteString.hasPrefix(redirectURI),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        return items.first { $0.name == "code" }?.value
    }

    /// user_id（十进制字符串）→ 8 字节小端 → chiaki 用的 Account ID
    static func accountID(fromUserID userID: String) -> Data? {
        guard let value = UInt64(userID) else { return nil }
        return withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    static func fetchAccountID(code: String, session: URLSession = .shared) async throws -> Data {
        let auth = "Basic " + Data("\(clientID):\(clientSecret)".utf8).base64EncodedString()

        var tokenRequest = URLRequest(url: tokenURL)
        tokenRequest.httpMethod = "POST"
        tokenRequest.setValue(auth, forHTTPHeaderField: "Authorization")
        tokenRequest.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        form.queryItems = [
            .init(name: "grant_type", value: "authorization_code"),
            .init(name: "code", value: code),
            .init(name: "scope", value: scope),
            .init(name: "redirect_uri", value: redirectURI),
        ]
        tokenRequest.httpBody = Data((form.percentEncodedQuery ?? "").utf8)
        let token: [String: Any] = try await json(session, tokenRequest)
        guard let accessToken = token["access_token"] as? String else { throw Failure.badResponse }

        var infoRequest = URLRequest(url: tokenURL.appendingPathComponent(accessToken))
        infoRequest.setValue(auth, forHTTPHeaderField: "Authorization")
        let info: [String: Any] = try await json(session, infoRequest)
        guard let userID = info["user_id"] as? String, let id = accountID(fromUserID: userID) else { throw Failure.badResponse }
        return id
    }

    private static func json(_ session: URLSession, _ request: URLRequest) async throws -> [String: Any] {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            Log.core.error("psn request failed: \(status)")
            throw Failure.http(status)
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.badResponse }
        return object
    }
}
