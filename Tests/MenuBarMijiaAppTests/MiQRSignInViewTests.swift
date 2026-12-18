import AppKit
import SwiftUI
import Testing
import MijiaCore
@testable import MenuBarMijiaApp

@MainActor
struct MiQRSignInViewTests {
    private actor LoginTransport: MiHTTPTransport {
        private(set) var paths: [String] = []

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = try #require(request.url)
            paths.append(url.path)
            let body: String
            var headers: [String: String] = [:]
            switch url.path {
            case "/longPolling/loginUrl":
                body = #"{"qr":"https://qr.example/image","loginUrl":"https://qr.example/login","lp":"https://lp.example/poll","timeout":30}"#
            case "/poll":
                // Allow SwiftUI to replace the loading view before confirming.
                try await Task.sleep(for: .milliseconds(150))
                body = #"{"userId":42,"ssecurity":"c3M=","location":"https://sts.example/sts"}"#
            case "/sts":
                try await Task.sleep(for: .milliseconds(100))
                headers["Set-Cookie"] = "serviceToken=fixture; path=/; domain=.example"
                body = "ok"
            default:
                throw URLError(.badURL)
            }
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers))
            return (Data(body.utf8), response)
        }
    }

    @Test("Connection settings show a fixed-height log without growing the onboarding card")
    func diagnosticsLayout() throws {
        let suite = "test.mi-auth-layout.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(HomeBackend.xiaomiCloud.rawValue, forKey: "home_backend")
        MiSessionStore.save(MiSession(userId: "42", cUserId: "c", ssecurity: "fixture", serviceToken: "fixture"), defaults: defaults)
        let store = HomeStore(provider: MockHomeProvider(snapshot: PanelTestHome.defaultHome()), defaultsSuiteName: suite)
        func height(diagnostics: Bool) -> CGFloat {
            let view = MiAccountSection(store: store, showsDiagnostics: diagnostics).frame(width: 380)
            return NSHostingView(rootView: view).fittingSize.height
        }
        let original = height(diagnostics: false)
        let expanded = height(diagnostics: true)
        #expect(expanded >= original + 148)
        for _ in 0..<100 { store.recordMiAuth(.qrWaiting) }
        #expect(height(diagnostics: true) == expanded)
        #expect(height(diagnostics: false) == original)
    }

    @Test("The first displayed ticket survives loading, scan and confirmation without refreshing")
    func firstTicket() async throws {
        let transport = LoginTransport()
        let suite = "test.qr-diagnostics.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let store = HomeStore(provider: MockHomeProvider(snapshot: PanelTestHome.defaultHome()), defaultsSuiteName: suite)
        var completed: [MiSession] = []
        let view = MiQRSignInView(region: "cn", store: store, makeLogin: {
            MiAccountLogin(transport: transport, redirectlessTransport: transport)
        }, onCancel: {}, onComplete: { completed.append($0) })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 400),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: view)
        window.contentView = host
        defer { window.contentView = nil }
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if !completed.isEmpty { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(completed.map(\.userId) == ["42"])
        #expect(store.miAuthDiagnostics.map(\.event) == [.qrComplete, .qrConfirmed, .qrWaiting, .qrStart])
        #expect(await transport.paths == ["/longPolling/loginUrl", "/poll", "/sts"])
    }
}
