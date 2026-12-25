import Foundation

/// The launch agent needs its own copy of the current service credentials while the app is closed.
struct MiBridgeSessionShare {
    struct Session: Codable, Equatable {
        // A random ID binds a bridge hint to one export without exposing credentials.
        var generation: UUID?
        let scope: String
        let region: String
        var userId: String?
        var serviceToken: String?
        var ssecurity: String?
        var expiresAt: TimeInterval?

        init(_ session: MiSession, generation: UUID = UUID()) {
            self.generation = generation
            scope = session.historyScopeIdentifier
            region = session.region.lowercased()
            userId = session.userId
            serviceToken = session.serviceToken
            ssecurity = session.ssecurity
            expiresAt = session.expiresAt?.timeIntervalSince1970
        }

        mutating func clearCredentials() {
            userId = nil
            serviceToken = nil
            ssecurity = nil
            expiresAt = nil
        }
    }

    enum ShareError: LocalizedError {
        case bridgeUnavailable
        case noSession
        case differentAccount

        var errorDescription: String? {
            switch self {
            case .bridgeUnavailable:
                L10n.tr("请先安装或升级桥接后台。", "Install or upgrade the bridge runtime first.")
            case .noSession:
                L10n.tr("请先在连接设置中扫码登录米家。", "Sign in to Xiaomi Home from Connection Settings first.")
            case .differentAccount:
                L10n.tr("米家账号或区服已改变。请在桥接设置中确认使用当前授权。", "The Xiaomi account or region changed. Confirm sharing the current sign-in in Bridge Settings.")
            }
        }
    }

    static var installed: Self {
        Self(directory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MiHomeKitBridge", isDirectory: true))
    }

    let directory: URL
    var sessionFile: URL { directory.appendingPathComponent("app-cloud-session.json") }
    var isEnabled: Bool { FileManager.default.fileExists(atPath: sessionFile.path) }
    var isAvailable: Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("mi_bridge/shared_session.py").path)
    }

    func enable(with session: MiSession) throws {
        guard isAvailable else { throw ShareError.bridgeUnavailable }
        try write(Session(session))
    }

    func synchronize(with session: MiSession?) throws {
        guard isEnabled else { return }
        var stored = try JSONDecoder().decode(Session.self, from: Data(contentsOf: sessionFile))
        if let session, session.historyScopeIdentifier == stored.scope {
            if let id = stored.generation, stored == Session(session, generation: id) { return }
            try write(Session(session))
            return
        }
        // Keep the binding after sign-out so the bridge does not silently use a legacy session.
        let previous = stored
        stored.clearCredentials()
        if stored != previous { try write(stored) }
        if session != nil { throw ShareError.differentAccount }
    }

    func disable() throws {
        if isEnabled { try FileManager.default.removeItem(at: sessionFile) }
    }

    private func write(_ session: Session) throws {
        let manager = FileManager.default
        let attrs = try manager.attributesOfItem(atPath: directory.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory,
              let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue, mode & 0o077 == 0,
              let owner = (attrs[.ownerAccountID] as? NSNumber)?.uint32Value, owner == getuid() else {
            throw ShareError.bridgeUnavailable
        }
        let staging = directory.appendingPathComponent(".app-session-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }

        let temporary = staging.appendingPathComponent("session.json")
        try JSONEncoder().encode(session).write(to: temporary, options: .withoutOverwriting)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        guard rename(temporary.path, sessionFile.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

extension HomeStore {
    public var canShareMiSessionWithBridge: Bool { MiBridgeSessionShare.installed.isAvailable }
    public var sharesMiSessionWithBridge: Bool { MiBridgeSessionShare.installed.isEnabled }

    public func setMiSessionSharingWithBridge(_ enabled: Bool) throws {
        let share = MiBridgeSessionShare.installed
        if enabled {
            guard let session = activeMiSession, pendingMiSession == nil else {
                throw MiBridgeSessionShare.ShareError.noSession
            }
            try share.enable(with: session)
        } else {
            try share.disable()
        }
        observeBridgeHints(share)
        miBridgeSessionShareError = nil
    }

    func syncMiBridgeSession(_ session: MiSession?) {
        guard !isTestEnvironment else { return }
        do {
            try MiBridgeSessionShare.installed.synchronize(with: session)
            observeBridgeHints(.installed)
            miBridgeSessionShareError = nil
        } catch {
            miBridgeSessionShareError = error.localizedDescription
        }
    }
}
