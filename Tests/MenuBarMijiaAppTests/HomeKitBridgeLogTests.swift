import Darwin
import Foundation
@testable import MenuBarMijiaApp
import Testing

struct HomeKitBridgeLogTests {
    @Test("Reversing the log keeps traceback lines with the entry")
    func orderPreservesMultilineEntries() throws {
        try withLogFile { url in
            let text = """
                2026-12-12 09:00:00,001 INFO Bridge started
                2026-12-12 09:00:01,002 ERROR Read failed
                Traceback (most recent call last):
                  Source line
                """
            try Data(text.utf8).write(to: url)
            let contents = try HomeKitBridgeLog.read(from: url)
            let log = try #require(contents)
            #expect(log.orderedEntries(newestFirst: false).map(\.level) == ["INFO", "ERROR"])
            let descending = log.orderedEntries(newestFirst: true)
            #expect(descending.map(\.level) == ["ERROR", "INFO"])
            #expect(descending.first?.timestamp == "2026-12-12 09:00:01,002")
            #expect(descending.first?.message == "Read failed\nTraceback (most recent call last):\n  Source line")
        }
    }

    @Test("An incomplete line at the start of the log tail is skipped")
    func ignoresCutLine() throws {
        try withLogFile { url in
            let text = String(repeating: "a", count: 65_536) + "\n2026-12-12 09:00:00 INFO Complete\n"
            try Data(text.utf8).write(to: url)
            let contents = try HomeKitBridgeLog.read(from: url)
            let log = try #require(contents)
            #expect(log.isTail)
            #expect(log.entries.map(\.message) == ["Complete"])
        }
    }

    @Test("Clearing a log preserves the writer's open file descriptor")
    func clearingKeepsActiveWriter() throws {
        try withLogFile { url in
            let missing = try HomeKitBridgeLog.read(from: url)
            #expect(missing == nil)
            try Data("old entry\n".utf8).write(to: url)
            let fd = open(url.path, O_WRONLY | O_APPEND)
            try #require(fd >= 0)
            let writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? writer.close() }

            try HomeKitBridgeLog.clear(at: url)
            let empty = try HomeKitBridgeLog.read(from: url)
            let cleared = try #require(empty)
            #expect(!cleared.hasContent)
            try writer.write(contentsOf: Data("new entry\n".utf8))
            let updated = try HomeKitBridgeLog.read(from: url)
            let fresh = try #require(updated)
            #expect(fresh.entries.map(\.message) == ["new entry"])
        }
    }

    private func withLogFile(_ test: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try test(directory.appendingPathComponent("bridge.log"))
    }
}
