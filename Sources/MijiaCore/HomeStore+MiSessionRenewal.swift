import Foundation
import os

private let sessionLog = Logger(subsystem: "com.jryang1997.MenuBarMijia", category: "MiSession")

extension HomeStore {
    func cancelMiSessionRenewal() {
        bridgeRefreshTask?.cancel()
        bridgeRefreshTask = nil
        miScheduledCandidate = nil
        miScheduleTask?.cancel()
        miScheduleTask = nil
        if miSessionProbeTask != nil || miSessionRenewalTask != nil { recordMiAuth(.cancelled) }
        miSessionProbeTask?.cancel()
        miSessionProbeTask = nil
        miSessionRenewalTask?.cancel()
        miSessionRenewalTask = nil
        miSessionRenewalRetryDelay?.cancel()
        miSessionRenewalRetryDelay = nil
    }

    public var hasMiRenewalCredential: Bool {
        activeMiSession?.renewalToken.flatMap(MiAccountLogin.validRenewalToken) != nil
    }

    public var isMiRenewing: Bool {
        miSessionProbeTask != nil || (miSessionRenewalTask != nil && connectionIssue?.recovery != .retryRenewal)
    }

    public func renewMiSessionNow() {
        guard homeBackend == .xiaomiCloud, let previous = activeMiSession,
              hasMiRenewalCredential, !isMiRenewing else { return }
        recordMiAuth(.manual)
        if let delay = miSessionRenewalRetryDelay {
            // Reuse any rotated credential already waiting for verification.
            markMiSessionRenewing()
            delay.cancel()
            return
        }
        startOneShotRenewal(previous)
    }

    // An ambiguous 426 is not proof of expiry. Leave ordinary polling active and
    // never erase credentials or replay a write if this single attempt fails.
    func probeMiSessionOnce() {
        guard homeBackend == .xiaomiCloud, let previous = activeMiSession,
              !didProbeMiSession, miSessionProbeTask == nil, miSessionRenewalTask == nil else { return }
        didProbeMiSession = true
        guard hasMiRenewalCredential else {
            recordMiAuth(.unavailable)
            sessionLog.notice("HTTP 426: renewal credential unavailable")
            return
        }
        sessionLog.notice("HTTP 426: checking a replacement session")
        recordMiAuth(.probe)
        startOneShotRenewal(previous)
    }

    func startOneShotRenewal(_ previous: MiSession, scheduled: Bool = false) {
        miSessionProbeTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                // The account service may have rotated passToken before verification failed.
                // Retry the read with the already issued candidate, never persist it unverified.
                let candidate: MiSession
                if let pending = self.miScheduledCandidate, pending.expiresAt.map({ $0 > Date() }) ?? true {
                    candidate = pending
                } else {
                    candidate = try await self.replacementSession(for: previous)
                    if scheduled && self.miRenewalPlan.enabled { self.miScheduledCandidate = candidate }
                }
                try await self.verifyAndInstall(candidate, replacing: previous)
            } catch {
                guard !Task.isCancelled else { return }
                self.miSessionProbeTask = nil
                if (error as? MiCloudError) == .sessionExpired || (error as? MiCloudError) == .upgradeRequired {
                    self.miScheduledCandidate = nil
                }
                self.recordRenewalFailure(error)
                self.recordMiAuth(.failed)
                if scheduled {
                    self.handleScheduledFailure(error, previous: previous)
                } else {
                    self.scheduleMiRenewal()
                }
                sessionLog.error("Session check failed, retaining saved credentials")
            }
        }
    }

    private func replacementSession(for previous: MiSession) async throws -> MiSession {
        let renewed = try await renewMiSession(previous)
        try Task.checkCancellation()
        guard renewed.userId == previous.userId, renewed.region == previous.region,
              !renewed.serviceToken.isEmpty, renewed.serviceToken != previous.serviceToken,
              renewed.expiresAt.map({ $0 > Date() }) ?? true else {
            throw MiSessionRenewalError.invalidResponse
        }
        return renewed
    }

    private func verifyAndInstall(_ renewed: MiSession, replacing previous: MiSession) async throws {
        recordMiAuth(.verifying)
        _ = try await cloudAPIFactory(renewed).deviceList()
        try Task.checkCancellation()
        guard activeMiSession == previous, homeBackend == .xiaomiCloud else { throw CancellationError() }
        miSessionProbeTask = nil
        miSessionRenewalTask = nil
        let saved = saveActiveMiSession(renewed)
        recordMiAuth(saved ? .saved : .unsaved)
        sessionLog.notice("Replacement verified, persisted: \(saved, privacy: .public)")
        eventTask?.cancel()
        shutdownCurrentProvider()
        provider = makeMiCloudProvider()
        startListening()
    }

    /// The provider stops using the old service token before reporting expiry.
    func beginMiSessionRenewal() -> Bool {
        guard homeBackend == .xiaomiCloud, let session = activeMiSession, session.renewalToken != nil else {
            return false
        }
        miSessionProbeTask?.cancel()
        miSessionProbeTask = nil
        if miSessionRenewalTask != nil { return true }
        miScheduleTask?.cancel()
        miScheduleTask = nil
        miScheduledCandidate = nil
        recordMiAuth(.automatic)
        markMiSessionRenewing()
        miSessionRenewalTask = Task { [weak self] in
            await self?.keepRenewingMiSession(session)
        }
        return true
    }

    private func markMiSessionRenewing() {
        connectionStatus = .connecting
        connectionIssue = ConnectionIssue(
            message: L10n.tr("正在续期米家授权…", "Renewing Xiaomi Home sign-in…"),
            recovery: .renewingSession
        )
    }

    private func keepRenewingMiSession(_ previous: MiSession) async {
        var delay = 30
        var candidate: MiSession?
        while !Task.isCancelled {
            markMiSessionRenewing()
            do {
                let renewed: MiSession
                if let candidate {
                    renewed = candidate
                } else {
                    renewed = try await replacementSession(for: previous)
                    // Xiaomi can also issue a new passToken. Keep it while retrying a transient cloud check.
                    candidate = renewed
                }

                // Verify the replacement before persisting it or sharing it with the bridge.
                try await verifyAndInstall(renewed, replacing: previous)
                return
            } catch {
                guard !Task.isCancelled, activeMiSession == previous else { return }
                recordRenewalFailure(error)
                if case MiSessionRenewalError.rejected = error {
                    sessionLog.notice("Renewal rejected by account service")
                    requireMiRescan(previous)
                    return
                }
                if (error as? MiCloudError) == .sessionExpired {
                    requireMiRescan(previous)
                    return
                }
                let issue = ConnectionIssue(
                    message: L10n.tr("暂时无法续期米家授权，稍后会自动重试。", "Xiaomi Home sign-in could not renew. It will retry shortly."),
                    recovery: .retryRenewal
                )
                connectionIssue = issue
                connectionStatus = .disconnected(issue.message)
                sessionLog.notice("Session verification retry in \(delay, privacy: .public) seconds")
                recordMiAuth(.retry(delay))
                let seconds = delay
                let wait = Task<Void, Never> { _ = try? await Task.sleep(for: .seconds(seconds)) }
                miSessionRenewalRetryDelay = wait
                await wait.value
                guard !Task.isCancelled else { return }
                miSessionRenewalRetryDelay = nil
                delay = min(delay * 2, 300)
            }
        }
    }

    private func requireMiRescan(_ previous: MiSession) {
        miSessionRenewalTask = nil
        var session = previous
        session.renewalToken = nil
        activeMiSession = session
        if pendingMiSession != nil {
            pendingMiSession = session
        } else {
            // Leave the service-session cache intact. Discard only the credential rejected by Xiaomi.
            MiSessionStore.save(session, defaults: userDefaults, vault: credentialVault)
        }
        let issue = ConnectionIssue(error: MiCloudError.sessionExpired)
        connectionIssue = issue
        connectionStatus = .disconnected(issue.message)
    }
}
