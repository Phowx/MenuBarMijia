import Foundation
import Testing
@testable import MijiaCore

struct CloudResponseValidationTests {
    @Test("HTTP errors cannot be disguised by a success envelope", arguments: [401, 403, 426, 429, 500, 503])
    func httpErrors(_ status: Int) {
        let expected: MiCloudError = status == 401 ? .sessionExpired : .http(status)
        #expect(throws: expected) {
            try MiCloudClient.decodeResponse(Data(#"{"code":0,"result":{"list":[]}}"#.utf8), statusCode: status, signedNonce: "unused")
        }
    }

    @Test("Status code must be an actual integer", arguments: [JSONValue.null, .string("0"), .number(0.5), .bool(false), .number(1e100)])
    func invalidCode(_ code: JSONValue) {
        #expect(throws: MiCloudError.self) { try MiCloudClient.unwrapResult(.object(["code": code])) }
    }

    @Test("Missing status and malformed lists fail; an explicitly empty home remains valid")
    func malformedLists() throws {
        #expect(throws: MiCloudError.self) { try MiCloudClient.unwrapResult(.object([:])) }
        for malformed: JSONValue in [.null, .object([:]), .object(["list": .null]), .object(["list": .object([:])]), .object(["list": .array([.null, .object([:])])])] {
            #expect(throws: MiCloudError.self) { try MiCloudClient.parseDeviceList(malformed) }
        }
        #expect(try MiCloudClient.parseDeviceList(.object(["list": .array([])])).isEmpty)
        #expect(throws: MiCloudError.self) { try MiCloudClient.parsePropValues(.object([:])) }
        #expect(try MiCloudClient.parsePropValues(.array([])).isEmpty)
        #expect(throws: MiCloudError.self) { try MiCloudClient.parseRooms(.object([:])) }
        #expect(throws: MiCloudError.self) { try MiCloudClient.parseRooms(.object(["homelist": .array([.null])])) }
        #expect(try MiCloudClient.parseRooms(.object(["homelist": .array([])])).isEmpty)
    }

    @Test("Explicit expiry wins over code zero, while a signature error asks for sync retry")
    func failureClassification() throws {
        for message in ["SERVICETOKEN_EXPIRED", "token expired", "auth err"] {
            #expect(throws: MiCloudError.sessionExpired) {
                try MiCloudClient.unwrapResult(.object(["code": .number(0), "message": .string(message)]))
            }
        }
        do {
            _ = try MiCloudClient.unwrapResult(.object(["code": .number(0), "message": .string("invalid signature")]))
            Issue.record("Signature failure was accepted")
        } catch {
            #expect(ConnectionIssue(error: error).recovery == .retrySync)
        }
        #expect(ConnectionIssue(error: MiCloudError.sessionExpired).recovery == .rescan)
        #expect(ConnectionIssue(error: CredentialStoreError.unavailable).recovery == .retryCredentials)
    }
}

/// Fails individual discovery/polling stages after the first good snapshot.
actor RecoveryAPI: MiCloudAPI {
    enum Stage: Sendable { case devices, rooms, properties }
    private var failure: (Stage, MiCloudError)?
    private(set) var discoveryCalls = 0
    func fail(_ stage: Stage, with error: MiCloudError) { failure = (stage, error) }
    func recover() { failure = nil }
    func deviceList() throws -> [MiDeviceRecord] {
        discoveryCalls += 1
        if let (stage, error) = failure, stage == .devices { throw error }
        return [MiotFixtures.lightRecord]
    }
    func homeRooms() throws -> [MiRoom] {
        if let (stage, error) = failure, stage == .rooms { throw error }
        return [MiRoom(id: "r", name: "书房", dids: [MiotFixtures.lightRecord.did])]
    }
    func getProps(_ keys: [MiotPropKey]) throws -> [MiotPropKey: JSONValue] {
        if let (stage, error) = failure, stage == .properties { throw error }
        return MiotFixtures.lightValues
    }
    func setProps(_ writes: [MiotPropWrite]) {}
    func action(_ call: MiotActionCall) {}
}

@MainActor
struct CloudRecoveryTests {
    private let session = MiSession(userId: "42", cUserId: "c", ssecurity: "c2VjcmV0", serviceToken: "test-session")

    private func wait(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    @Test("Discovery, room and property errors preserve last good devices and recover without QR", arguments: [RecoveryAPI.Stage.devices, .rooms, .properties])
    func cachedStateSurvives(_ stage: RecoveryAPI.Stage) async throws {
        let api = RecoveryAPI()
        let provider = MiCloudProvider(sessionLoader: { session }, apiFactory: { _ in api }, specSource: StubSpecSource(), pollInterval: .seconds(60))
        let suite = "test.cloud-recovery.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let store = HomeStore(provider: provider, defaultsSuiteName: suite)
        store.homeBackend = .xiaomiCloud
        defer { store.eventTask?.cancel(); Task { await provider.shutdown() } }
        #expect(await wait { store.connectionStatus.isConnected && !store.devices.isEmpty })
        let before = store.devices
        let timestamp = store.lastSnapshotAt
        await api.fail(stage, with: .badResponse("malformed test response"))
        await provider.refreshNow()
        #expect(await wait { store.connectionIssue != nil })
        #expect(store.devices == before)
        #expect(store.lastSnapshotAt == timestamp)
        #expect(store.connectionIssue?.recovery == .retrySync)
        await api.recover()
        await provider.refreshNow()
        #expect(await wait { store.connectionStatus.isConnected && store.connectionIssue == nil })
    }

    @Test("Explicit expiry stops automatic polling and presents login recovery")
    func expiryStopsPolling() async throws {
        let api = RecoveryAPI()
        await api.fail(.devices, with: .sessionExpired)
        let provider = MiCloudProvider(sessionLoader: { session }, apiFactory: { _ in api }, specSource: StubSpecSource(), pollInterval: .milliseconds(10))
        let suite = "test.cloud-expiry.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let store = HomeStore(provider: provider, defaultsSuiteName: suite)
        store.homeBackend = .xiaomiCloud
        defer { store.eventTask?.cancel(); Task { await provider.shutdown() } }
        #expect(await wait { store.connectionIssue?.recovery == .rescan })
        await provider.refreshNow()
        try await Task.sleep(for: .milliseconds(150))
        #expect(await api.discoveryCalls == 1)
        #expect(store.miSessionExpiryState() == .expired)
    }

    @Test("HTTP 426 with Upgrade bypasses session recovery and endpoint fallback")
    func explicitUpgrade() async {
        let transport = ScriptedTransport { _ in (426, ["Upgrade": "HTTP/3.0"], "") }
        let client = MiCloudClient(session: session, transport: transport)
        await #expect(throws: MiCloudError.upgradeRequired) { try await client.deviceList() }
        #expect(transport.requests.count == 1)
        #expect(!ConnectionIssue(error: MiCloudError.upgradeRequired).shouldProbeMiSession)
    }

    @Test("A bridge hint wakes a paused provider once and only a confirmed 426 renews",
          arguments: [true, false])
    func bridgeWhileLocked(rejected: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = directory.appendingPathComponent("mi_bridge")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try Data().write(to: source.appendingPathComponent("shared_session.py"))
        let share = MiBridgeSessionShare(directory: directory)
        var original = session
        original.renewalToken = "account-fixture"
        try share.enable(with: original)
        let exported = try JSONDecoder().decode(MiBridgeSessionShare.Session.self, from: Data(contentsOf: share.sessionFile))
        let generation = try #require(exported.generation)
        let suite = "test.bridge-426.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(HomeBackend.xiaomiCloud.rawValue, forKey: "home_backend")
        let vault = CredentialVault(storage: MemoryVaultStorage().storage)
        #expect(MiSessionStore.save(original, defaults: defaults, vault: vault))
        let api = RecoveryAPI()
        let replacement = RecoveryAPI()
        let store = HomeStore(defaultsSuiteName: suite, credentialVault: vault, cloudAPIFactory: {
            $0.serviceToken == "replacement" ? replacement : api
        })
        defer {
            store.bridgeHintObserver = nil
            store.cancelMiSessionRenewal()
            store.eventTask?.cancel()
            store.shutdownCurrentProvider()
        }
        let calls = ScriptedTransport.Counter()
        store.renewMiSession = { old in
            _ = calls.increment()
            var new = old
            new.serviceToken = "replacement"
            return new
        }
        #expect(await wait { store.connectionStatus.isConnected })
        store.setSystemActive(false)
        await store.pollingContextSync?.value
        store.setMiProactiveRenewal(true)
        if rejected { await api.fail(.devices, with: .http(426)) }
        store.observeBridgeHints(share)
        func notify(_ id: UUID) throws {
            let bridge = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("bridge")
            let process = Process()
            process.currentDirectoryURL = bridge
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-B", "-c", """
                import sys
                from pathlib import Path
                from mi_bridge.shared_session import BridgeRecoveryHint
                hint = BridgeRecoveryHint(Path(sys.argv[1]))
                hint.observe(sys.argv[2], 426)
                hint.observe(sys.argv[2], 426)
                """, directory.path, id.uuidString]
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
        }
        try notify(UUID())
        #expect(!share.hasRecentHint(for: original))
        try notify(generation)
        #expect(!share.hasRecentHint(for: original, now: Date().addingTimeInterval(180)))
        #expect(await wait {
            store.lastBridgeRefresh != nil && store.bridgeRefreshTask == nil &&
                (!rejected || store.activeMiSession?.serviceToken == "replacement")
        })
        try notify(generation)
        store.checkBridgeHint(share)
        #expect(await api.discoveryCalls == 2)
        #expect(calls.count == (rejected ? 1 : 0))
        #expect(store.miProactiveRenewalEnabled)
        #expect(!store.pollingContext.systemActive)
        #expect(store.miAuthDiagnostics.filter { $0.event == .bridgeCheck }.count == 1)
        try share.synchronize(with: store.activeMiSession)
        #expect(share.hasRecentHint(for: original) == !rejected)
        try share.disable()
        #expect(!share.hasRecentHint(for: original))
    }

    @Test("Ambiguous HTTP 426 probes once and only persists a verified replacement",
          arguments: ["success", "rejected", "persistent", "noCredential", "rooms"])
    func probe426(scenario: String) async throws {
        var previous = session
        if scenario != "noCredential" { previous.renewalToken = "account-fixture" }
        var candidate = previous
        candidate.serviceToken = "candidate-service"
        let renewed = candidate
        let originalAPI = RecoveryAPI()
        await originalAPI.fail(.devices, with: .http(426))
        let replacementAPI = RecoveryAPI()
        if scenario == "persistent" { await replacementAPI.fail(.devices, with: .http(426)) }
        if scenario == "rooms" { await replacementAPI.fail(.rooms, with: .http(426)) }
        let vault = CredentialVault(storage: MemoryVaultStorage().storage)
        let suite = "test.cloud-426.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(HomeBackend.xiaomiCloud.rawValue, forKey: "home_backend")
        #expect(MiSessionStore.save(previous, defaults: defaults, vault: vault))
        let store = HomeStore(defaultsSuiteName: suite, credentialVault: vault, cloudAPIFactory: {
            $0.serviceToken == renewed.serviceToken ? replacementAPI : originalAPI
        })
        defer { store.cancelMiSessionRenewal(); store.eventTask?.cancel(); store.shutdownCurrentProvider() }
        let calls = ScriptedTransport.Counter()
        store.renewMiSession = { _ in
            #expect(calls.increment() == 1)
            if scenario == "rejected" { throw MiSessionRenewalError.rejected }
            return renewed
        }
        if scenario == "success" {
            #expect(await wait { store.connectionStatus.isConnected })
            #expect(!store.didProbeMiSession)
        } else {
            #expect(await wait {
                store.connectionIssue?.shouldProbeMiSession == true && store.miSessionProbeTask == nil
                    && (scenario != "rooms" || store.activeMiSession == renewed)
            })
            #expect(store.connectionIssue?.recovery == .retrySync)
            await store.provider.refreshNow()
            try await Task.sleep(for: .milliseconds(30))
            #expect(store.miSessionProbeTask == nil)
        }
        #expect(calls.count == (scenario == "noCredential" ? 0 : 1))
        let expected = ["success", "rooms"].contains(scenario) ? renewed : previous
        #expect(try MiSessionStore.loadChecked(defaults: defaults, vault: vault) == expected)
    }

    @Test("Manual renewal verifies once, preserves the old session on failure and logs no secrets",
          arguments: ["success", "noCredential", "rejected", "verifyFailed"])
    func manualRenewal(scenario: String) async throws {
        let suite = "test.manual-renewal.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(HomeBackend.xiaomiCloud.rawValue, forKey: "home_backend")
        let vault = CredentialVault(storage: MemoryVaultStorage().storage)
        var original = session
        if scenario != "noCredential" { original.renewalToken = "sensitive-pass" }
        #expect(MiSessionStore.save(original, defaults: defaults, vault: vault))
        let api = RecoveryAPI()
        let candidateAPI = RecoveryAPI()
        if scenario == "verifyFailed" {
            await candidateAPI.fail(.devices, with: .api(code: 500, message: "sensitive-server-text"))
        }
        let store = HomeStore(defaultsSuiteName: suite, credentialVault: vault, cloudAPIFactory: {
            $0.serviceToken == "sensitive-new" ? candidateAPI : api
        })
        defer { store.cancelMiSessionRenewal(); store.eventTask?.cancel(); store.shutdownCurrentProvider() }
        let calls = ScriptedTransport.Counter()
        store.renewMiSession = { old in
            _ = calls.increment()
            if scenario == "rejected" { throw MiSessionRenewalError.rejected }
            var new = old
            new.serviceToken = "sensitive-new"
            return new
        }
        #expect(store.hasMiRenewalCredential == (scenario != "noCredential"))
        store.renewMiSessionNow()
        store.renewMiSessionNow()
        #expect(store.isMiRenewing == (scenario != "noCredential"))
        #expect(await wait { !store.isMiRenewing })
        #expect(calls.count == (scenario == "noCredential" ? 0 : 1))
        let events = store.miAuthDiagnostics.map(\.event)
        #expect(events.contains(.manual) == (scenario != "noCredential"))
        #expect(events.contains(.saved) == (scenario == "success"))
        #expect(events.contains(.failed) == (scenario == "verifyFailed" || scenario == "rejected"))
        #expect(events.contains(.rejected) == (scenario == "rejected"))
        #expect(!events.contains { $0.message.contains("sensitive") || $0.message.contains("test-session") })
        let persisted = try MiSessionStore.loadChecked(defaults: defaults, vault: vault)
        if scenario == "success" {
            #expect(persisted?.serviceToken == "sensitive-new")
        } else {
            #expect(persisted == original)
        }
        for code in 0...100 { store.recordMiAuth(.http(code)) }
        #expect(store.miAuthDiagnostics.count > 100)
        #expect(store.miAuthDiagnostics.first?.event == .http(100))
        store.clearMiAuthDiagnostics()
        #expect(store.miAuthDiagnostics.isEmpty)
    }

    @Test("Scheduled renewal is opt-in, catches up after launch and never overlaps",
          arguments: ["success", "network", "rejected", "disabled", "verification"])
    func scheduledRenewal(scenario: String) async throws {
        let suite = "test.scheduled-renewal.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(HomeBackend.xiaomiCloud.rawValue, forKey: "home_backend")
        let vault = CredentialVault(storage: MemoryVaultStorage().storage)
        var original = session
        original.renewalToken = "account-fixture"
        #expect(MiSessionStore.save(original, defaults: defaults, vault: vault))
        let api = RecoveryAPI()
        let first = HomeStore(defaultsSuiteName: suite, credentialVault: vault, cloudAPIFactory: { _ in api })
        #expect(!first.miProactiveRenewalEnabled)
        #expect(first.miLastAuthorization == nil)
        first.setMiProactiveRenewal(true)
        let next = try #require(first.miNextRenewal)
        #expect(abs(next.timeIntervalSinceNow - 432000) < 5)
        let earlier = Date().addingTimeInterval(-6 * 86400)
        first.noteMiAuthorization(original, at: earlier)
        if scenario == "disabled" { first.setMiProactiveRenewal(false) }
        first.cancelMiSessionRenewal()
        first.eventTask?.cancel()
        first.shutdownCurrentProvider()

        let candidateAPI = RecoveryAPI()
        if scenario == "verification" { await candidateAPI.fail(.devices, with: .http(503)) }
        let store = HomeStore(defaultsSuiteName: suite, credentialVault: vault, cloudAPIFactory: {
            $0.serviceToken == "scheduled-session" ? candidateAPI : api
        })
        defer { store.cancelMiSessionRenewal(); store.eventTask?.cancel(); store.shutdownCurrentProvider() }
        let calls = ScriptedTransport.Counter()
        store.renewMiSession = { old in
            _ = calls.increment()
            if scenario == "network" { throw URLError(.notConnectedToInternet) }
            if scenario == "rejected" { throw MiSessionRenewalError.rejected }
            var replacement = old
            replacement.serviceToken = "scheduled-session"
            return replacement
        }
        #expect(store.miProactiveRenewalEnabled == (scenario != "disabled"))
        #expect(store.miAuthDiagnostics.contains { $0.event == .scheduleEnabled })
        if scenario == "disabled" {
            store.runScheduledMiRenewal()
            #expect(store.miScheduleTask == nil)
            #expect(store.miNextRenewal == nil)
            #expect(calls.count == 0)
            return
        }
        #expect(await wait { calls.count == 1 && !store.isMiRenewing })
        store.setSystemActive(true)
        store.runScheduledMiRenewal()
        #expect(calls.count == 1)
        let persisted = store.loadMiRenewalPlan(for: original)
        #expect(persisted.nextAttempt == store.miNextRenewal)
        if scenario == "success" {
            let last = try #require(store.miLastAuthorization)
            #expect(abs(last.timeIntervalSinceNow) < 5)
            #expect(store.miNextRenewal == last.addingTimeInterval(432000))
        } else {
            #expect(store.activeMiSession == original)
            #expect(store.miLastAuthorization == earlier)
            if scenario == "rejected" {
                #expect(store.miNextRenewal == nil)
                #expect(store.miAuthDiagnostics.first?.event == .schedulePaused)
            } else {
                let retry = try #require(store.miNextRenewal)
                #expect(abs(retry.timeIntervalSinceNow - 900) < 5)
            }
        }
        var other = original
        other.region = "de"
        #expect(!store.loadMiRenewalPlan(for: other).enabled)
        if scenario == "verification" {
            await candidateAPI.recover()
            store.miRenewalPlan.nextAttempt = .distantPast
            store.runScheduledMiRenewal()
            #expect(await wait { store.activeMiSession?.serviceToken == "scheduled-session" })
            #expect(calls.count == 1)
            #expect(store.miScheduledCandidate == nil)
        }
        store.clearMiAuthDiagnostics()
        store.restoreMiAuthDiagnostics()
        #expect(store.miAuthDiagnostics.isEmpty)
        #expect(store.miLastAuthorization != nil)
    }

    @Test("Diagnostic retention is thirty days and backoff is bounded")
    func diagnosticsRetention() throws {
        let suite = "test.retention.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let store = HomeStore(provider: MockHomeProvider(), defaultsSuiteName: suite)
        defer { store.eventTask?.cancel() }
        store.clearMiAuthDiagnostics()
        store.recordMiAuth(.manual)
        let now = try #require(store.miAuthDiagnostics.first?.date)
        store.pruneMiAuthDiagnostics(now: now.addingTimeInterval(29 * 86400))
        #expect(store.miAuthDiagnostics.count == 1)
        store.pruneMiAuthDiagnostics(now: now.addingTimeInterval(31 * 86400))
        store.restoreMiAuthDiagnostics()
        #expect(store.miAuthDiagnostics.isEmpty)
        var plan = MiRenewalPlan()
        let delays = (0..<5).map { _ in plan.retry(afterFailureAt: now) }
        #expect(delays == [900, 3600, 21600, 86400, 86400])
    }

    @Test("An expired service session renews, verifies and saves its replacement", arguments: [true, false])
    func renewExpiredMiSession(dated: Bool) async throws {
        var expired = session
        expired.renewalToken = "account-fixture"
        if dated { expired.expiresAt = .distantPast }
        var replacement = expired
        replacement.serviceToken = "replacement-service"
        replacement.expiresAt = nil
        let previous = expired
        let renewed = replacement
        let existingAPI = RecoveryAPI()
        await existingAPI.fail(.devices, with: .sessionExpired)
        let renewedAPI = RecoveryAPI()
        let vault = CredentialVault(storage: MemoryVaultStorage().storage)
        let suite = "test.cloud-auto-renewal.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(HomeBackend.xiaomiCloud.rawValue, forKey: "home_backend")
        #expect(MiSessionStore.save(previous, defaults: defaults, vault: vault))

        let store = HomeStore(defaultsSuiteName: suite, credentialVault: vault, cloudAPIFactory: { received in
            received.serviceToken == renewed.serviceToken ? renewedAPI : existingAPI
        })
        store.renewMiSession = { session in
            #expect(session == previous)
            return renewed
        }
        defer { store.cancelMiSessionRenewal(); store.eventTask?.cancel(); store.shutdownCurrentProvider() }
        #expect(await wait { store.connectionStatus.isConnected })
        #expect(try MiSessionStore.loadChecked(defaults: defaults, vault: vault) == renewed)
        #expect(store.connectionIssue == nil)
        #expect(await existingAPI.discoveryCalls == (dated ? 0 : 1))
        #expect(await renewedAPI.discoveryCalls >= 2)
    }

    @Test("A transient renewal failure offers retry and Xiaomi rejection offers QR recovery")
    func distinguishesRenewalFailures() async throws {
        var expired = session
        expired.expiresAt = .distantPast
        expired.renewalToken = "account-fixture"
        let vault = CredentialVault(storage: MemoryVaultStorage().storage)
        let suite = "test.cloud-renewal-failures.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(HomeBackend.xiaomiCloud.rawValue, forKey: "home_backend")
        #expect(MiSessionStore.save(expired, defaults: defaults, vault: vault))

        let api = RecoveryAPI()
        let store = HomeStore(defaultsSuiteName: suite, credentialVault: vault, cloudAPIFactory: { _ in api })
        store.renewMiSession = { _ in throw URLError(.notConnectedToInternet) }
        defer { store.cancelMiSessionRenewal(); store.eventTask?.cancel(); store.shutdownCurrentProvider() }
        #expect(await wait { store.connectionIssue?.recovery == .retryRenewal })
        #expect(store.miSessionExpiryState() == .valid)
        #expect(try MiSessionStore.loadChecked(defaults: defaults, vault: vault) == expired)

        store.renewMiSession = { _ in throw MiSessionRenewalError.rejected }
        store.refreshNow()
        #expect(await wait { store.connectionIssue?.recovery == .rescan })
        #expect(store.miSessionExpiryState() == .expired)
        #expect(try MiSessionStore.loadChecked(defaults: defaults, vault: vault)?.renewalToken == nil)
        #expect(try MiSessionStore.loadChecked(defaults: defaults, vault: vault)?.serviceToken == expired.serviceToken)
    }

    @Test("A transient verification error retains the candidate and any rotated renewal token")
    func retainsUnverifiedRenewalCandidate() async throws {
        var expired = session
        expired.expiresAt = .distantPast
        expired.renewalToken = "old-account-fixture"
        var replacement = expired
        replacement.expiresAt = nil
        replacement.serviceToken = "new-service"
        replacement.renewalToken = "rotated-account-fixture"
        let renewed = replacement
        let vault = CredentialVault(storage: MemoryVaultStorage().storage)
        let suite = "test.cloud-renewal-verify.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(HomeBackend.xiaomiCloud.rawValue, forKey: "home_backend")
        #expect(MiSessionStore.save(expired, defaults: defaults, vault: vault))

        let api = RecoveryAPI()
        await api.fail(.devices, with: .http(503))
        let store = HomeStore(defaultsSuiteName: suite, credentialVault: vault, cloudAPIFactory: { _ in api })
        let calls = ScriptedTransport.Counter()
        store.renewMiSession = { _ in
            #expect(calls.increment() == 1)
            return renewed
        }
        defer { store.cancelMiSessionRenewal(); store.eventTask?.cancel(); store.shutdownCurrentProvider() }
        #expect(await wait { store.connectionIssue?.recovery == .retryRenewal })
        #expect(try MiSessionStore.loadChecked(defaults: defaults, vault: vault) == expired)

        await api.recover()
        store.renewMiSessionNow()
        #expect(await wait { store.connectionStatus.isConnected })
        #expect(try MiSessionStore.loadChecked(defaults: defaults, vault: vault) == renewed)
    }

    @Test("Known expiry prevents cloud requests and scanning again restores the same account")
    func datedExpiryAndRescan() async throws {
        var expired = session
        expired.expiresAt = .distantPast
        let api = RecoveryAPI()
        let suite = "test.cloud-dated-expiry.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        MiSessionStore.save(expired, defaults: defaults)
        defaults.set(HomeBackend.xiaomiCloud.rawValue, forKey: "home_backend")
        let store = HomeStore(defaultsSuiteName: suite, cloudAPIFactory: { _ in api })
        defer { store.eventTask?.cancel(); store.shutdownCurrentProvider() }
        #expect(await wait { store.connectionIssue?.recovery == .rescan })
        #expect(store.menuBarSymbolName == "house.slash")
        #expect(await api.discoveryCalls == 0)
        store.isShowingMiRescan = true
        var renewed = session
        renewed.serviceToken = "renewed-fixture"
        renewed.expiresAt = Date().addingTimeInterval(7 * 24 * 3600)
        store.completeMiLogin(renewed)
        #expect(store.isShowingMiRescan == false)
        #expect(await wait { store.connectionStatus.isConnected })
        #expect(store.miSessionExpiryState() == .valid)
        #expect(MiSessionStore.load(defaults: defaults) == renewed)
        #expect(await api.discoveryCalls == 1)
    }

    @Test("Unread credentials are preserved; only an explicit retry rereads Keychain")
    func unavailableCredentials() async throws {
        let data = try JSONEncoder().encode(session)
        let storage = MemoryVaultStorage(blob: CredentialVault.encode(["mi_session": data]))
        storage.readResult = .unavailable
        let vault = CredentialVault(storage: storage.storage)
        let suite = "test.cloud-keychain.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(HomeBackend.xiaomiCloud.rawValue, forKey: "home_backend")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let api = RecoveryAPI()
        let store = HomeStore(defaultsSuiteName: suite, credentialVault: vault, cloudAPIFactory: { _ in api })
        defer { store.eventTask?.cancel(); store.shutdownCurrentProvider() }
        #expect(store.credentialIssue?.recovery == .retryCredentials)
        #expect(store.shouldShowOnboarding == false)
        #expect(await wait { store.connectionIssue != nil })
        #expect(storage.reads == 1)
        #expect(storage.writes == 0)
        storage.readResult = nil
        store.retryCredentials()
        #expect(await wait { store.connectionStatus.isConnected })
        #expect(store.credentialIssue == nil)
        #expect(store.miSessionMaskedUserId == session.maskedUserId)
        #expect(storage.reads == 2)
        #expect(storage.storedItems?["mi_session"] == data)
    }

    @Test("A failed login save keeps the new session live and retries without deleting other accounts")
    func saveFailureKeepsSession() async throws {
        let old = MiSession(userId: "old", cUserId: "c", ssecurity: "c2VjcmV0", serviceToken: "old-session")
        let storage = MemoryVaultStorage(blob: CredentialVault.encode(["mi_session": try JSONEncoder().encode(old), "ha_access_token": Data("keep-ha".utf8)]))
        storage.writeSucceeds = false
        let vault = CredentialVault(storage: storage.storage)
        let suite = "test.cloud-save.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let api = RecoveryAPI()
        let store = HomeStore(provider: MockHomeProvider(), defaultsSuiteName: suite, credentialVault: vault, cloudAPIFactory: { received in
            #expect(received == session, "the provider must use the newly scanned session, never the old stored one")
            return api
        })
        defer { store.eventTask?.cancel(); store.shutdownCurrentProvider() }
        store.completeMiLogin(session)
        #expect(store.toastNotice?.isError == true)
        #expect(store.pendingMiSession == session)
        #expect(await wait { store.connectionStatus.isConnected })
        #expect(store.credentialIssue != nil, "network success must not hide a failed save")
        #expect(try JSONDecoder().decode(MiSession.self, from: #require(storage.storedItems?["mi_session"])) == old)
        storage.writeSucceeds = true
        store.retryCredentials()
        #expect(store.pendingMiSession == nil)
        #expect(store.credentialIssue == nil)
        #expect(try MiSessionStore.loadChecked(defaults: store.userDefaults, vault: vault) == session)
        #expect(storage.storedItems?["ha_access_token"] == Data("keep-ha".utf8))
    }

    @Test("An unread HA token cannot be erased by saving an empty settings field")
    func emptyPreferenceSaveIsBlocked() throws {
        let storage = MemoryVaultStorage(blob: CredentialVault.encode(["ha_access_token": Data("keep-ha".utf8)]))
        storage.readResult = .unavailable
        let vault = CredentialVault(storage: storage.storage)
        let suite = "test.ha-read.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let store = HomeStore(provider: MockHomeProvider(), defaultsSuiteName: suite, credentialVault: vault)
        defer { store.eventTask?.cancel() }
        storage.readResult = nil
        store.updateConnection(serverURL: "http://127.0.0.1:1", token: "")
        #expect(storage.writes == 0)
        #expect(store.credentialsNeedReading)
        #expect(store.toastNotice?.isError == true)
    }
    @Test("Invalid saved session data remains intact and is distinguished from a missing session")
    func invalidCredentialData() throws {
        let raw = Data("not-valid-session-json".utf8)
        let storage = MemoryVaultStorage(blob: CredentialVault.encode(["mi_session": raw, "ha_access_token": Data([0xff])]))
        let vault = CredentialVault(storage: storage.storage)
        #expect(throws: CredentialStoreError.invalidData) { try MiSessionStore.loadChecked(vault: vault) }
        #expect(throws: CredentialStoreError.invalidData) { try KeychainHelper.loadTokenChecked(vault: vault) }
        #expect(storage.writes == 0)
        #expect(storage.storedItems?["mi_session"] == raw)
        let emptyVault = CredentialVault(storage: MemoryVaultStorage().storage)
        #expect(try MiSessionStore.loadChecked(vault: emptyVault) == nil)
    }

    @Test("A failed HA credential save is reported and Settings keeps the new in-memory token")
    func failedHASave() async throws {
        let storage = MemoryVaultStorage(blob: CredentialVault.encode(["ha_access_token": Data("old-ha".utf8)]))
        storage.writeSucceeds = false
        let vault = CredentialVault(storage: storage.storage)
        let suite = "test.ha-save.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let store = HomeStore(provider: MockHomeProvider(), defaultsSuiteName: suite, credentialVault: vault)
        store.updateConnection(serverURL: "http://127.0.0.1:1", token: "new-ha")
        #expect(store.toastNotice?.isError == true)
        #expect(store.credentialIssue != nil)
        #expect(store.haTokenForCurrentSession == "new-ha")
        #expect(storage.storedItems?["ha_access_token"] == Data("old-ha".utf8))
        // Let the connection task attach before shutting it down; no real HA server is contacted.
        try await Task.sleep(for: .milliseconds(20))
        store.eventTask?.cancel()
        if let provider = store.provider as? HAWebSocketProvider { await provider.shutdown() }
    }

}
