import AppKit
@testable import MenuBarMijiaApp
import Testing

@MainActor
struct SettingsWindowResizeTests {
    @Test("Dragging the settings grip changes both dimensions and keeps the top-left corner fixed")
    func dragGrip() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 820, height: 650),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let grip = SettingsWindowResizeHandle.SettingsResizeGrip(frame: NSRect(x: 0, y: 0, width: 18, height: 18))
        window.contentView?.addSubview(grip)
        let original = window.frame
        let start = NSPoint(x: original.maxX - 8, y: original.minY + 8)
        let end = NSPoint(x: start.x - 50, y: start.y + 40)

        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: window.convertPoint(fromScreen: point), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
        }

        grip.mouseDown(with: try event(.leftMouseDown, at: start))
        grip.mouseDragged(with: try event(.leftMouseDragged, at: end))
        grip.mouseUp(with: try event(.leftMouseUp, at: end))
        #expect(window.frame.width == original.width - 50)
        #expect(window.frame.height == original.height - 40)
        #expect(window.frame.minX == original.minX)
        #expect(window.frame.maxY == original.maxY)
    }
}
