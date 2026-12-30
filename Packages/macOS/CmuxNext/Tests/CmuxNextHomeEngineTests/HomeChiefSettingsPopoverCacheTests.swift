import AppKit
@testable import CmuxNextHomeEngine
import CmuxNextTestSupport
import Foundation
import Testing

@MainActor @Suite(.serialized, .closesItsWindows) struct HomeChiefSettingsPopoverCacheTests {
    @Test func resizeWhileHiddenIsNoOp() {
        _ = NSApplication.shared
        let popover = HomeChiefSettingsPopover(
            content: HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory, source: UnreachableChiefStub())
        )
        popover.resize()
        #expect(popover.resizeShowCount == 0)
    }

    @Test(.enabled(if: NSScreen.main != nil, "a popup opens only on a screen: run on a GUI host"))
    func skipsRedundantResizeCallsAndInvalidatesOnAnchorMove() {
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 900, height: 700), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let pill = NSView(frame: NSRect(x: 410, y: 640, width: 80, height: 24))
        window.contentView?.addSubview(pill)
        window.orderFront(nil)

        let popover = HomeChiefSettingsPopover(
            content: HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory, source: UnreachableChiefStub())
        )
        defer {
            popover.close()
            window.closeWithHomePopovers()
        }

        #expect(popover.show(relativeTo: pill, toggles: [pill]))
        #expect(popover.resizeShowCount == 0)

        // Repeated resize with unchanged anchor, window, and card size skips popup.show.
        popover.resize()
        popover.resize()
        #expect(popover.resizeShowCount == 0)

        // Moving the anchor invalidates placement and repositions once.
        pill.frame = NSRect(x: 460, y: 640, width: 80, height: 24)
        popover.resize()
        #expect(popover.resizeShowCount == 1)

        // Subsequent unchanged resize hits the updated placement cache.
        popover.resize()
        #expect(popover.resizeShowCount == 1)
    }
}

private struct UnreachableChiefStub: HomeChiefEngineSource {
    var isLocal: Bool { true }
    var place: String? { nil }
    func read() async throws(HomeChiefEngineError) -> HomeChiefSnapshot { throw .localUnreachable }
    func set(_ fields: [String: String?]) async throws(HomeChiefEngineError) -> HomeChiefSnapshot { throw .localUnreachable }
}
