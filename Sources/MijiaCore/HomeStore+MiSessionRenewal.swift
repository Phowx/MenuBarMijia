import Foundation

extension HomeStore {
    func cancelMiSessionRenewal() {
        miSessionRenewalTask?.cancel()
        miSessionRenewalTask = nil
        miSessionRenewalRetryDelay?.cancel()
        miSessionRenewalRetryDelay = nil
    }

    /// The provider stops using the old service token before reporting expiry.
    func beginMiSessionRenewal() -> Bool {
        guard homeBackend == .xiaomiCloud, let session = activeMiSession, session.renewalToken != nil else {
            return false
        }
        if miSessionRenewalTask != nil { return true }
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
                    renewed = try await renewMiSession(previous)
                    try Task.checkCancellation()
                    guard renewed.userId == previous.userId, renewed.region == previous.region,
                          renewed.serviceToken != previous.serviceToken else {
                        throw MiSessionRenewalError.invalidResponse
                    }
                    // Xiaomi can also issue a new passToken. Keep it while retrying a transient cloud check.
                    candidate = renewed
                }

                // Verify the replacement before persisting it or sharing it with the bridge.
                _ = try await cloudAPIFactory(renewed).deviceList()
                guard !Task.isCancelled, activeMiSession == previous else { return }
                miSessionRenewalTask = nil
                saveActiveMiSession(renewed)
                eventTask?.cancel()
                shutdownCurrentProvider()
                provider = makeMiCloudProvider()
                startListening()
                return
            } catch {
                guard !Task.isCancelled, activeMiSession == previous else { return }
                if case MiSessionRenewalError.rejected = error {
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
