import Foundation

// Backend connections, discovery, provider events, device naming and polling rhythm (#48).
extension HomeStore {
    // MARK: - Backend Summary

    public var serverHostSummary: String {
        let _ = effectiveLanguage
        if homeBackend == .xiaomiCloud {
            return miSessionMaskedUserId.map { L10n.tr("米家云端 (\($0))", "Xiaomi Cloud (\($0))") }
                ?? L10n.tr("米家云端 (未登录)", "Xiaomi Cloud (Signed Out)")
        }
        if let url = URL(string: serverURLString), let host = url.host() {
            return host
        }
        return serverURLString
            .replacingOccurrences(of: "http://", with: "")
            .replacingOccurrences(of: "https://", with: "")
    }

    public func startListening() {
        cancelMiSessionRenewal()
        miRenewalPlan = activeMiSession.map(loadMiRenewalPlan) ?? MiRenewalPlan()
        if homeBackend == .xiaomiCloud, let session = activeMiSession {
            recordMiAuth(.session(session.expiresAt))
        }
        hasReceivedInitialSnapshot = false
        connectionStatus = .connecting
        connectionIssue = nil
        eventTask?.cancel()
        let stream = provider.events()
        eventTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                self.handleProviderEvent(event)
            }
        }
        pushPollingContext()
        scheduleMiRenewal()
    }

    public func waitForInitialSnapshot(timeout: Duration = .seconds(4)) async throws {
        try Task.checkCancellation()
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !hasReceivedInitialSnapshot {
            guard ContinuousClock.now < deadline else {
                throw HomeProviderError.networkError(L10n.tr(
                    "家居数据尚未加载，请稍后重试",
                    "Home data has not loaded yet. Try again shortly."
                ))
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    // MARK: - Polling Rhythm (#26)

    /// The control center panel opened or closed.
    public func setPanelVisible(_ visible: Bool) {
        updatePollingContext { $0.panelVisible = visible }
    }

    /// False while the Mac or display sleeps, the screen is locked, or another user is active.
    public func setSystemActive(_ active: Bool) {
        updatePollingContext { $0.systemActive = active }
        if active {
            pruneMiAuthDiagnostics()
            scheduleMiRenewal()
        }
    }

    public func setLowPowerMode(_ enabled: Bool) {
        updatePollingContext { $0.lowPower = enabled }
    }

    private func updatePollingContext(_ change: (inout PollingContext) -> Void) {
        var next = pollingContext
        change(&next)
        guard next != pollingContext else { return }
        pollingContext = next
        pushPollingContext()
    }

    /// Chained so quick open/close changes reach the provider in order.
    private func pushPollingContext() {
        let previous = pollingContextSync
        let target = provider
        let context = pollingContext
        pollingContextSync = Task {
            await previous?.value
            await target.setPollingContext(context)
        }
    }

    private func handleProviderEvent(_ event: HomeProviderEvent) {
        switch event {
        case .connectionIssue(let issue):
            if issue?.recovery == .rescan, homeBackend == .xiaomiCloud {
                if beginMiSessionRenewal() { return }
                recordMiAuth(.expired)
            }
            if issue?.shouldProbeMiSession == true { probeMiSessionOnce() }
            if issue?.requiresProtocolUpgrade == true, miAuthDiagnostics.first?.event != .upgrade {
                recordMiAuth(.upgrade)
            }
            connectionIssue = issue
        case .statusChanged(let status):
            if case .disconnected = status, let issue = connectionIssue,
               issue.recovery == .renewingSession || issue.recovery == .retryRenewal { return }
            if connectionStatus != status { connectionStatus = status }
            if case .connected = status {
                // Only a complete poll ends the incident, even after swapping providers.
                if miSessionProbeTask == nil { didProbeMiSession = false }
                connectionIssue = nil
            } else if case .disconnected(let message) = status, homeBackend != .xiaomiCloud {
                connectionIssue = ConnectionIssue(message: message, recovery: .retrySync)
            }

        case .snapshotUpdated(let snapshot):
            lastSnapshotAt = Date()
            if !hasReceivedInitialSnapshot { hasReceivedInitialSnapshot = true }
            if rooms != snapshot.rooms { rooms = snapshot.rooms }
            if homes != snapshot.homes { homes = snapshot.homes }
            if environmentReadings != snapshot.environmentReadings {
                environmentReadings = snapshot.environmentReadings
            }
            if pendingLegacyMenuBarTargetMigration,
               let first = snapshot.environmentReadings.first(where: { $0.temperature != nil }) {
                self.menuBarTargetId = "temp:\(first.id)"
                pendingLegacyMenuBarTargetMigration = false
            }
            if scenes != snapshot.scenes { scenes = snapshot.scenes }

            let now = ContinuousClock.now
            var merged: [SmartDevice] = []
            let existingById = Dictionary(uniqueKeysWithValues: self.devices.map { ($0.id, $0) })

            for incoming in snapshot.devices {
                rawDeviceNames[incoming.id] = incoming.name
                if let lockTime = optimisticLockUntil[incoming.id], now < lockTime,
                   let local = existingById[incoming.id] {
                    merged.append(local)
                } else {
                    merged.append(incoming)
                }
            }
            // Compare the displayed names so aliases do not cause two observable writes per snapshot.
            let nextDevices = devicesWithAliases(merged)
            if devices != nextDevices { devices = nextDevices }
            seedDefaultFavoritesIfNeeded()
            let sampleNow = Date()
            energyHistory.record(devices: devices, now: sampleNow)
            sensorHistory.record(devices: devices, now: sampleNow)

            if enableSafetyAlerts, let handler = onSafetyAlert {
                for alert in evaluateSafetyAlerts(now: Date()) {
                    handler(alert)
                }
            }
        }
    }

    private func seedDefaultFavoritesIfNeeded() {
        guard favoriteDeviceIds.isEmpty,
              userDefaults.object(forKey: "favorite_device_ids") == nil,
              !devices.isEmpty else {
            return
        }
        // Automatically star online controllable devices on first launch
        let initial = devices
            .filter { $0.isOnline && ($0.isPrimaryToggleable || $0.hasDetailDrawer) }
            .prefix(6)
            .map(\.id)
        if !initial.isEmpty {
            self.favoriteDeviceIds = Set(initial)
            self.favoriteOrder = initial
        }
    }

    public func originalDeviceName(for deviceId: String) -> String? {
        rawDeviceNames[deviceId] ?? devices.first(where: { $0.id == deviceId })?.name
    }

    /// Updates `sensorHistory.connectionScope` so sensors on different Home Assistant servers,
    /// or Xiaomi Cloud accounts never share or overwrite each other's time series.
    func syncSensorHistoryScope() {
        let scope: String
        switch homeBackend {
        case .homeAssistant:
            let normalized = HAWebSocketProvider.canonicalHistoryScopeURL(serverURLString)
            scope = "ha:\(normalized)"
        case .xiaomiCloud:
            scope = miSessionScopeIdentifier ?? "mi:signed-out"
        }
        sensorHistory.setConnectionScope(scope)
    }

    /// Triggers an on-demand provider fetch for `deviceId`'s historical readings when due.
    public func requestSensorHistory(
        for deviceId: String,
        window: SensorHistoryWindow,
        force: Bool = false,
        now: Date = Date()
    ) {
        if !force {
            guard sensorHistory.shouldFetchCloud(deviceId: deviceId, window: window, now: now) else { return }
        }
        let activeProvider = provider
        let requestScope = sensorHistory.connectionScope
        sensorHistory.setLoading(true, deviceId: deviceId, window: window)
        Task { @MainActor [weak self] in
            let samples = await activeProvider.fetchSensorHistory(deviceId: deviceId, window: window, now: now)
            guard let self else { return }
            guard self.sensorHistory.connectionScope == requestScope else { return }
            self.sensorHistory.setLoading(false, deviceId: deviceId, window: window)
            self.sensorHistory.mergeCloudSamples(deviceId: deviceId, window: window, samples: samples, now: now)
        }
    }

    public func applyDeviceAliases(_ overrides: [String: String]? = nil) {
        let nextDevices = devicesWithAliases(devices, overrides: overrides)
        if devices != nextDevices { devices = nextDevices }
    }

    private func devicesWithAliases(_ input: [SmartDevice], overrides: [String: String]? = nil) -> [SmartDevice] {
        var result = input
        let aliases: [String: String]
        if let overrides {
            aliases = overrides
            if let data = try? JSONEncoder().encode(overrides),
               let raw = String(data: data, encoding: .utf8) {
                userDefaults.set(raw, forKey: Self.deviceAliasesKey)
            }
        } else if let raw = userDefaults.string(forKey: Self.deviceAliasesKey),
                  let decoded = try? JSONDecoder().decode([String: String].self, from: Data(raw.utf8)) {
            aliases = decoded
        } else {
            aliases = [:]
        }
        for idx in result.indices {
            let id = result[idx].id
            let baseName = rawDeviceNames[id] ?? result[idx].name
            rawDeviceNames[id] = baseName
            if let alias = aliases[id]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !alias.isEmpty,
               alias != baseName {
                result[idx].name = alias
            } else {
                result[idx].name = baseName
            }
        }
        return result
    }

    // MARK: - Connection & Settings Management

    func makeHAProvider(baseURLString: String, token: String) -> HAWebSocketProvider {
        let callback: (@Sendable (HADiscoveredInstance) -> Void)?
        if isTestEnvironment {
            callback = nil
        } else {
            callback = { @Sendable [weak self] instance in
                Task { @MainActor [weak self] in
                    self?.offerHAAddress(instance)
                }
            }
        }
        return HAWebSocketProvider(
            baseURLString: baseURLString,
            token: token,
            onAddressSuggestion: callback
        )
    }

    /// Shows a found address as a question instead of switching to it (#18). An address whose instance id
    /// differs from the Home Assistant the user chose before is ignored.
    public func offerHAAddress(_ instance: HADiscoveredInstance) {
        guard HAAddressPolicy.canOffer(
            instance,
            currentURL: serverURLString,
            rememberedUUID: userDefaults.string(forKey: HAAddressPolicy.rememberedUUIDKey),
            dismissedURLs: dismissedHAAddressURLs
        ) else { return }
        if !discoveredHAInstances.contains(where: { $0.baseURL == instance.baseURL }) {
            discoveredHAInstances.insert(instance, at: 0)
        }
        pendingHAAddressSuggestion = instance
    }

    public func acceptHAAddressSuggestion() {
        guard let instance = pendingHAAddressSuggestion else { return }
        pendingHAAddressSuggestion = nil
        applyDiscoveredHAInstance(instance, reconnectProvider: true)
    }

    public func dismissHAAddressSuggestion() {
        guard let instance = pendingHAAddressSuggestion else { return }
        pendingHAAddressSuggestion = nil
        dismissedHAAddressURLs.insert(HAWebSocketProvider.normalizeBaseURL(instance.baseURL))
    }

    /// Remembers which Home Assistant the user picked so a look-alike elsewhere is not offered later.
    private func rememberHAInstanceId(forURL url: String) {
        let normalized = HAWebSocketProvider.normalizeBaseURL(url)
        if let uuid = discoveredHAInstances.first(where: { $0.baseURL == normalized })?.uuid {
            userDefaults.set(uuid, forKey: HAAddressPolicy.rememberedUUIDKey)
        } else {
            userDefaults.removeObject(forKey: HAAddressPolicy.rememberedUUIDKey)
        }
    }

    public func switchBackend(_ backend: HomeBackend) {
        let matches: Bool = switch backend {
        case .homeAssistant: provider is HAWebSocketProvider
        case .xiaomiCloud: provider is MiCloudProvider
        }
        guard homeBackend != backend || !matches else { return }
        isShowingMiRescan = false
        didProbeMiSession = false
        invalidateUndoContext()

        let previousBackend = homeBackend
        if previousBackend != backend {
            devices = []
            rooms = []
            homes = []
            environmentReadings = []
            scenes = []
            lastSnapshotAt = nil
        }
        self.homeBackend = backend
        eventTask?.cancel()
        shutdownCurrentProvider()

        switch backend {
        case .homeAssistant:
            self.provider = makeHAProvider(baseURLString: serverURLString, token: loadHACredentials())
        case .xiaomiCloud:
            self.provider = makeMiCloudProvider()
        }
        startListening()
    }

    public func completeMiLogin(_ session: MiSession) {
        didProbeMiSession = false
        isShowingMiRescan = false
        invalidateUndoContext()
        let saved = saveActiveMiSession(session)
        if miSessionScopeIdentifier != session.historyScopeIdentifier {
            devices = []
            rooms = []
            homes = []
            environmentReadings = []
            scenes = []
            lastSnapshotAt = nil
        }
        self.miSessionMaskedUserId = session.maskedUserId
        self.miSessionScopeIdentifier = session.historyScopeIdentifier
        if let region = MiCloudRegion(rawValue: session.region.lowercased()) {
            self.miCloudRegion = region
        }
        self.homeBackend = .xiaomiCloud
        self.completeOnboarding()
        eventTask?.cancel()
        shutdownCurrentProvider()
        self.provider = makeMiCloudProvider()
        startListening()
        if saved {
            showToast(L10n.tr("已登录米家账号 (\(session.maskedUserId))", "Signed in to Xiaomi Home (\(session.maskedUserId))"))
        } else {
            showToast(Self.unsavedCredentialIssue.message, isError: true)
        }
    }

    public func logoutMiAccount() {
        if !isTestEnvironment {
            do {
                try MiBridgeSessionShare.installed.synchronize(with: nil)
            } catch {
                showToast(error.localizedDescription, isError: true)
                return
            }
        }
        guard MiSessionStore.clear(defaults: userDefaults, vault: credentialVault) else {
            if pendingMiSession == nil { syncMiBridgeSession(activeMiSession) }
            showToast(L10n.tr("无法从钥匙串移除登录信息，请重试退出登录。", "Could not remove saved credentials. Retry signing out."), isError: true)
            return
        }
        miBridgeSessionShareError = nil
        activeMiSession = nil
        isShowingMiRescan = false
        pendingMiSession = nil
        credentialIssue = nil
        lastSnapshotAt = nil
        self.miSessionMaskedUserId = nil
        self.miSessionScopeIdentifier = nil
        if homeBackend == .xiaomiCloud {
            invalidateUndoContext()
            self.devices = []
            self.rooms = []
            self.environmentReadings = []
            self.scenes = []
            eventTask?.cancel()
            shutdownCurrentProvider()
            self.provider = makeMiCloudProvider()
            startListening()
        }
        showToast(L10n.tr("已退出米家账号", "Signed out of Xiaomi Home"))
    }

    func shutdownCurrentProvider() {
        if let old = provider as? MiCloudProvider {
            Task { await old.shutdown() }
        } else if let old = provider as? HAWebSocketProvider {
            Task { await old.shutdown() }
        }
    }

    public func updateConnection(serverURL: String, token: String) {
        // An empty field caused by a failed read is not an instruction to erase the saved token.
        if credentialsNeedReading, homeBackend == .homeAssistant,
           token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            showToast(CredentialStoreError.unavailable.localizedDescription, isError: true)
            return
        }
        invalidateUndoContext()
        let normalized = HAWebSocketProvider.normalizeBaseURL(serverURL)
        if normalized != HAWebSocketProvider.normalizeBaseURL(serverURLString) {
            rememberHAInstanceId(forURL: normalized)
        }
        pendingHAAddressSuggestion = nil
        self.serverURLString = normalized
        let saved = KeychainHelper.saveToken(token, defaults: userDefaults, vault: credentialVault)
        pendingHAToken = saved ? nil : token
        credentialsNeedReading = false
        credentialIssue = saved ? nil : Self.unsavedCredentialIssue
        if !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.completeOnboarding()
        }
        if !saved { showToast(Self.unsavedCredentialIssue.message, isError: true) }
        if homeBackend != .homeAssistant || !(provider is HAWebSocketProvider) {
            switchBackend(.homeAssistant)
        } else if let haProvider = provider as? HAWebSocketProvider {
            Task {
                await haProvider.updateCredentials(baseURLString: normalized, token: token)
            }
        }
        if saved { showToast(L10n.tr("已保存并重新连接 Home Assistant", "Saved and reconnecting to Home Assistant")) }
    }

    /// The user chose `instance` (a tap in setup or settings, or 切换 on a suggestion).
    public func applyDiscoveredHAInstance(_ instance: HADiscoveredInstance, reconnectProvider: Bool = true) {
        if !discoveredHAInstances.contains(where: { $0.baseURL == instance.baseURL }) {
            discoveredHAInstances.insert(instance, at: 0)
        }
        if let uuid = instance.uuid {
            userDefaults.set(uuid, forKey: HAAddressPolicy.rememberedUUIDKey)
        }
        let normalizedCurrent = HAWebSocketProvider.normalizeBaseURL(serverURLString)
        if userDefaults.string(forKey: "home_name") == nil,
           !instance.locationName.isEmpty,
           instance.locationName != "Home Assistant" {
            self.homeName = instance.locationName
        }
        guard normalizedCurrent != instance.baseURL else { return }
        invalidateUndoContext()
        self.serverURLString = instance.baseURL
        if reconnectProvider, let haProvider = provider as? HAWebSocketProvider {
            let token = loadHACredentials()
            Task {
                await haProvider.updateCredentials(baseURLString: instance.baseURL, token: token)
            }
        }
    }

    @discardableResult
    public func discoverHomeAssistantOnLAN(autoApplyIfDefault: Bool = false) async -> [HADiscoveredInstance] {
        isDiscoveringHA = true
        defer { isDiscoveringHA = false }
        let found = await HADiscovery.discoverOnLAN(currentURLHint: serverURLString)
        self.discoveredHAInstances = found
        // A user who typed the address by hand never went through a suggestion; the moment LAN
        // discovery identifies the instance the app is connected to, pin its id so look-alikes
        // elsewhere are filtered later (#18).
        if let uuid = HAAddressPolicy.uuidToPin(
            discovered: found,
            currentURL: serverURLString,
            rememberedUUID: userDefaults.string(forKey: HAAddressPolicy.rememberedUUIDKey)
        ) {
            userDefaults.set(uuid, forKey: HAAddressPolicy.rememberedUUIDKey)
        }
        // Only pre-fills the address during first setup. With a token already saved, the user picks the
        // address, because connecting sends the token to it (#18).
        if autoApplyIfDefault, let first = found.first {
            let normalizedCurrent = HAWebSocketProvider.normalizeBaseURL(serverURLString)
            let isDefaultURL = (normalizedCurrent == KeychainHelper.defaultNASURL)
                || (userDefaults.string(forKey: "ha_server_url") == nil)
            let hasToken = !haTokenForCurrentSession.isEmpty
            if isDefaultURL && !hasToken && first.baseURL != normalizedCurrent {
                applyDiscoveredHAInstance(first, reconnectProvider: false)
            }
        }
        return found
    }

    /// Switches the visible Mi Home; nil shows every home's devices.
    public func selectMiHome(_ id: String?) {
        guard selectedMiHomeId != id else { return }
        invalidateUndoContext()
        if let id {
            userDefaults.set(id, forKey: MiCloudProvider.selectedHomeKey)
        } else {
            userDefaults.removeObject(forKey: MiCloudProvider.selectedHomeKey)
        }
        selectedMiHomeId = id
        selectedRoomId = nil
        refreshNow()
    }

    public func refreshNow() {
        if connectionIssue?.recovery == .renewingSession { return }
        if connectionIssue?.recovery == .retryRenewal {
            miSessionRenewalRetryDelay?.cancel()
            return
        }
        Task {
            await provider.refreshNow()
        }
    }
}
