import AppKit
import CoreImage
import Foundation
import MijiaCore
import SwiftUI

enum BridgeManagementSection: String, CaseIterable {
    case service, discovery, mappings, pairing

    var title: String {
        switch self {
        case .service: L10n.tr("运行与日志", "Service & Log")
        case .discovery: L10n.tr("设备发现", "Discovery")
        case .mappings: L10n.tr("配件映射", "Mappings")
        case .pairing: L10n.tr("配对", "Pairing")
        }
    }
}

private enum BridgeRuntime {
    struct Mapping: Decodable, Identifiable, Sendable {
        let aid: Int
        let name: String
        let kind: String
        let backend: String
        let did: String
        let source: String
        let command_value: Int?
        var id: Int { aid }

        var switchLabel: String {
            let command = command_value.map { " · \(L10n.tr("指令", "Command")) \($0)" } ?? ""
            return "#\(aid) · \(name)\(command)"
        }
    }

    struct Catalog: Decodable, Sendable {
        let revision: String
        let mappings: [Mapping]
    }

    struct Device: Codable, Identifiable, Sendable {
        let did: String
        let name: String
        let model: String
        let online: Bool?
        var id: String { did }
    }

    struct Pairing: Decodable, Sendable {
        let name: String
        let paired: Bool
        let pid: Int?
        let pin: String?
        let uri: String?
    }

    struct Draft: Identifiable, Sendable {
        let id = UUID()
        let aid: Int?
        let name: String
        let source: String
        let revision: String
    }

    struct Edit: Encodable, Sendable {
        let aid: Int?
        let source: String
        let revision: String
    }

    struct Merge: Encodable, Sendable {
        struct Pair: Encodable, Sendable {
            let on_aid: Int
            let off_aid: Int
            let name: String
        }
        let revision: String
        let pairs: [Pair]
    }

    struct ProbeProperty: Decodable, Sendable {
        let siid: Int
        let piid: Int
        let value: String

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            siid = try values.decode(Int.self, forKey: .siid)
            piid = try values.decode(Int.self, forKey: .piid)
            if let boolean = try? values.decode(Bool.self, forKey: .value) {
                value = boolean.description
            } else if let number = try? values.decode(Double.self, forKey: .value) {
                value = number.formatted()
            } else if let text = try? values.decode(String.self, forKey: .value) {
                value = text
            } else {
                value = "—"
            }
        }

        private enum CodingKeys: String, CodingKey { case siid, piid, value }
    }

    private struct Source: Decodable { let source: String }
    private struct SaveResult: Decodable { let changed: Bool }

    static func catalog() throws -> Catalog { try request("catalog") }
    static func discover() throws -> [Device] { try request("discover") }
    static func pairing() throws -> Pairing { try request("pairing") }

    static func draft(_ device: Device, revision: String) throws -> Draft {
        let draft: Source = try request("draft", input: JSONEncoder().encode(device))
        return Draft(aid: nil, name: device.name, source: draft.source, revision: revision)
    }

    static func probe(_ edit: Edit) throws -> [String: ProbeProperty] {
        try request("probe", input: JSONEncoder().encode(edit))
    }

    static func save(_ edit: Edit) throws -> Bool {
        let result: SaveResult = try request("save", input: JSONEncoder().encode(edit))
        return result.changed
    }

    static func merge(_ edit: Merge) throws -> Bool {
        let result: SaveResult = try request("merge-switches", input: JSONEncoder().encode(edit))
        return result.changed
    }

    static func restartIfLoaded() throws {
        if HomeKitBridgeAgent.snapshot().state.isLoaded { try HomeKitBridgeAgent.perform(.restart) }
    }

    private static func request<Result: Decodable>(_ action: String, input: Data? = nil) throws -> Result {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MiHomeKitBridge", isDirectory: true)
        let process = Process()
        process.executableURL = root.appendingPathComponent(".venv/bin/python")
        process.arguments = [root.appendingPathComponent("run_bridge.py").path, "manage", action]
        process.currentDirectoryURL = root

        let output = Pipe()
        process.standardOutput = output
        // A file keeps diagnostics separate from JSON and avoids a second pipe blocking the helper.
        let diagnosticURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: diagnosticURL, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: diagnosticURL) }
        let diagnostics = try FileHandle(forUpdating: diagnosticURL)
        defer { try? diagnostics.close() }
        process.standardError = diagnostics
        let stdin = Pipe()
        if input != nil {
            process.standardInput = stdin
        }
        try process.run()
        if let input {
            do {
                try stdin.fileHandleForWriting.write(contentsOf: input)
                try stdin.fileHandleForWriting.close()
            } catch {
                try? stdin.fileHandleForWriting.close()
                process.waitUntilExit()
                throw error
            }
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            try diagnostics.seek(toOffset: 0)
            let reasons = try diagnostics.readToEnd() ?? Data()
            let message = String(decoding: reasons, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw NSError(domain: "HomeKitBridge.Management", code: Int(process.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: message.isEmpty ? L10n.tr("桥接管理操作失败", "Bridge operation failed") : message
            ])
        }
        return try JSONDecoder().decode(Result.self, from: data)
    }
}

struct HomeKitBridgeManagement: View {
    @Binding var section: BridgeManagementSection
    let servicePID: Int?
    @State private var catalog: BridgeRuntime.Catalog?
    @State private var discovered: [BridgeRuntime.Device] = []
    @State private var pairing: BridgeRuntime.Pairing?
    @State private var draft: BridgeRuntime.Draft?
    @State private var showingMerge = false
    @State private var search = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Settings.rowSpacing) {
                if let error {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                }
                switch section {
                case .service: EmptyView()
                case .discovery: discoveryView
                case .mappings: mappingsView
                case .pairing: pairingView
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 30)
            .padding(.bottom, 16)
        }
        .task(id: section) {
            search = ""
            if section != .mappings { error = nil }
            busy = false
            if section == .pairing {
                while !Task.isCancelled {
                    await reloadPairing()
                    try? await Task.sleep(for: .seconds(3))
                }
            } else {
                await reload()
            }
        }
        .sheet(item: $draft) { draft in
            MappingEditor(draft: draft) { message in
                self.draft = nil
                error = message
                if section == .mappings {
                    Task { await reload() }
                } else {
                    section = .mappings
                }
            }
        }
        .sheet(isPresented: $showingMerge) {
            if let catalog {
                SwitchMergeEditor(catalog: catalog) { message in
                    showingMerge = false
                    error = message
                    Task { await reload() }
                }
            }
        }
    }

    private var discoveryView: some View {
        SettingsSection(title: L10n.tr("米家设备", "Mi Home Devices")) {
            HStack {
                TextField(L10n.tr("按设备名或型号搜索", "Search by name or model"), text: $search)
                Button(L10n.tr("重新发现", "Discover Again")) { Task { await reload() } }
                    .disabled(busy)
            }
            if busy { ProgressView().controlSize(.small) }
            ForEach(discovered.filter { matches($0.name, $0.model) }) { device in
                HStack {
                    VStack(alignment: .leading) {
                        Text(device.name)
                        Text(device.model).font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    let count = catalog?.mappings.filter { $0.did == device.did }.count ?? 0
                    if let online = device.online {
                        Text(online ? L10n.tr("在线", "Online") : L10n.tr("离线", "Offline"))
                            .foregroundStyle(.secondary)
                    }
                    if count > 0 {
                        Text("\(count) \(L10n.tr("个配件", "accessories"))").foregroundStyle(.secondary)
                    }
                    Button(L10n.tr("新建映射", "New Mapping")) { Task { await createDraft(for: device) } }
                        .disabled(busy || catalog == nil)
                }
                Divider()
            }
        }
    }

    private var mappingsView: some View {
        SettingsSection(title: L10n.tr("已配置的配件", "Configured Accessories")) {
            HStack {
                if let catalog {
                    Text("\(catalog.mappings.count) \(L10n.tr("个配件", "accessories"))")
                }
                Spacer()
                Button(L10n.tr("从设备发现添加", "Add from Discovery")) { section = .discovery }
                Button(L10n.tr("刷新列表", "Refresh List")) { Task { await reload() } }.disabled(busy)
            }
            TextField(L10n.tr("按名称或编号搜索", "Search by name or ID"), text: $search)
            if (catalog?.mappings.filter { $0.kind == "momentary_switch" }.count ?? 0) >= 2 {
                Button(L10n.tr("组合点按开关", "Combine Momentary Switches")) { showingMerge = true }
                    .disabled(busy)
            }
            if busy { ProgressView().controlSize(.small) }
            ForEach((catalog?.mappings ?? []).filter { matches($0.name, String($0.aid)) }) { mapping in
                HStack {
                    VStack(alignment: .leading) {
                        Text(mapping.name)
                        Text("#\(mapping.aid) · \(mapping.kind) · \(mapping.backend)")
                            .font(.system(size: DesignTokens.TypeSize.caption))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(L10n.tr("编辑映射", "Edit Mapping")) {
                        guard let revision = catalog?.revision else { return }
                        draft = .init(aid: mapping.aid, name: mapping.name, source: mapping.source, revision: revision)
                    }
                    .disabled(busy)
                }
                Divider()
            }
        }
    }

    @ViewBuilder
    private var pairingView: some View {
        SettingsSection(title: L10n.tr("Apple「家庭」配对", "Apple Home Pairing")) {
            if let pairing {
                Text(pairing.name).fontWeight(.semibold)
                if pairing.paired {
                    Label(L10n.tr("桥已配对", "Bridge is paired"), systemImage: "checkmark.circle.fill")
                } else if let servicePID, pairing.pid == servicePID, let pin = pairing.pin {
                    Text(L10n.tr("在 iPhone 或 iPad 的「家庭」中添加配件，扫描二维码或手动输入配对码。",
                                 "Add an accessory in Home on your iPhone or iPad. Scan the code or enter it manually."))
                    HStack {
                        if let uri = pairing.uri, let image = qrImage(uri) {
                            Image(decorative: image, scale: 1, orientation: .up)
                                .interpolation(.none)
                                .resizable()
                                .frame(width: 144, height: 144)
                                .padding(20)
                                .background(.white)
                                .accessibilityLabel(L10n.tr("HomeKit 配对二维码", "HomeKit pairing QR code"))
                        }
                        VStack(alignment: .leading) {
                            Text(pin).monospacedDigit().textSelection(.enabled)
                            Button(L10n.tr("复制配对码", "Copy Pairing Code")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(pin, forType: .string)
                            }
                        }
                    }
                } else {
                    Text(servicePID == nil
                         ? L10n.tr("请先在「运行与日志」启动桥接。", "Start the bridge from Service & Log.")
                         : L10n.tr("正在等待桥生成配对码。", "Waiting for the bridge to publish its pairing code."))
                }
            }
            Button(L10n.tr("刷新配对信息", "Refresh Pairing Info")) { Task { await reloadPairing() } }
        }
    }

    private func qrImage(_ uri: String) -> CGImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(uri.utf8), forKey: "inputMessage")
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }

    private func matches(_ name: String, _ detail: String) -> Bool {
        search.isEmpty || name.localizedCaseInsensitiveContains(search) || detail.localizedCaseInsensitiveContains(search)
    }

    private func reload() async {
        guard !busy else { return }
        let target = section
        busy = true
        defer { if !Task.isCancelled && section == target { busy = false } }
        do {
            let updated = try await Task.detached { try BridgeRuntime.catalog() }.value
            guard !Task.isCancelled, section == target else { return }
            catalog = updated
            if target == .discovery {
                let devices = try await Task.detached { try BridgeRuntime.discover() }.value
                if !Task.isCancelled && section == target { discovered = devices }
            }
        } catch {
            if !Task.isCancelled && section == target { self.error = error.localizedDescription }
        }
    }

    private func reloadPairing() async {
        guard !busy else { return }
        busy = true
        defer { if !Task.isCancelled && section == .pairing { busy = false } }
        do {
            let updated = try await Task.detached { try BridgeRuntime.pairing() }.value
            guard !Task.isCancelled, section == .pairing else { return }
            pairing = updated
            error = nil
        } catch {
            if !Task.isCancelled && section == .pairing { self.error = error.localizedDescription }
        }
    }

    private func createDraft(for device: BridgeRuntime.Device) async {
        guard !busy, let revision = catalog?.revision else { return }
        busy = true
        defer { busy = false }
        do {
            draft = try await Task.detached { try BridgeRuntime.draft(device, revision: revision) }.value
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct SwitchMergeEditor: View {
    let catalog: BridgeRuntime.Catalog
    let onSaved: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var onID = 0
    @State private var offID = 0
    @State private var name = ""
    @State private var busy = false
    @State private var failure: String?

    private var switches: [BridgeRuntime.Mapping] { catalog.mappings.filter { $0.kind == "momentary_switch" } }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Settings.rowSpacing) {
            Text(L10n.tr("组合点按开关", "Combine Momentary Switches"))
                .font(.system(size: DesignTokens.TypeSize.title, weight: .semibold))
            TextField(L10n.tr("组合开关名称", "Combined Switch Name"), text: $name)
            picker(L10n.tr("打开时触发", "On Command"), selection: $onID, candidates: switches.filter { $0.aid != offID })
            picker(L10n.tr("关闭时触发", "Off Command"), selection: $offID, candidates: switches.filter { $0.aid != onID })
            Text(L10n.tr("保留打开通道的配件编号，关闭通道的旧配件将从 Apple「家庭」移除。引用旧配件的场景或自动化可能需要调整。开关显示上次接受的指令。",
                         "The On accessory keeps its ID. The old Off accessory is removed from Apple Home, so scenes and automations that reference it may need changes. The switch shows the last accepted command."))
                .foregroundStyle(.secondary)
            if let failure { Text(failure).foregroundStyle(.red) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(L10n.tr("取消", "Cancel")) { dismiss() }
                Button(L10n.tr("合并配件", "Combine Accessories"), action: save)
                    .disabled(onID == 0 || offID == 0 || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 520)
        .disabled(busy)
        .interactiveDismissDisabled(busy)
    }

    private func picker(_ title: String, selection: Binding<Int>, candidates: [BridgeRuntime.Mapping]) -> some View {
        Picker(title, selection: selection) {
            Text(L10n.tr("请选择配件", "Select an Accessory")).tag(0)
            ForEach(candidates) { Text($0.switchLabel).tag($0.aid) }
        }
    }

    private func save() {
        busy = true
        failure = nil
        let edit = BridgeRuntime.Merge(revision: catalog.revision, pairs: [.init(on_aid: onID, off_aid: offID, name: name)])
        Task {
            defer { busy = false }
            do {
                let changed = try await Task.detached { try BridgeRuntime.merge(edit) }.value
                do {
                    if changed { try await Task.detached { try BridgeRuntime.restartIfLoaded() }.value }
                    onSaved(nil)
                } catch {
                    onSaved(L10n.tr("配件已合并，重启失败。", "Accessories were combined, but restart failed.")
                            + " " + error.localizedDescription)
                }
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

private struct MappingEditor: View {
    let draft: BridgeRuntime.Draft
    let onSaved: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var source: String
    @State private var status: String?
    @State private var failure: String?
    @State private var busy = false

    init(draft: BridgeRuntime.Draft, onSaved: @escaping (String?) -> Void) {
        self.draft = draft
        self.onSaved = onSaved
        _source = State(initialValue: draft.source)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Settings.rowSpacing) {
            Text(draft.name).font(.system(size: DesignTokens.TypeSize.title, weight: .semibold))
            Text(L10n.tr("编辑单个配件的类型、连接方式和 MIoT 属性。配件编号由桥保留；保存后正在运行的桥会重启。",
                         "Edit one accessory’s type, connection and MIoT properties. The bridge preserves its ID and restarts after changes."))
                .foregroundStyle(.secondary)
            TextEditor(text: $source)
                .font(.system(size: DesignTokens.TypeSize.caption, design: .monospaced))
                .border(Color(nsColor: .separatorColor))
                .frame(minHeight: 220)
                .disabled(busy)
                .onChange(of: source) { _, _ in
                    status = nil
                    failure = nil
                }
            if let status { Text(status).textSelection(.enabled) }
            if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Button(L10n.tr("只读试探", "Read Test")) { run(save: false) }
                    .disabled(busy)
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(L10n.tr("取消", "Cancel")) { dismiss() }.disabled(busy)
                Button(L10n.tr("保存映射", "Save Mapping")) { run(save: true) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy)
            }
        }
        .padding(24)
        .frame(minWidth: 580, minHeight: 400)
        .interactiveDismissDisabled(busy)
    }

    private func run(save: Bool) {
        guard !busy else { return }
        busy = true
        status = nil
        failure = nil
        let edit = BridgeRuntime.Edit(aid: draft.aid, source: source, revision: draft.revision)
        Task {
            defer { busy = false }
            do {
                if save {
                    let changed = try await Task.detached { try BridgeRuntime.save(edit) }.value
                    do {
                        if changed {
                            try await Task.detached { try BridgeRuntime.restartIfLoaded() }.value
                        }
                        onSaved(nil)
                    } catch {
                        onSaved(L10n.tr("映射已保存，重启失败。", "The mapping was saved, but restart failed.")
                                + " " + error.localizedDescription)
                    }
                } else {
                    let values = try await Task.detached { try BridgeRuntime.probe(edit) }.value
                    status = values.sorted(by: { $0.key < $1.key }).map { key, prop in
                        "\(key) [\(prop.siid), \(prop.piid)] = \(prop.value)"
                    }.joined(separator: "\n")
                }
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
