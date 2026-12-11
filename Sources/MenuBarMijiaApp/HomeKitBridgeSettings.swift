import AppKit
import Darwin
import Foundation
import MijiaCore
import SwiftUI

enum HomeKitBridgeAgent {
    enum State: Sendable {
        case checking
        case notInstalled
        case stopped
        case starting
        case running(Int)
        case unavailable

        var label: String {
            switch self {
            case .checking: L10n.tr("正在检查", "Checking")
            case .notInstalled: L10n.tr("未安装", "Not Installed")
            case .stopped: L10n.tr("已停止", "Stopped")
            case .starting: L10n.tr("等待进程启动", "Waiting for Process")
            case .running(let pid): "\(L10n.tr("运行中", "Running")) (PID \(pid))"
            case .unavailable: L10n.tr("无法读取服务状态", "Status Unavailable")
            }
        }

        var canStart: Bool {
            if case .stopped = self { return true }
            return false
        }

        var pid: Int? {
            if case .running(let pid) = self { return pid }
            return nil
        }

        var isLoaded: Bool {
            switch self {
            case .running, .starting: true
            default: false
            }
        }
    }

    enum Action: Sendable {
        case start, stop, restart
    }

    struct Snapshot: Sendable {
        let state: State
        let log: String?
    }

    private static let label = "io.github.phowx.mi-homekit-bridge"
    private static var domain: String { "gui/\(getuid())" }
    private static var target: String { "\(domain)/\(label)" }
    private static var plist: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    static var logFile: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/MiHomeKitBridge/bridge.log")
    }

    static func snapshot() -> Snapshot {
        Snapshot(state: (try? state()) ?? .unavailable, log: try? logTail())
    }

    static func perform(_ action: Action) throws {
        switch action {
        case .start:
            try requireSuccess("enable", target)
            try requireSuccess("bootstrap", domain, plist.path)
        case .stop:
            try requireSuccess("disable", target)
            try requireSuccess("bootout", target)
        case .restart:
            try requireSuccess("bootout", target)
            do {
                try requireSuccess("bootstrap", domain, plist.path)
            } catch {
                // launchd can still be tearing down the old instance after bootout returns.
                Thread.sleep(forTimeInterval: 0.3)
                if try run(["print", target]).code != 0 {
                    try requireSuccess("bootstrap", domain, plist.path)
                }
            }
        }
    }

    private static func state() throws -> State {
        guard FileManager.default.fileExists(atPath: plist.path) else { return .notInstalled }
        let result = try run(["print", target])
        guard result.code == 0 else {
            return result.code == 113 || result.output.contains("Could not find service") ? .stopped : .unavailable
        }
        for line in result.output.split(separator: "\n") {
            let field = line.trimmingCharacters(in: .whitespaces)
            if field.hasPrefix("pid = "), let pid = Int(field.dropFirst("pid = ".count)) {
                return .running(pid)
            }
        }
        return .starting
    }

    private static func logTail() throws -> String {
        let file = try FileHandle(forReadingFrom: logFile)
        defer { try? file.close() }
        let end = try file.seekToEnd()
        let bytes = min(end, 65_536)
        try file.seek(toOffset: end - bytes)
        let data = try file.read(upToCount: Int(bytes)) ?? Data()
        let text = String(decoding: data, as: UTF8.self)
        if bytes < end, let newline = text.firstIndex(of: "\n") {
            return String(text.suffix(from: text.index(after: newline)))
        }
        return text
    }

    private static func requireSuccess(_ arguments: String...) throws {
        let result = try run(arguments)
        guard result.code == 0 else {
            throw NSError(domain: "HomeKitBridge.launchctl", code: Int(result.code), userInfo: [
                NSLocalizedDescriptionKey: result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            ])
        }
    }

    private static func run(_ arguments: [String]) throws -> (code: Int32, output: String) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

struct HomeKitBridgeSettings: View {
    let store: HomeStore
    @State private var section: BridgeManagementSection = .service
    @State private var snapshot = HomeKitBridgeAgent.Snapshot(state: .checking, log: nil)
    @State private var busy = false
    @State private var refreshing = false
    @State private var error: String?
    @State private var sharesSession = false
    @State private var shareError: String?

    var body: some View {
        VStack {
            Picker(L10n.tr("桥接功能", "Bridge Features"), selection: $section) {
                ForEach(BridgeManagementSection.allCases, id: \.self) { page in
                    Text(page.title).tag(page)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 30)
            .padding(.vertical, 8)

            if section == .service {
                serviceView
            } else {
                HomeKitBridgeManagement(section: $section, servicePID: snapshot.state.pid)
            }
        }
        .task {
            sharesSession = store.sharesMiSessionWithBridge
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private var serviceView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Settings.rowSpacing) {
                SettingsSection(title: L10n.tr("运行状态", "Service Status")) {
                    Text(snapshot.state.label)
                        .monospacedDigit()
                        .accessibilityIdentifier("homekit-bridge-status")
                    HStack {
                        Button(L10n.tr("启动桥接", "Start Bridge")) { control(.start) }
                            .disabled(busy || !snapshot.state.canStart)
                        Button(L10n.tr("停止桥接", "Stop Bridge")) { control(.stop) }
                            .disabled(busy || !snapshot.state.isLoaded)
                        Button(L10n.tr("重启桥接", "Restart Bridge")) { control(.restart) }
                            .disabled(busy || !snapshot.state.isLoaded)
                        Button(L10n.tr("刷新状态", "Refresh Status")) { Task { await refresh() } }
                            .disabled(busy || refreshing)
                        if busy {
                            ProgressView().controlSize(.small)
                        }
                    }
                    if let error {
                        Text(error).foregroundStyle(.red).textSelection(.enabled)
                    }
                }
                SettingsSection(title: L10n.tr("米家授权", "Xiaomi Home Sign-in")) {
                    Text(sharesSession
                        ? L10n.tr("主程序重新扫码后，桥接会自动使用新授权。", "The bridge uses the new sign-in after you scan again in MenuBarMijia.")
                        : L10n.tr("让桥接使用主程序当前的米家授权。", "Use MenuBarMijia’s current Xiaomi Home sign-in for the bridge."))
                        .foregroundStyle(.secondary)
                    HStack {
                        Button(sharesSession ? L10n.tr("同步当前授权", "Sync Current Sign-in") : L10n.tr("使用主程序授权", "Use MenuBarMijia Sign-in")) {
                            shareSession(true)
                        }
                        .disabled(!store.canShareMiSessionWithBridge)
                        if sharesSession {
                            Button(L10n.tr("停止共享", "Stop Sharing")) { shareSession(false) }
                        }
                    }
                    if let message = shareError ?? store.miBridgeSessionShareError {
                        Text(message).foregroundStyle(.red)
                    } else if !store.canShareMiSessionWithBridge {
                        Text(L10n.tr("请先安装或升级桥接后台。", "Install or upgrade the bridge runtime first."))
                            .foregroundStyle(.secondary)
                    }
                }
                SettingsSection(title: L10n.tr("桥接日志", "Bridge Log")) {
                    if let log = snapshot.log, !log.isEmpty {
                        ScrollView([.horizontal, .vertical]) {
                            Text(log)
                                .font(.system(size: DesignTokens.TypeSize.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(minHeight: 200)
                        Button(L10n.tr("打开日志文件", "Open Log File")) {
                            NSWorkspace.shared.open(HomeKitBridgeAgent.logFile)
                        }
                    } else {
                        Text(L10n.tr("暂无桥接日志", "No bridge logs yet")).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 30)
            .padding(.bottom, 16)
        }
    }

    private func shareSession(_ enabled: Bool) {
        do {
            try store.setMiSessionSharingWithBridge(enabled)
            sharesSession = enabled
            shareError = nil
        } catch {
            shareError = error.localizedDescription
        }
    }

    private func refresh() async {
        guard !busy, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let result = await Task.detached { HomeKitBridgeAgent.snapshot() }.value
        if !busy {
            snapshot = result
        }
    }

    private func control(_ action: HomeKitBridgeAgent.Action) {
        guard !busy else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                try await Task.detached { try HomeKitBridgeAgent.perform(action) }.value
            } catch {
                self.error = error.localizedDescription
            }
            snapshot = await Task.detached { HomeKitBridgeAgent.snapshot() }.value
        }
    }
}
