import AppKit
import Foundation
import MijiaCore
import SwiftUI

struct HomeKitBridgeLog: Equatable, Sendable {
    struct Entry: Identifiable, Equatable, Sendable {
        let id: UInt64
        let timestamp: String?
        let level: String?
        var message: String
    }

    let entries: [Entry]
    let hasContent: Bool
    let isTail: Bool

    static func read(from url: URL) throws -> Self? {
        let file: FileHandle
        do {
            file = try FileHandle(forReadingFrom: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        defer { try? file.close() }

        let end = try file.seekToEnd()
        let start = end - min(end, 65_536)
        let readOffset = start == 0 ? start : start - 1
        try file.seek(toOffset: readOffset)
        let data = try file.read(upToCount: Int(end - readOffset)) ?? Data()
        let startsAtLineBoundary = start == 0 || data.first == 0x0A
        let tail = data.dropFirst(start == 0 ? 0 : 1)
        let header = #/^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}(?:[,.]\d{3})?) ([A-Z]+) (.*)$/#
        var entries: [Entry] = []
        var offset = start
        for bytes in tail.split(separator: 0x0A, omittingEmptySubsequences: false) {
            let lineOffset = offset
            offset += UInt64(bytes.count) + 1
            if lineOffset == start && !startsAtLineBoundary { continue }
            if bytes.isEmpty && lineOffset == end { continue }
            let line = String(decoding: bytes.last == 0x0D ? bytes.dropLast() : bytes, as: UTF8.self)
            if let match = line.wholeMatch(of: header) {
                entries.append(Entry(id: lineOffset, timestamp: String(match.1),
                                     level: String(match.2), message: String(match.3)))
            } else if entries.isEmpty {
                if !line.isEmpty {
                    entries.append(Entry(id: lineOffset, timestamp: nil, level: nil, message: line))
                }
            } else {
                entries[entries.count - 1].message += "\n" + line
            }
        }
        return Self(entries: entries, hasContent: end > 0, isTail: start > 0)
    }

    static func clear(at url: URL) throws {
        // launchd keeps the log open for append. Truncate the same file instead of replacing it.
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.truncate(atOffset: 0)
    }

    func orderedEntries(newestFirst: Bool) -> [Entry] {
        newestFirst ? Array(entries.reversed()) : entries
    }
}

struct HomeKitBridgeLogView: View {
    @AppStorage("homeKitBridgeLogNewestFirst") private var newestFirst = true
    @State private var log: HomeKitBridgeLog?
    @State private var readError: String?
    @State private var actionError: String?
    @State private var confirmsClear = false
    @State private var clearing = false
    @State private var revision = 0

    var body: some View {
        SettingsSection(title: L10n.tr("桥接日志", "Bridge Log")) {
            HStack(spacing: 10) {
                Picker(L10n.tr("日志排序", "Log Order"), selection: $newestFirst) {
                    Text(L10n.tr("最新在前", "Newest First")).tag(true)
                    Text(L10n.tr("最早在前", "Oldest First")).tag(false)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()

                Spacer()

                Button {
                    NSWorkspace.shared.open(HomeKitBridgeAgent.logFile)
                } label: {
                    Label(L10n.tr("打开文件", "Open File"), systemImage: "doc.text")
                }
                .disabled(log == nil || clearing)

                Button(role: .destructive) {
                    confirmsClear = true
                } label: {
                    Label(L10n.tr("清空日志", "Clear Log"), systemImage: "trash")
                }
                .disabled(log?.hasContent != true || clearing)
            }

            if let error = actionError ?? readError {
                Text(error)
                    .font(.system(size: DesignTokens.TypeSize.caption))
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            Group {
                if let log, !log.entries.isEmpty {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(log.orderedEntries(newestFirst: newestFirst)) { entry in
                                logRow(entry)
                            }
                        }
                        .padding(.horizontal, 12)
                    }
                    .id(newestFirst)
                } else {
                    Text(L10n.tr("暂无桥接日志", "No bridge logs yet"))
                        .foregroundStyle(.secondary)
                        .padding(12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .frame(minHeight: 80, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.inset))
            .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.inset))

            if log?.isTail == true {
                Text(L10n.tr("这里只显示日志末尾，打开文件可查看完整记录。", "Showing the end of the log. Open the file for the full history."))
                    .font(.system(size: DesignTokens.TypeSize.caption))
                    .foregroundStyle(.secondary)
            }
        }
        .alert(L10n.tr("清空桥接日志？", "Clear the bridge log?"), isPresented: $confirmsClear) {
            Button(L10n.tr("取消", "Cancel"), role: .cancel) {}
            Button(L10n.tr("清空日志", "Clear Log"), role: .destructive) { clear() }
        } message: {
            Text(L10n.tr("这会删除现有日志，桥接会继续记录新事件。", "Existing log entries will be deleted. The bridge will continue to record new events."))
        }
        .task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func logRow(_ entry: HomeKitBridgeLog.Entry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let timestamp = entry.timestamp, let level = entry.level {
                HStack(spacing: 10) {
                    Text(verbatim: timestamp)
                        .foregroundStyle(.secondary)
                    Text(verbatim: level)
                        .fontWeight(.semibold)
                        .foregroundStyle(levelColor(level))
                }
            }
            Text(verbatim: entry.message)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: DesignTokens.TypeSize.caption, design: .monospaced))
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func levelColor(_ level: String) -> Color {
        switch level {
        case "WARNING": .orange
        case "ERROR", "CRITICAL": .red
        default: .secondary
        }
    }

    private func refresh() async {
        guard !clearing else { return }
        let requestedRevision = revision
        let result = await Task.detached(priority: .utility) {
            Result { try HomeKitBridgeLog.read(from: HomeKitBridgeAgent.logFile) }
        }.value
        guard !Task.isCancelled, !clearing, revision == requestedRevision else { return }
        switch result {
        case .success(let updated):
            if log != updated { log = updated }
            readError = nil
        case .failure(let error):
            readError = L10n.tr("读取日志失败：\(error.localizedDescription)", "Could not read the log: \(error.localizedDescription)")
        }
    }

    private func clear() {
        guard !clearing else { return }
        clearing = true
        revision += 1
        actionError = nil
        Task {
            do {
                try await Task.detached(priority: .utility) {
                    try HomeKitBridgeLog.clear(at: HomeKitBridgeAgent.logFile)
                }.value
                log = nil
                readError = nil
            } catch {
                actionError = L10n.tr("清空日志失败：\(error.localizedDescription)", "Could not clear the log: \(error.localizedDescription)")
            }
            clearing = false
            await refresh()
        }
    }
}
