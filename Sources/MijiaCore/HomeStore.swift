import Foundation
import Observation

public struct ToastNotice: Equatable, Sendable {
    public let id: UUID
    public var message: String
    public var isError: Bool

    public init(id: UUID = UUID(), message: String, isError: Bool = false) {
        self.id = id
        self.message = message
        self.isError = isError
    }
}

public struct UndoBanner: Equatable, Sendable {
    public let id: UUID
    public var title: String
    public var restoreCommands: [DeviceCommand]
    public var previousDevices: [SmartDevice]
    /// Explicit window for actions outside the panel (automation, #59); nil uses the device-count rule.
    public var duration: TimeInterval?

    public init(
        id: UUID = UUID(),
        title: String,
        restoreCommands: [DeviceCommand],
        previousDevices: [SmartDevice],
        duration: TimeInterval? = nil
    ) {
        self.id = id
        self.title = title
        self.restoreCommands = restoreCommands
        self.previousDevices = previousDevices
        self.duration = duration
    }
}

@Observable
@MainActor
public final class HomeStore {
    public static let shared = HomeStore()

    public internal(set) var connectionStatus: ConnectionStatus = .connecting
    public internal(set) var connectionIssue: ConnectionIssue?
    /// Kept separate so a successful network refresh cannot hide a failed credential save.
    public internal(set) var credentialIssue: ConnectionIssue?
    public internal(set) var credentialsNeedReading = false
    public internal(set) var lastSnapshotAt: Date?
    public internal(set) var rooms: [RoomArea] = []
    /// Mi Home 家庭 list from the cloud backend; empty elsewhere.
    public internal(set) var homes: [HomeOption] = []
    public internal(set) var selectedMiHomeId: String? = UserDefaults.standard.string(forKey: MiCloudProvider.selectedHomeKey)
    public internal(set) var devices: [SmartDevice] = []
    public internal(set) var environmentReadings: [EnvironmentReading] = []
    public internal(set) var scenes: [HomeScene] = []
    public internal(set) var hasReceivedInitialSnapshot = false

    public var selectedRoomId: String? = nil // nil = 全部 / 常用
    public var expandedDeviceId: String? = nil
    public var focusedDeviceId: String? = nil
    public var isOptionKeyPressed: Bool = false
    public var isShowingSettings: Bool = false
    public var isShowingMiRescan = false

    let userDefaults: UserDefaults

    public var hideOfflineDevices: Bool {
        didSet { userDefaults.set(hideOfflineDevices, forKey: "hide_offline_devices") }
    }

    public var enableGlobalHotkey: Bool {
        didSet {
            userDefaults.set(enableGlobalHotkey, forKey: "enable_global_hotkey")
            onGlobalHotkeyPreferenceChanged?(enableGlobalHotkey)
        }
    }

    public var isCompactGridMode: Bool {
        didSet { userDefaults.set(isCompactGridMode, forKey: "compact_grid_mode") }
    }

    public var favoriteDeviceIds: Set<String> {
        didSet {
            userDefaults.set(Array(favoriteDeviceIds), forKey: "favorite_device_ids")
        }
    }

    public var favoriteOrder: [String] {
        didSet {
            userDefaults.set(favoriteOrder, forKey: "favorite_order")
        }
    }

    public var hiddenDeviceIds: Set<String> {
        didSet {
            userDefaults.set(Array(hiddenDeviceIds), forKey: "hidden_device_ids")
        }
    }

    /// Per-device choice for 全关; a missing entry means the default from `joinsAllOffByDefault` (#23).
    public var allOffOverrides: [String: Bool] {
        didSet { userDefaults.set(allOffOverrides, forKey: "all_off_overrides") }
    }

    var haSwitchTypes: [String: String]

    public var menuBarDisplayMode: MenuBarDisplayMode {
        didSet { userDefaults.set(menuBarDisplayMode.rawValue, forKey: "menubar_display_mode") }
    }

    public var menuBarTargetId: String {
        didSet { userDefaults.set(menuBarTargetId, forKey: "menubar_target_id") }
    }

    public var enableSafetyAlerts: Bool {
        didSet { userDefaults.set(enableSafetyAlerts, forKey: "enable_safety_alerts") }
    }

    public var homeName: String {
        didSet { userDefaults.set(homeName, forKey: "home_name") }
    }

    public var appLanguagePreference: AppLanguagePreference = .system {
        didSet {
            userDefaults.set(appLanguagePreference.rawValue, forKey: "app_language")
            syncEffectiveLanguage()
        }
    }

    public private(set) var effectiveLanguage: AppLanguage = .zhHans

    public var miCloudRegion: MiCloudRegion = .cn {
        didSet {
            userDefaults.set(miCloudRegion.rawValue, forKey: "mi_cloud_region")
        }
    }

    /// Test seam for the manual-control debounce window (sliders fire continuously, #113).
    var controlDebounceInterval: Duration = .milliseconds(280)

    /// Persisted flag set once the user finishes or dismisses the first-launch onboarding guide.
    public var hasCompletedOnboarding: Bool = false {
        didSet { userDefaults.set(hasCompletedOnboarding, forKey: "has_completed_onboarding") }
    }

    /// Transient flag allowing the user to reopen the onboarding guide from Settings at any time.
    public var isShowingOnboarding: Bool = false

    public var shouldShowOnboarding: Bool {
        if isShowingOnboarding { return true }
        if credentialIssue != nil { return false }
        guard !hasCompletedOnboarding, devices.isEmpty else { return false }
        if case .connected = connectionStatus { return false }
        let hasMiSession = (miSessionMaskedUserId != nil)
        let hasHAToken = !((try? KeychainHelper.loadTokenChecked(defaults: userDefaults, vault: credentialVault)) ?? "").isEmpty
        return !hasMiSession && !hasHAToken
    }

    public func completeOnboarding() {
        hasCompletedOnboarding = true
        isShowingOnboarding = false
    }

    public func reopenOnboarding() {
        isShowingSettings = false
        isShowingOnboarding = true
    }

    public var serverURLString: String {
        didSet {
            userDefaults.set(serverURLString, forKey: "ha_server_url")
            syncSensorHistoryScope()
        }
    }

    public internal(set) var homeBackend: HomeBackend {
        didSet {
            userDefaults.set(homeBackend.rawValue, forKey: "home_backend")
            syncSensorHistoryScope()
        }
    }

    public internal(set) var miSessionMaskedUserId: String?
    var activeMiSession: MiSession?
    public internal(set) var miBridgeSessionShareError: String?
    var pendingMiSession: MiSession?
    var pendingHAToken: String?
    let credentialVault: CredentialVault?
    let cloudAPIFactory: MiCloudProvider.APIFactory
    var renewMiSession: @Sendable (MiSession) async throws -> MiSession = { try await MiAccountLogin().renew($0) }
    @ObservationIgnored var miSessionRenewalTask: Task<Void, Never>?
    @ObservationIgnored var miSessionRenewalRetryDelay: Task<Void, Never>?
    var miSessionScopeIdentifier: String? {
        didSet { syncSensorHistoryScope() }
    }

    public private(set) var toastNotice: ToastNotice?
    public internal(set) var undoBanner: UndoBanner?
    public var onSafetyAlert: ((SafetyAlert) -> Void)?
    public var onGlobalHotkeyPreferenceChanged: ((Bool) -> Void)?

    public var onOpenCameraLiveView: ((SmartDevice) -> Void)?
    public internal(set) var activeLiveCameraDeviceId: String?
    public static let cameraStreamURLsKey = "camera_stream_urls_v1"
    public static let automaticUpdateCheckInterval: TimeInterval = 6 * 3600
    public internal(set) var updateState: AppUpdateState = .idle
    /// Legacy updater helpers remain independently testable; this personal app has no update
    /// UI or background checker, and never restores a previous build's automatic-update opt-in.
    public var automaticallyChecksForUpdates: Bool = false
    public var onTerminateForUpdate: (() -> Void)?
    public var updater: AppUpdater
    /// Local energy history fed by provider snapshots (#62).
    public let energyHistory: EnergyHistory
    /// Local + cloud merged history for temperature and humidity sensors.
    public let sensorHistory: SensorHistory
    var updateTask: Task<Void, Never>?
    var activeUpdateAttemptID: UUID?


    public internal(set) var discoveredHAInstances: [HADiscoveredInstance] = []
    /// Another Home Assistant address found after disconnects; only used if the user taps 切换 (#18).
    public internal(set) var pendingHAAddressSuggestion: HADiscoveredInstance?
    var dismissedHAAddressURLs: Set<String> = []
    public internal(set) var isDiscoveringHA: Bool = false

    var provider: any HomeProvider
    var controlContextID = UUID()
    let isTestEnvironment: Bool
    var eventTask: Task<Void, Never>?
    /// Panel open, Mac awake, Low Power Mode; the provider paces polling with it (#26).
    public internal(set) var pollingContext = PollingContext()
    var pollingContextSync: Task<Void, Never>?
    var debounceTasks: [String: Task<Void, Never>] = [:]
    var undoTimerTask: Task<Void, Never>?
    private var toastTimerTask: Task<Void, Never>?
    var optimisticLockUntil: [String: ContinuousClock.Instant] = [:]
    public static let deviceAliasesKey = "device_aliases"
    var rawDeviceNames: [String: String] = [:]

    var lowBatteryAlertedAt: [String: Date] = [:]
    var activeSinceByDeviceId: [String: Date] = [:]
    var longRunAlertedForSession: Set<String> = []

    static let lastManualLightIdKey = "last_manual_light_id"
    /// Last light the user switched on by hand; the 柔和夜灯 fallback uses it instead of "主卧" (#36).
    var lastManuallyUsedLightId: String?
    /// A legacy 主卧/阳台 menu-bar mode was migrated; pick the first temperature sensor when readings arrive.
    var pendingLegacyMenuBarTargetMigration = false
    var previousOnlineDeviceIds: Set<String> = []

    public init(
        provider: (any HomeProvider)? = nil,
        defaultsSuiteName: String? = nil,
        updater: AppUpdater? = nil,
        credentialVault: CredentialVault? = nil,
        cloudAPIFactory: @escaping MiCloudProvider.APIFactory = { MiCloudClient(session: $0) }
    ) {
        let ud = defaultsSuiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
        self.userDefaults = ud
        self.credentialVault = credentialVault
        self.cloudAPIFactory = cloudAPIFactory
        let isTestEnvironment = (provider != nil || defaultsSuiteName != nil)
        self.isTestEnvironment = isTestEnvironment
        self.updater = updater ?? AppUpdater()
        self.energyHistory = EnergyHistory(defaults: ud)
        self.sensorHistory = SensorHistory(defaults: ud)
        // ≤1.0.6 mirrored credentials into plain `UserDefaults`; move them into the Keychain before any read (#16).
        if !isTestEnvironment && ud === UserDefaults.standard {
            KeychainHelper.migratePlaintextCredentialsToKeychain(defaults: ud)
        }
        let boolOrDefaultTrue = { (key: String) -> Bool in
            ud.object(forKey: key) == nil ? true : ud.bool(forKey: key)
        }
        self.automaticallyChecksForUpdates = false
        ud.removeObject(forKey: "automatically_checks_for_updates")

        let savedLangPref = ud.string(forKey: "app_language").flatMap(AppLanguagePreference.init(rawValue:)) ?? .system
        self.appLanguagePreference = savedLangPref
        let initialEffective: AppLanguage = (self.isTestEnvironment && savedLangPref == .system)
            ? .zhHans
            : savedLangPref.resolved()
        self.effectiveLanguage = initialEffective
        if !self.isTestEnvironment {
            L10n.currentLanguage = initialEffective
        }

        let miSessionResult = Result { try MiSessionStore.loadChecked(defaults: ud, vault: credentialVault) }
        let initialMiSession = try? miSessionResult.get()
        self.activeMiSession = initialMiSession
        let savedRegion = ud.string(forKey: "mi_cloud_region").flatMap(MiCloudRegion.init(rawValue:))
            ?? initialMiSession.flatMap { MiCloudRegion(rawValue: $0.region.lowercased()) }
            ?? .cn
        self.miCloudRegion = savedRegion

        let savedURL = ud.string(forKey: "ha_server_url") ?? KeychainHelper.defaultNASURL
        self.serverURLString = savedURL
        let storedBackend = ud.string(forKey: "home_backend")
        let wasDemo = storedBackend == "demo"
        let initialBackend = HomeBackend(rawValue: storedBackend ?? "")
            ?? (wasDemo && initialMiSession != nil ? .xiaomiCloud : .homeAssistant)
        if wasDemo { ud.set(initialBackend.rawValue, forKey: "home_backend") }
        self.homeBackend = initialBackend
        self.miSessionMaskedUserId = initialMiSession?.maskedUserId
        self.miSessionScopeIdentifier = initialMiSession?.historyScopeIdentifier
        self.selectedMiHomeId = ud.string(forKey: MiCloudProvider.selectedHomeKey)
        self.homeName = ud.string(forKey: "home_name") ?? KeychainHelper.localizedDefaultHomeName
        self.hasCompletedOnboarding = !wasDemo && ud.bool(forKey: "has_completed_onboarding")
        if wasDemo { ud.removeObject(forKey: "has_completed_onboarding") }
        self.hideOfflineDevices = ud.bool(forKey: "hide_offline_devices")
        self.enableGlobalHotkey = boolOrDefaultTrue("enable_global_hotkey")
        self.enableSafetyAlerts = boolOrDefaultTrue("enable_safety_alerts")
        self.isCompactGridMode = (ud.object(forKey: "compact_grid_mode") as? Bool) ?? true
        self.menuBarTargetId = ud.string(forKey: "menubar_target_id") ?? "auto:primary"
        self.lastManuallyUsedLightId = ud.string(forKey: Self.lastManualLightIdKey)
        self.lowBatteryAlertedAt = Self.loadLowBatteryAlertedAt(from: ud)

        let savedModeRaw = ud.string(forKey: "menubar_display_mode")
        if let savedModeRaw, let mode = MenuBarDisplayMode(rawValue: savedModeRaw) {
            self.menuBarDisplayMode = mode
        } else if let savedModeRaw, MenuBarDisplayMode.legacyTemperatureRawValues.contains(savedModeRaw) {
            // ≤1.0.x stored 主卧/阳台 modes. Keep the user on a temperature readout, but let the
            // generic sensor option pick whichever sensor exists in this home (#36).
            self.menuBarDisplayMode = .sensorTemperature
            ud.set(MenuBarDisplayMode.sensorTemperature.rawValue, forKey: "menubar_display_mode")
            let savedTarget = ud.string(forKey: "menubar_target_id")
            self.pendingLegacyMenuBarTargetMigration = savedTarget == nil || savedTarget == "auto:primary"
        } else {
            self.menuBarDisplayMode = .sensorTemperature
        }

        if let savedFavs = ud.stringArray(forKey: "favorite_device_ids") {
            self.favoriteDeviceIds = Set(savedFavs)
        } else {
            self.favoriteDeviceIds = []
        }
        self.favoriteOrder = ud.stringArray(forKey: "favorite_order") ?? []
        if let savedHidden = ud.stringArray(forKey: "hidden_device_ids") {
            self.hiddenDeviceIds = Set(savedHidden)
        } else {
            self.hiddenDeviceIds = []
        }
        self.allOffOverrides = ud.dictionary(forKey: "all_off_overrides") as? [String: Bool] ?? [:]
        self.haSwitchTypes = ud.dictionary(forKey: Self.haSwitchTypesKey) as? [String: String] ?? [:]

        let haTokenResult = Result { try KeychainHelper.loadTokenChecked(defaults: ud, vault: credentialVault) }
        let initialHAToken = (try? haTokenResult.get()) ?? ""
        if initialBackend == .xiaomiCloud, case .failure(let error) = miSessionResult {
            self.credentialIssue = ConnectionIssue(error: error)
            self.credentialsNeedReading = true
        } else if initialBackend == .homeAssistant, case .failure(let error) = haTokenResult {
            self.credentialIssue = ConnectionIssue(error: error)
            self.credentialsNeedReading = true
        }
        if let provider {
            self.provider = provider
        } else if initialBackend == .xiaomiCloud {
            nonisolated(unsafe) let sessionDefaults = ud
            self.provider = MiCloudProvider(sessionLoader: {
                try MiSessionStore.loadChecked(defaults: sessionDefaults, vault: credentialVault)
            }, apiFactory: cloudAPIFactory)
        } else {
            self.provider = HAWebSocketProvider(baseURLString: savedURL, token: initialHAToken)
        }
        if provider == nil, initialBackend == .homeAssistant, !isTestEnvironment {
            self.provider = makeHAProvider(baseURLString: savedURL, token: initialHAToken)
        }
        syncSensorHistoryScope()
        startListening()
        if case .success(let session) = miSessionResult {
            syncMiBridgeSession(session)
        }
        retiredTimerData = userDefaults.data(forKey: RetiredAssistantData.timerStorageKey)
        RetiredAssistantData.cleanPreferences(in: ud)
        if !isTestEnvironment { RetiredAssistantData.cleanCredentials() }
        if provider == nil, !wasDemo {
            Task { [weak self] in
                _ = await self?.discoverHomeAssistantOnLAN(autoApplyIfDefault: true)
            }
        }
    }

    /// Re-resolves `effectiveLanguage` and pushes it to `L10n`; also called from the language
    /// preference setter and from localization extensions (#52).
    func syncEffectiveLanguage() {
        let next: AppLanguage = (isTestEnvironment && appLanguagePreference == .system)
            ? .zhHans
            : appLanguagePreference.resolved()
        effectiveLanguage = next
        if !isTestEnvironment {
            L10n.currentLanguage = next
        }
        if homeName == "我的家" || homeName == "My Home" {
            let localizedDefault = next == .en ? "My Home" : "我的家"
            if homeName != localizedDefault {
                homeName = localizedDefault
            }
        }
    }

    public func showToast(_ message: String, isError: Bool = false) {
        let notice = ToastNotice(message: message, isError: isError)
        self.toastNotice = notice
        toastTimerTask?.cancel()
        toastTimerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.8))
            guard !Task.isCancelled else { return }
            if self?.toastNotice?.id == notice.id {
                self?.toastNotice = nil
            }
        }
    }

    // MARK: - Command Execution & Optimistic Locks

    func executeDeviceCommand(_ command: DeviceCommand) async throws {
        try await provider.execute(command)
    }

    func lockOptimistic(_ deviceId: String, duration: Duration) {
        optimisticLockUntil[deviceId] = ContinuousClock.now.advanced(by: duration)
    }

    // A button-based undo remains available after the short banner expires.
    var lastActionUndo: (title: String, restore: [DeviceCommand], at: Date)?
    public var lastActionAt: Date? { lastActionUndo?.at }
    static let undoWindow: TimeInterval = 10 * 60

    /// Legacy language-created timers are never scheduled by this build. Keep the original
    /// bytes until the user explicitly clears them, including malformed records.
    public internal(set) var retiredTimerData: Data?
    public var retiredTimers: [RetiredTimer] { RetiredAssistantData.timers(from: retiredTimerData) }
    public func clearRetiredTimers() {
        userDefaults.removeObject(forKey: RetiredAssistantData.timerStorageKey)
        retiredTimerData = nil
    }
}
