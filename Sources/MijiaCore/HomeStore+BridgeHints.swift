import Foundation

/// Watch atomic replacements in the private bridge directory, including while UI polling is paused.
final class BridgeHintObserver {
    private let source: DispatchSourceFileSystemObject

    init?(_ directory: URL, onChange: @escaping @MainActor @Sendable () -> Void) {
        let fd = open(directory.path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        source.setCancelHandler { close(fd) }
        source.setEventHandler { MainActor.assumeIsolated { onChange() } }
        source.resume()
    }

    deinit { source.cancel() }
}

extension MiBridgeSessionShare {
    var hintFile: URL { directory.appendingPathComponent("app-cloud-426") }

    func hasRecentHint(for session: MiSession, now: Date = Date()) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: hintFile.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600,
              (attrs[.size] as? NSNumber)?.intValue == 36,
              let modified = attrs[.modificationDate] as? Date,
              (0...120).contains(now.timeIntervalSince(modified)),
              let data = try? Data(contentsOf: hintFile),
              let id = UUID(uuidString: String(decoding: data, as: UTF8.self)),
              let shared = try? JSONDecoder().decode(Session.self, from: Data(contentsOf: sessionFile))
        else { return false }
        return shared == Session(session, generation: id)
    }
}

extension HomeStore {
    func observeBridgeHints(_ share: MiBridgeSessionShare) {
        bridgeHintObserver = nil
        guard share.isEnabled else { return }
        bridgeHintObserver = BridgeHintObserver(share.directory) { [weak self] in
            self?.checkBridgeHint(share)
        }
        checkBridgeHint(share)
    }

    func checkBridgeHint(_ share: MiBridgeSessionShare) {
        guard homeBackend == .xiaomiCloud, let session = activeMiSession,
              pendingMiSession == nil, hasMiRenewalCredential,
              bridgeRefreshTask == nil, miSessionProbeTask == nil, miSessionRenewalTask == nil,
              lastBridgeRefresh.map({ $0.duration(to: .now) >= .seconds(300) }) ?? true,
              share.hasRecentHint(for: session) else { return }
        lastBridgeRefresh = .now
        recordMiAuth(.bridgeCheck)
        // The hint can request a read only. The provider must independently confirm
        // an auth error before the normal verified replacement flow can run.
        bridgeRefreshTask = Task { [weak self, provider] in
            guard !Task.isCancelled else { return }
            await provider.refreshNow()
            if !Task.isCancelled { self?.bridgeRefreshTask = nil }
        }
    }
}
