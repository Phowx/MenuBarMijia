import Foundation
import Testing
@testable import MijiaCore

struct MiBridgeSessionShareTests {
    @Test("The bridge receives renewed service credentials and drops them on sign-out")
    func sharedSessionLifecycle() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: directory) }
        let source = directory.appendingPathComponent("mi_bridge")
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try manager.createDirectory(at: source, withIntermediateDirectories: false)
        try Data().write(to: source.appendingPathComponent("shared_session.py"))

        let share = MiBridgeSessionShare(directory: directory)
        var session = MiSession(userId: "12345", cUserId: "secondary", ssecurity: "fixture", serviceToken: "old")
        session.renewalToken = "account-token-fixture"
        try share.synchronize(with: session)
        #expect(!share.isEnabled)
        try share.enable(with: session)
        let mode = try manager.attributesOfItem(atPath: share.sessionFile.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)

        session.serviceToken = "renewed"
        try share.synchronize(with: session)
        func read() throws -> MiBridgeSessionShare.Session {
            try JSONDecoder().decode(MiBridgeSessionShare.Session.self, from: Data(contentsOf: share.sessionFile))
        }
        #expect(try read().serviceToken == "renewed")
        #expect(try Data(contentsOf: share.sessionFile).range(of: Data("account-token-fixture".utf8)) == nil)

        var other = session
        other.userId = "24680"
        #expect(throws: MiBridgeSessionShare.ShareError.self) { try share.synchronize(with: other) }
        #expect(try read().serviceToken == nil)
        try share.synchronize(with: session)
        #expect(try read().serviceToken == "renewed")

        try share.synchronize(with: nil)
        #expect(share.isEnabled)
        #expect(try read().userId == nil)
        #expect(try read().ssecurity == nil)
        #expect(try read().serviceToken == nil)
        try share.disable()
        #expect(!share.isEnabled)
    }
}
