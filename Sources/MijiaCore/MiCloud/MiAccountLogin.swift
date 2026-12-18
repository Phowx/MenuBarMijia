import CryptoKit
import Foundation
import Security
import os

private let loginLog = Logger(subsystem: "com.jryang1997.MenuBarMijia", category: "MiQRLogin")

public struct QRLoginTicket: Equatable, Sendable {
    public let qrImageURL: URL
    public let loginURL: URL
    public let longPollURL: URL
    public let timeout: TimeInterval

    public init(qrImageURL: URL, loginURL: URL, longPollURL: URL, timeout: TimeInterval) {
        self.qrImageURL = qrImageURL
        self.loginURL = loginURL
        self.longPollURL = longPollURL
        self.timeout = timeout
    }
}

public struct MiSession: Codable, Equatable, Sendable {
    public var userId: String
    public var cUserId: String
    public var ssecurity: String
    public var serviceToken: String
    public var region: String
    public var expiresAt: Date?
    // Codable is the service-session format. Only MiSessionStore's Keychain record includes this credential.
    var renewalToken: String? = nil

    private enum CodingKeys: String, CodingKey {
        case userId, cUserId, ssecurity, serviceToken, region, expiresAt
    }

    public init(userId: String, cUserId: String, ssecurity: String, serviceToken: String, region: String = "cn", expiresAt: Date? = nil) {
        self.userId = userId
        self.cUserId = cUserId
        self.ssecurity = ssecurity
        self.serviceToken = serviceToken
        self.region = region
        self.expiresAt = expiresAt
    }

    /// `12****89` style mask so the UI can show which account is signed in without exposing the full id.
    public var maskedUserId: String {
        guard userId.count > 4 else { return String(repeating: "*", count: userId.count) }
        return "\(userId.prefix(2))****\(userId.suffix(2))"
    }

    /// Stable, non-reversible namespace identifier derived from the active session's region and full
    /// `userId`, so accounts sharing the same `maskedUserId` (e.g. `12345689` vs `12999989`) never
    /// collide while keeping the raw `userId` out of `UserDefaults`.
    public var historyScopeIdentifier: String {
        let normalizedRegion = region.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effectiveRegion = normalizedRegion.isEmpty ? "cn" : normalizedRegion
        let digest = SHA256.hash(data: Data("\(effectiveRegion):\(userId)".utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "mi:\(effectiveRegion):\(hex)"
    }

    public var apiBaseURL: String {
        let r = region.lowercased()
        return r.isEmpty || r == "cn" ? "https://api.io.mi.com/app" : "https://\(r).api.io.mi.com/app"
    }
}

enum MiSessionRenewalError: Error, Equatable {
    case rejected
    case invalidResponse
}

public enum MiLoginError: LocalizedError, Equatable, Sendable {
    case http(Int)
    case badResponse(String)
    case qrExpired
    case missingServiceToken

    public var errorDescription: String? {
        switch self {
        case .http(let code): return L10n.tr("小米账号服务返回 HTTP \(code)", "Xiaomi account service returned HTTP \(code)")
        case .badResponse(let what): return L10n.tr("小米账号服务响应异常：\(what)", "Invalid Xiaomi account response: \(what)")
        case .qrExpired: return L10n.tr("二维码已过期，请重新获取", "QR code expired; please refresh")
        case .missingServiceToken: return L10n.tr("登录成功但未拿到 serviceToken，请重试", "Signed in, but missing serviceToken; please retry")
        }
    }
}

/// Mi account QR login: get ticket → user scans in Mi Home → long-poll → exchange `location` for `serviceToken`.
public struct MiAccountLogin: Sendable {
    private let transport: any MiHTTPTransport
    private let redirectlessTransport: any MiHTTPTransport
    private let region: String
    private let pollRequestTimeout: TimeInterval
    private let onPoll: @MainActor @Sendable (MiAuthDiagnostic.Event) -> Void

    public init(
        transport: any MiHTTPTransport = URLSessionMiTransport(),
        redirectlessTransport: (any MiHTTPTransport)? = nil,
        region: String = "cn",
        pollRequestTimeout: TimeInterval = 60,
        onPoll: @escaping @MainActor @Sendable (MiAuthDiagnostic.Event) -> Void = { _ in }
    ) {
        self.transport = transport
        self.redirectlessTransport = redirectlessTransport ?? URLSessionMiTransport(followRedirects: false)
        self.region = region
        self.pollRequestTimeout = pollRequestTimeout
        self.onPoll = onPoll
    }

    public func start(now: Date = Date()) async throws -> QRLoginTicket {
        // `qs` is deliberately pre-encoded and then encoded again, exactly as the reference client sends it.
        let query = MiCloudCrypto.formURLEncode([
            ("_qrsize", "480"),
            ("qs", "%3Fsid%3Dxiaomiio%26_json%3Dtrue"),
            ("callback", "https://sts.api.io.mi.com/sts"),
            ("_hasLogo", "false"),
            ("sid", "xiaomiio"),
            ("serviceParam", ""),
            ("_locale", "zh_CN"),
            ("_dc", String(Int64(now.timeIntervalSince1970 * 1000))),
        ])
        var req = URLRequest(url: URL(string: "https://account.xiaomi.com/longPolling/loginUrl?\(query)")!)
        req.httpMethod = "GET"
        let (data, http) = try await transport.send(req)
        guard http.statusCode == 200 else { throw MiLoginError.http(http.statusCode) }
        let ticket = try Self.parseTicket(data)
        loginLog.notice("QR ticket received")
        return ticket
    }

    public static func parseTicket(_ data: Data) throws -> QRLoginTicket {
        guard let json = MiResponseText.parseJSON(data) else { throw MiLoginError.badResponse("非 JSON") }
        guard let qr = json["qr"]?.stringValue.flatMap(URL.init(string:)),
              let login = json["loginUrl"]?.stringValue.flatMap(URL.init(string:)),
              let lp = json["lp"]?.stringValue.flatMap(URL.init(string:)) else {
            let code = json["code"]?.idString ?? "?"
            throw MiLoginError.badResponse("缺少二维码字段 (code \(code))")
        }
        let timeout = json["timeout"]?.doubleValue ?? 300
        return QRLoginTicket(qrImageURL: qr, loginURL: login, longPollURL: lp, timeout: timeout)
    }

    /// Long-polls until the QR code is scanned and confirmed, then fetches the service token.
    /// Honors task cancellation (throws `CancellationError`).
    public func waitForScan(
        _ ticket: QRLoginTicket,
        onConfirmed: @MainActor @Sendable () -> Void = {}
    ) async throws -> MiSession {
        defer {
            if Task.isCancelled { loginLog.notice("QR sign-in cancelled") }
        }
        loginLog.notice("QR polling started")
        let deadline = Date().addingTimeInterval(ticket.timeout)
        var transientFailures = 0
        let scanned: ScanResult
        polling: while true {
            try Task.checkCancellation()
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw MiLoginError.qrExpired }
            var req = URLRequest(url: ticket.longPollURL)
            req.timeoutInterval = min(pollRequestTimeout, remaining)
            do {
                let (data, http) = try await transport.send(req)
                try Task.checkCancellation()
                guard Date() < deadline else { throw MiLoginError.qrExpired }
                switch http.statusCode {
                case 200:
                    var result = try Self.parseScanResult(data)
                    if let url = http.url ?? req.url,
                       let cookie = Self.cookie(named: "passToken", in: http, url: url) {
                        result.renewalToken = Self.validRenewalToken(cookie.value) ?? result.renewalToken
                    }
                    scanned = result
                    break polling
                case 410:
                    throw MiLoginError.qrExpired
                case 204, 408:
                    await onPoll(.qrRetry(http.statusCode))
                    transientFailures = 0
                    try await Task.sleep(for: .seconds(min(1, deadline.timeIntervalSinceNow)))
                case 502, 503, 504:
                    transientFailures += 1
                    loginLog.notice("QR poll retryable HTTP \(http.statusCode, privacy: .public)")
                    guard transientFailures < 3 else { throw MiLoginError.http(http.statusCode) }
                    await onPoll(.qrRetry(http.statusCode))
                    try await Task.sleep(for: .seconds(min(1, deadline.timeIntervalSinceNow)))
                default:
                    loginLog.error("QR poll failed HTTP \(http.statusCode, privacy: .public)")
                    throw MiLoginError.http(http.statusCode)
                }
            } catch let error as URLError where error.code == .timedOut {
                try Task.checkCancellation()
                await onPoll(.qrTimeout)
                loginLog.info("QR poll timed out, continuing with the same ticket")
                continue
            }
        }
        try Task.checkCancellation()
        loginLog.notice("QR confirmation received")
        await onConfirmed()
        try Task.checkCancellation()
        let token: TokenExchange
        do {
            token = try await fetchServiceToken(location: scanned.location)
        } catch {
            if !Task.isCancelled { loginLog.error("QR token exchange failed") }
            throw error
        }
        try Task.checkCancellation()
        loginLog.notice("QR token exchange succeeded")
        var session = MiSession(
            userId: scanned.userId,
            cUserId: scanned.cUserId,
            ssecurity: scanned.ssecurity,
            serviceToken: token.value,
            region: region,
            expiresAt: token.expiresAt
        )
        session.renewalToken = token.renewalToken ?? scanned.renewalToken
        return session
    }

    public struct ScanResult: Equatable, Sendable {
        public var userId: String
        public var cUserId: String
        public var ssecurity: String
        public var location: URL
        var renewalToken: String? = nil
    }

    public static func parseScanResult(_ data: Data) throws -> ScanResult {
        guard let json = MiResponseText.parseJSON(data) else { throw MiLoginError.badResponse("非 JSON") }
        guard let userId = json["userId"]?.idString,
              let ssecurity = json["ssecurity"]?.stringValue,
              let location = json["location"]?.stringValue.flatMap(URL.init(string:)) else {
            let code = json["code"]?.idString ?? "?"
            throw MiLoginError.badResponse("扫码结果缺少字段 (code \(code))")
        }
        return ScanResult(
            userId: userId,
            cUserId: json["cUserId"]?.idString ?? "",
            ssecurity: ssecurity,
            location: location,
            renewalToken: json["passToken"]?.stringValue.flatMap(Self.validRenewalToken)
        )
    }

    static func validRenewalToken(_ value: String) -> String? {
        guard !value.isEmpty, value.utf8.allSatisfy({ byte in
            (0x21...0x7E).contains(byte) && ![0x22, 0x2C, 0x3B, 0x5C].contains(byte)
        }) else { return nil }
        return value
    }

    func renew(_ previous: MiSession) async throws -> MiSession {
        guard let passToken = previous.renewalToken.flatMap(Self.validRenewalToken),
              !previous.userId.isEmpty, previous.userId.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw MiSessionRenewalError.rejected
        }
        var request = URLRequest(url: URL(string: "https://account.xiaomi.com/pass/serviceLogin?_json=true&sid=xiaomiio")!)
        request.setValue("userId=\(previous.userId); passToken=\(passToken)", forHTTPHeaderField: "Cookie")
        let (data, response) = try await redirectlessTransport.send(request)
        if [401, 403].contains(response.statusCode) { throw MiSessionRenewalError.rejected }
        guard response.statusCode == 200, let reply = MiResponseText.parseJSON(data) else {
            throw MiSessionRenewalError.invalidResponse
        }
        if let userId = reply["userId"]?.idString, userId != previous.userId {
            throw MiSessionRenewalError.rejected
        }
        let code = Int(reply["code"]?.idString ?? "")
        // A rejected serviceLogin may include a link to the password login page rather than a cloud exchange.
        if code == 70016 || code == 87001 { throw MiSessionRenewalError.rejected }
        guard let location = reply["location"]?.stringValue.flatMap(URL.init(string:)) else {
            if reply["notificationUrl"]?.stringValue?.isEmpty == false
                || reply["captchaUrl"]?.stringValue?.isEmpty == false {
                throw MiSessionRenewalError.rejected
            }
            throw MiSessionRenewalError.invalidResponse
        }
        let token = try await fetchServiceToken(location: location, forRenewalOf: previous.userId)
        let security = token.ssecurity ?? reply["ssecurity"]?.stringValue
        guard let security, let key = Data(base64Encoded: security), !key.isEmpty,
              token.value != previous.serviceToken,
              token.expiresAt.map({ $0 > Date() }) ?? true else { throw MiSessionRenewalError.invalidResponse }

        var session = MiSession(
            userId: previous.userId,
            cUserId: token.cUserId ?? reply["cUserId"]?.idString ?? previous.cUserId,
            ssecurity: security,
            serviceToken: token.value,
            region: previous.region,
            expiresAt: token.expiresAt
        )
        session.renewalToken = token.renewalToken ?? reply["passToken"]?.stringValue.flatMap(Self.validRenewalToken) ?? passToken
        return session
    }

    private struct TokenExchange {
        var value: String
        var expiresAt: Date?
        var renewalToken: String?
        var cUserId: String?
        var ssecurity: String?
    }

    private func fetchServiceToken(location: URL, forRenewalOf userId: String? = nil) async throws -> TokenExchange {
        var url = location
        var renewalToken: String?
        var cUserId: String?
        var ssecurity: String?
        for _ in 0..<5 {
            if userId != nil, !Self.isXiaomiHTTPSURL(url) { throw MiSessionRenewalError.invalidResponse }
            var req = URLRequest(url: url)
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let (_, http) = try await redirectlessTransport.send(req)
            if let userId {
                if [401, 403].contains(http.statusCode) { throw MiSessionRenewalError.rejected }
                if let cookieUserId = Self.cookie(named: "userId", in: http, url: url)?.value, cookieUserId != userId {
                    throw MiSessionRenewalError.rejected
                }
            }
            if let cookie = Self.cookie(named: "passToken", in: http, url: url) {
                renewalToken = Self.validRenewalToken(cookie.value) ?? renewalToken
            }
            cUserId = Self.cookie(named: "cUserId", in: http, url: url)?.value ?? cUserId
            if let extensionPragma = http.value(forHTTPHeaderField: "Extension-Pragma") {
                ssecurity = MiResponseText.parseJSON(Data(extensionPragma.utf8))?["ssecurity"]?.stringValue ?? ssecurity
            }
            if let cookie = Self.serviceTokenCookie(in: http, url: url) {
                return TokenExchange(value: cookie.value, expiresAt: cookie.expiresAt, renewalToken: renewalToken,
                                     cUserId: cUserId, ssecurity: ssecurity)
            }
            guard (300...399).contains(http.statusCode),
                  let next = http.value(forHTTPHeaderField: "Location").flatMap({ URL(string: $0, relativeTo: url) }) else {
                break
            }
            url = next.absoluteURL
        }
        throw MiLoginError.missingServiceToken
    }

    private static func isXiaomiHTTPSURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { return false }
        return host == "mi.com" || host.hasSuffix(".mi.com") || host == "xiaomi.com" || host.hasSuffix(".xiaomi.com")
    }

    private static func cookie(named name: String, in response: HTTPURLResponse, url: URL) -> HTTPCookie? {
        var fields: [String: String] = [:]
        for (k, v) in response.allHeaderFields {
            if let ks = k as? String, let vs = v as? String { fields[ks] = vs }
        }
        return HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
            .first { $0.name == name && !$0.value.isEmpty }
    }

    static func serviceTokenCookie(in response: HTTPURLResponse, url: URL, now: Date = Date()) -> (value: String, expiresAt: Date?)? {
        guard let cookie = cookie(named: "serviceToken", in: response, url: url) else { return nil }
        let expiry = parseSetCookieExpiry(named: cookie.name, in: response, now: now)
        return (cookie.value, expiry ?? cookie.expiresDate)
    }

    // Ported from MenuBarHome #181, including merged Set-Cookie headers with Expires dates.
    static func parseSetCookieExpiry(named name: String, in response: HTTPURLResponse, now: Date = Date()) -> Date? {
        var rawHeaders: [String] = []
        for (k, v) in response.allHeaderFields {
            guard let ks = k as? String, ks.caseInsensitiveCompare("Set-Cookie") == .orderedSame,
                  let vs = v as? String else { continue }
            let separated = vs.replacingOccurrences(of: #",\s*(?=[^;,=\s]+=)"#, with: "\n", options: .regularExpression)
            rawHeaders.append(contentsOf: separated.components(separatedBy: "\n"))
        }
        for header in rawHeaders {
            let parts = header.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard let first = parts.first,
                  let eq = first.firstIndex(of: "="),
                  first[..<eq].trimmingCharacters(in: .whitespaces) == name else {
                continue
            }
            var maxAgeSeconds: Int?
            var expiresDate: Date?
            for attr in parts.dropFirst() {
                guard let attrEq = attr.firstIndex(of: "=") else { continue }
                let attrName = attr[..<attrEq].trimmingCharacters(in: .whitespaces).lowercased()
                let attrVal = attr[attr.index(after: attrEq)...].trimmingCharacters(in: .whitespaces)
                if attrName == "max-age", let secs = Int(attrVal) {
                    maxAgeSeconds = secs
                } else if attrName == "expires", let parsed = parseHTTPDate(String(attrVal)) {
                    expiresDate = parsed
                }
            }
            if let secs = maxAgeSeconds {
                return secs <= 0 ? now : now.addingTimeInterval(TimeInterval(secs))
            }
            if let expiresDate {
                return expiresDate
            }
        }
        return nil
    }

    private static func parseHTTPDate(_ raw: String) -> Date? {
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy",
            "EEE, dd-MMM-yyyy HH:mm:ss zzz"
        ]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in formats {
            formatter.dateFormat = format
            if let date = formatter.date(from: raw) {
                return date
            }
        }
        return nil
    }
}

/// Keychain persistence for `MiSession` (service `com.jryang1997.MenuBarMijia`, account `mi_session`).
/// `.standard` stores the session only in the Keychain (#16); any other suite keeps a test-only copy in
/// `UserDefaults` so store tests never touch the real Keychain.
public enum MiSessionStore {
    static let keychainAccount = "mi_session"
    /// Test seam for non-`.standard` suites. ≤1.0.6 also wrote this key for `.standard`; startup migration moves
    /// that plaintext copy into the Keychain and deletes it (#16).
    public static let fallbackDefaultsKey = "mi_session_fallback_v1"
    /// Legacy flat sessions may contain an account token. They still migrate without it (#27).
    private static let passTokenField = Data("\"passToken\"".utf8)

    private struct KeychainSession: Codable {
        var serviceSession: MiSession
        let renewalToken: String
    }

    public static func load(defaults: UserDefaults = .standard) -> MiSession? {
        try? loadChecked(defaults: defaults)
    }

    public static func loadChecked(defaults: UserDefaults = .standard, vault: CredentialVault? = nil) throws -> MiSession? {
        let data: Data
        if defaults !== UserDefaults.standard, vault == nil {
            guard let saved = defaults.data(forKey: fallbackDefaultsKey) else { return nil }
            data = saved
        } else {
            switch (vault ?? .shared).lookup(keychainAccount) {
            case .value(let saved): data = saved
            case .missing: return nil
            case .unavailable: throw CredentialStoreError.unavailable
            }
        }
        let decoder = JSONDecoder()
        if defaults === UserDefaults.standard || vault != nil,
           let stored = try? decoder.decode(KeychainSession.self, from: data) {
            var session = stored.serviceSession
            session.renewalToken = MiAccountLogin.validRenewalToken(stored.renewalToken)
            return session
        }
        guard let session = try? decoder.decode(MiSession.self, from: data) else {
            throw CredentialStoreError.invalidData
        }
        // A session saved by ≤1.0.6 still carries `passToken`; rewrite it without (#27, ADR-0004).
        if data.range(of: passTokenField) != nil, let stripped = try? JSONEncoder().encode(session) {
            store(stripped, defaults: defaults, vault: vault)
        }
        return session
    }

    @discardableResult
    public static func save(_ session: MiSession, defaults: UserDefaults = .standard, vault: CredentialVault? = nil) -> Bool {
        let encoder = JSONEncoder()
        let data: Data?
        if let token = session.renewalToken, defaults === UserDefaults.standard || vault != nil {
            data = try? encoder.encode(KeychainSession(serviceSession: session, renewalToken: token))
        } else {
            data = try? encoder.encode(session)
        }
        guard let data else { return false }
        return store(data, defaults: defaults, vault: vault)
    }

    @discardableResult
    public static func clear(defaults: UserDefaults = .standard, vault: CredentialVault? = nil) -> Bool {
        if defaults === UserDefaults.standard || vault != nil {
            guard (vault ?? .shared).set(nil, for: keychainAccount) else { return false }
        }
        defaults.removeObject(forKey: fallbackDefaultsKey)
        return true
    }

    /// Re-encodes a ≤1.0.6 `UserDefaults` session for the Keychain, dropping the `passToken` it carried
    /// (#27). Returns nil when the legacy data cannot be decoded.
    static func migratedData(fromLegacyDefaults data: Data) -> Data? {
        guard let session = try? JSONDecoder().decode(MiSession.self, from: data) else { return nil }
        return try? JSONEncoder().encode(session)
    }

    @discardableResult
    private static func store(_ data: Data, defaults: UserDefaults, vault: CredentialVault? = nil) -> Bool {
        guard defaults === UserDefaults.standard || vault != nil else {
            defaults.set(data, forKey: fallbackDefaultsKey)
            return true
        }
        // The vault item itself is `AfterFirstUnlockThisDeviceOnly`, so the session stays off backups.
        let written = KeychainHelper.writeKeychainData(data, account: keychainAccount, vault: vault ?? .shared)
        guard written else { return false }
        // The plaintext mirror is gone (#16): the Keychain is the only store.
        defaults.removeObject(forKey: fallbackDefaultsKey)
        return true
    }
}
