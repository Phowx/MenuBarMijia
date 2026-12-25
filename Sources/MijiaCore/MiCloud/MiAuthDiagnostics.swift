import Foundation

/// Only allow known events and numeric status codes. Never store arbitrary server text or URLs.
public struct MiAuthDiagnostic: Identifiable, Sendable, Codable {
    public let id: UUID
    public let date: Date
    public let event: Event

    public enum Event: Equatable, Sendable, Codable {
        case bridgeCheck, scheduled, scheduleEnabled, scheduleDisabled, schedulePaused
        case session(Date?), manual, automatic, probe, unavailable, verifying, saved, unsaved
        case failed, expired, rejected, invalid, network, retry(Int), http(Int), upgrade, cancelled
        case qrStart, qrWaiting, qrTimeout, qrRetry(Int), qrConfirmed, qrComplete, qrExpired, qrCancelled, qrFailed

        public var message: String {
            switch self {
            case .session(let expiry):
                guard let expiry else { return L10n.tr("米家未提供授权到期时间", "Xiaomi did not provide an expiry date") }
                let date = expiry.formatted(date: .abbreviated, time: .standard)
                return L10n.tr("授权到期时间：\(date)", "Sign-in expiry: \(date)")
            case .scheduled: return L10n.tr("开始主动续期", "Scheduled renewal started")
            case .scheduleEnabled: return L10n.tr("已开启每 5 天主动续期", "Scheduled renewal enabled every 5 days")
            case .scheduleDisabled: return L10n.tr("已关闭主动续期", "Scheduled renewal disabled")
            case .schedulePaused: return L10n.tr("主动续期已暂停，请检查授权或客户端版本", "Scheduled renewal paused. Check sign-in or client version")
            case .manual: return L10n.tr("开始手动续期", "Manual renewal started")
            case .automatic: return L10n.tr("授权已失效，开始自动续期", "Session expired. Renewing automatically")
            case .bridgeCheck: return L10n.tr("桥接连续收到 HTTP 426，正在核实", "Checking repeated HTTP 426 responses from the bridge")
            case .probe: return L10n.tr("HTTP 426，尝试续期一次", "HTTP 426. Trying renewal once")
            case .unavailable: return L10n.tr("HTTP 426，缺少续期凭据", "HTTP 426. No renewal credential")
            case .verifying: return L10n.tr("正在读取设备列表以验证新授权", "Verifying new session with the device list")
            case .saved: return L10n.tr("续期成功，新授权已保存", "Renewed and saved the new session")
            case .unsaved: return L10n.tr("新授权已生效，但未能保存到钥匙串", "New session active but not saved to Keychain")
            case .failed: return L10n.tr("续期失败，已保留原授权", "Renewal failed. Previous session retained")
            case .expired: return L10n.tr("米家登录已过期，请重新扫码", "Xiaomi Home session expired; please scan again")
            case .rejected: return L10n.tr("续期被拒绝，请重新扫码", "Renewal rejected. Please scan again")
            case .invalid: return L10n.tr("未取得有效的新授权", "No valid replacement session received")
            case .network: return L10n.tr("网络请求失败", "Network request failed")
            case .retry(let seconds): return L10n.tr("\(seconds) 秒后重试续期", "Retrying renewal in \(seconds)s")
            case .http(let status): return "HTTP \(status)"
            case .upgrade: return L10n.tr("HTTP 426，服务要求升级通信协议", "HTTP 426. Protocol upgrade required")
            case .cancelled: return L10n.tr("已取消续期", "Renewal cancelled")
            case .qrStart: return L10n.tr("正在获取小米登录二维码…", "Fetching Xiaomi QR code…")
            case .qrWaiting: return L10n.tr("已获取二维码，等待手机确认", "QR code ready. Waiting for phone confirmation")
            case .qrTimeout: return L10n.tr("轮询超时，继续等待扫码", "Poll timed out. Still waiting for scan")
            case .qrRetry(let code): return L10n.tr("扫码轮询 HTTP \(code)，正在重试", "QR poll HTTP \(code). Retrying")
            case .qrConfirmed: return L10n.tr("已收到扫码确认，正在登录…", "Scan confirmed. Signing in…")
            case .qrComplete: return L10n.tr("扫码成功，已获取授权", "QR sign-in succeeded")
            case .qrExpired: return L10n.tr("二维码已过期，请重新获取", "QR code expired; please refresh")
            case .qrCancelled: return L10n.tr("已取消扫码", "QR sign-in cancelled")
            case .qrFailed: return L10n.tr("扫码登录失败", "QR sign-in failed")
            }
        }
    }
}

extension HomeStore {
    private static let retention: TimeInterval = 30 * 86400
    private static let diagnosticsKey = "mi.auth.diagnostics.v1"

    func restoreMiAuthDiagnostics() {
        guard let data = userDefaults.data(forKey: Self.diagnosticsKey),
              let entries = try? JSONDecoder().decode([MiAuthDiagnostic].self, from: data) else { return }
        miAuthDiagnostics = entries
        pruneMiAuthDiagnostics()
    }

    func pruneMiAuthDiagnostics(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-Self.retention)
        let before = miAuthDiagnostics.count
        miAuthDiagnostics.removeAll { $0.date <= cutoff }
        if before != miAuthDiagnostics.count { persistMiAuthDiagnostics() }
        scheduleDiagnosticExpiry()
    }

    private func scheduleDiagnosticExpiry() {
        miDiagnosticsExpiryTask?.cancel()
        miDiagnosticsExpiryTask = nil
        guard let oldest = miAuthDiagnostics.map(\.date).min() else { return }
        let delay = max(1, oldest.addingTimeInterval(Self.retention).timeIntervalSinceNow)
        miDiagnosticsExpiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.pruneMiAuthDiagnostics()
        }
    }

    private func persistMiAuthDiagnostics() {
        userDefaults.set(try? JSONEncoder().encode(miAuthDiagnostics), forKey: Self.diagnosticsKey)
    }

    public func recordMiAuth(_ event: MiAuthDiagnostic.Event) {
        let now = Date()
        let cutoff = now.addingTimeInterval(-Self.retention)
        miAuthDiagnostics.removeAll { $0.date <= cutoff }
        miAuthDiagnostics.insert(MiAuthDiagnostic(id: UUID(), date: now, event: event), at: 0)
        persistMiAuthDiagnostics()
        if miDiagnosticsExpiryTask == nil { scheduleDiagnosticExpiry() }
    }

    public func clearMiAuthDiagnostics() {
        miDiagnosticsExpiryTask?.cancel()
        miDiagnosticsExpiryTask = nil
        miAuthDiagnostics.removeAll()
        userDefaults.removeObject(forKey: Self.diagnosticsKey)
    }

    func recordRenewalFailure(_ error: Error) {
        switch error {
        case MiSessionRenewalError.rejected, MiCloudError.sessionExpired: recordMiAuth(.rejected)
        case MiSessionRenewalError.invalidResponse: recordMiAuth(.invalid)
        case MiCloudError.http(let code): recordMiAuth(.http(code))
        case MiCloudError.upgradeRequired: recordMiAuth(.upgrade)
        case is URLError: recordMiAuth(.network)
        default: break
        }
    }
}
