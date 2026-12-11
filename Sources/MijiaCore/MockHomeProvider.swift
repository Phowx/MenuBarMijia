import Foundation

// MARK: - Mock Provider for Testing & Instant Previews

public actor MockHomeProvider: HomeProvider {
    private var snapshot: SynthesizedHome
    private var continuation: AsyncStream<HomeProviderEvent>.Continuation?
    public private(set) var executedCommands: [DeviceCommand] = []
    /// Every polling context the store sent, in order (#26).
    public private(set) var pollingContexts: [PollingContext] = []
    public var shouldFailCommands: Bool = false

    public init(snapshot: SynthesizedHome = .init()) {
        self.snapshot = snapshot
    }

    public func setShouldFail(_ fail: Bool) {
        self.shouldFailCommands = fail
    }

    public func setPollingContext(_ context: PollingContext) async {
        pollingContexts.append(context)
    }

    public nonisolated func events() -> AsyncStream<HomeProviderEvent> {
        AsyncStream { cont in
            Task {
                await self.register(cont)
            }
        }
    }

    private func register(_ cont: AsyncStream<HomeProviderEvent>.Continuation) {
        self.continuation = cont
        cont.yield(.statusChanged(.connected))
        cont.yield(.snapshotUpdated(snapshot))
    }

    public func execute(_ command: DeviceCommand) async throws {
        if shouldFailCommands {
            throw HomeProviderError.serviceCallFailed(500, "模拟网络失败")
        }
        executedCommands.append(command)
    }

    public func refreshNow() async {
        continuation?.yield(.snapshotUpdated(snapshot))
    }

    public func updateSnapshot(_ next: SynthesizedHome) {
        self.snapshot = next
        continuation?.yield(.snapshotUpdated(next))
    }

    private var sensorHistoryByDevice: [String: [SensorHistorySample]] = [:]

    public func setSensorHistory(_ samples: [SensorHistorySample], forDevice deviceId: String) {
        sensorHistoryByDevice[deviceId] = samples
    }

    public func fetchSensorHistory(
        deviceId: String,
        window: SensorHistoryWindow,
        now: Date
    ) async -> [SensorHistorySample] {
        sensorHistoryByDevice[deviceId] ?? []
    }

    private var cameraStreamByDevice: [String: CameraStreamSource] = [:]

    public func setCameraStream(_ source: CameraStreamSource, forDevice deviceId: String) {
        cameraStreamByDevice[deviceId] = source
    }

    public func resolveCameraStream(for device: SmartDevice) async throws -> CameraStreamSource {
        if shouldFailCommands {
            throw HomeProviderError.serviceCallFailed(500, "模拟网络失败")
        }
        if let source = cameraStreamByDevice[device.id] {
            return source
        }
        throw HomeProviderError.serviceCallFailed(404, "No camera stream configured for this device")
    }
}
