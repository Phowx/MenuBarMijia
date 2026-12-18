import Foundation

/// Timestamps and opt-in only. The account and region are scoped by the existing history hash.
struct MiRenewalPlan: Codable {
    static let interval: TimeInterval = 5 * 24 * 60 * 60
    var enabled = false
    var lastSuccess: Date?
    var nextAttempt: Date?
    var failures = 0

    mutating func setEnabled(_ value: Bool, now: Date) {
        enabled = value
        failures = 0
        nextAttempt = value ? (lastSuccess ?? now).addingTimeInterval(Self.interval) : nil
    }

    mutating func succeeded(at date: Date) {
        lastSuccess = date
        failures = 0
        nextAttempt = enabled ? date.addingTimeInterval(Self.interval) : nil
    }

    mutating func retry(afterFailureAt date: Date) -> Int {
        let delays = [900, 3600, 21600, 86400]
        let delay = delays[min(failures, delays.count - 1)]
        failures = min(failures + 1, delays.count)
        nextAttempt = date.addingTimeInterval(TimeInterval(delay))
        return delay
    }
}

extension HomeStore {
    public var miProactiveRenewalEnabled: Bool { miRenewalPlan.enabled }
    public var miLastAuthorization: Date? { miRenewalPlan.lastSuccess }
    public var miNextRenewal: Date? { hasMiRenewalCredential ? miRenewalPlan.nextAttempt : nil }

    private func planKey(_ session: MiSession) -> String {
        "mi.renewal.v1." + session.historyScopeIdentifier
    }

    func loadMiRenewalPlan(for session: MiSession) -> MiRenewalPlan {
        guard let data = userDefaults.data(forKey: planKey(session)),
              let plan = try? JSONDecoder().decode(MiRenewalPlan.self, from: data) else { return MiRenewalPlan() }
        return plan
    }

    private func persistMiRenewalPlan(for session: MiSession) {
        userDefaults.set(try? JSONEncoder().encode(miRenewalPlan), forKey: planKey(session))
    }

    func noteMiAuthorization(_ session: MiSession, at date: Date = Date()) {
        miRenewalPlan = loadMiRenewalPlan(for: session)
        miRenewalPlan.succeeded(at: date)
        persistMiRenewalPlan(for: session)
    }

    public func setMiProactiveRenewal(_ enabled: Bool) {
        guard let session = activeMiSession, homeBackend == .xiaomiCloud,
              enabled != miRenewalPlan.enabled, !enabled || hasMiRenewalCredential else { return }
        if !enabled { miScheduledCandidate = nil }
        miRenewalPlan.setEnabled(enabled, now: Date())
        persistMiRenewalPlan(for: session)
        recordMiAuth(enabled ? .scheduleEnabled : .scheduleDisabled)
        scheduleMiRenewal()
    }

    func scheduleMiRenewal() {
        miScheduleTask?.cancel()
        miScheduleTask = nil
        guard homeBackend == .xiaomiCloud, miRenewalPlan.enabled, let due = miNextRenewal,
              pendingMiSession == nil, miSessionRenewalTask == nil else { return }
        miScheduleTask = Task { [weak self] in
            // ContinuousClock includes time asleep. Recheck wall time after each wake.
            while !Task.isCancelled {
                let remaining = due.timeIntervalSinceNow
                if remaining <= 0 { break }
                do { try await Task.sleep(for: .seconds(min(remaining, 3600))) }
                catch { return }
            }
            guard !Task.isCancelled else { return }
            self?.runScheduledMiRenewal()
        }
    }

    func runScheduledMiRenewal() {
        guard homeBackend == .xiaomiCloud, let session = activeMiSession,
              session.expiresAt.map({ $0 > Date() }) ?? true,
              miRenewalPlan.enabled, let due = miNextRenewal, due <= Date(),
              pendingMiSession == nil, miSessionRenewalTask == nil, miSessionProbeTask == nil else { return }
        recordMiAuth(.scheduled)
        startOneShotRenewal(session, scheduled: true)
    }

    func handleScheduledFailure(_ error: Error, previous: MiSession) {
        guard miRenewalPlan.enabled, activeMiSession == previous else { return }
        switch error {
        case MiSessionRenewalError.rejected, MiCloudError.sessionExpired, MiCloudError.upgradeRequired:
            miRenewalPlan.nextAttempt = nil
            recordMiAuth(.schedulePaused)
        default:
            let seconds = miRenewalPlan.retry(afterFailureAt: Date())
            recordMiAuth(.retry(seconds))
        }
        persistMiRenewalPlan(for: previous)
        scheduleMiRenewal()
    }
}
