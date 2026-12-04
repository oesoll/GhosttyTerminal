import AppKit
import GhosttyKit
import XCTest
@testable import GhosttyTerminal

/// 엔진의 프레임 시계가 창이 있는 화면을 따르는가: 창에 붙을 때, 창이 다른 화면으로 갈 때, 화면 구성이 바뀔 때.
/// 실제로 화면을 옮기거나 끄지는 못하므로 AppKit이 그때 보내는 알림을 보내고, 엔진에 넘어간 값을 본다.
@MainActor
final class DisplaySyncTests: XCTestCase {
    private var sent: [UInt32] = []
    private var original: ((ghostty_surface_t, UInt32) -> Void)!

    override func setUp() async throws {
        original = GhosttyTerminalView.setDisplayID
        GhosttyTerminalView.setDisplayID = { [weak self] surface, id in
            MainActor.assumeIsolated { self?.sent.append(id) }
            self?.original(surface, id)
        }
    }

    override func tearDown() async throws {
        GhosttyTerminalView.setDisplayID = original
    }

    func testTheSurfaceFollowsTheScreenItsWindowIsOn() throws {
        _ = NSApplication.shared
        try XCTSkipUnless(GhosttyRuntime.shared.isAvailable, "libghostty did not initialise")
        let screen = try XCTUnwrap(NSScreen.main, "no screen to put a window on")
        let id = try XCTUnwrap(screen.ghosttyDisplayID)
        let view = GhosttyTerminalView(launch: .init(command: "/bin/cat", workingDirectory: NSHomeDirectory()),
                                       theme: .fallback, initialSize: NSSize(width: 400, height: 100))
        defer { view.terminate() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100), styleMask: [.borderless],
                              backing: .buffered, defer: false, screen: screen)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let deadline = Date().addingTimeInterval(5)
        while view.surface == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        try XCTSkipIf(view.surface == nil, "the surface did not start")
        sent = []
        window.contentView = view
        XCTAssertEqual(sent.last, id, "joining a window did not tell the engine its screen")
        sent = []
        NotificationCenter.default.post(name: NSWindow.didChangeScreenNotification, object: window)
        XCTAssertEqual(sent, [id], "moving to another screen did not reach the engine")
        sent = []
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertEqual(sent, [id], "a change of screens (one unplugged, one woken) did not reach the engine")
        sent = []
        NotificationCenter.default.post(name: NSWindow.didChangeScreenNotification, object: NSWindow())
        XCTAssertEqual(sent, [], "another window's move is not this surface's")
    }
}
