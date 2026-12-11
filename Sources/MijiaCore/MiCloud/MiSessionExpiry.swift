import Foundation

public enum MiSessionExpiryState: Equatable, Sendable {
    case valid
    case expiringSoon(expiresAt: Date)
    case expired
}

public enum MiSessionExpiryPolicy {
    public static let warningLeadTime: TimeInterval = 3 * 24 * 60 * 60

    /// Use the server's declared expiry. Legacy and undated sessions remain valid until rejected.
    public static func state(expiresAt: Date?, now: Date) -> MiSessionExpiryState {
        guard let expiresAt else { return .valid }
        if now >= expiresAt { return .expired }
        return expiresAt.timeIntervalSince(now) <= warningLeadTime ? .expiringSoon(expiresAt: expiresAt) : .valid
    }
}

extension MiSession {
    func expiryState(at now: Date = Date()) -> MiSessionExpiryState {
        MiSessionExpiryPolicy.state(expiresAt: expiresAt, now: now)
    }
}
