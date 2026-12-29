import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite(.closesItsWindows) struct MainPaneCardViewAndFrameNoticeHoldTests {
    @Test func frameNoticeHoldReleasesHeldViewsAndNotifiesReadersOnAncestorMove() {
        final class HostRoot: NSView, FrameNoticeReadersHosting {
            let frameNoticeReaders = FrameNoticeReaders()
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let root = HostRoot(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView = root
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        container.postsFrameChangedNotifications = true
        let reader = NSView(frame: NSRect(x: 10, y: 10, width: 80, height: 80))
        var ancestorMoves = 0
        root.frameNoticeReaders.add(reader) { ancestorMoves += 1 }
        container.addSubview(reader)
        root.addSubview(container)

        let hold = FrameNoticeHold()
        // Empty release is a clean no-op.
        hold.release()
        #expect(!hold.isHolding)

        hold.hold([container])
        #expect(hold.isHolding)
        #expect(!container.postsFrameChangedNotifications)

        // Stationary frame does not notify reader.
        hold.noteFrame()
        #expect(ancestorMoves == 0)

        // Moving the ancestor shifts the reader in window coordinates without changing reader.frame.
        container.setFrameOrigin(NSPoint(x: 40, y: 0))
        hold.noteFrame()
        #expect(ancestorMoves == 1)

        // notifyGeometryChange notifies registered readers directly.
        root.frameNoticeReaders.notifyGeometryChange()
        #expect(ancestorMoves == 2)

        hold.release()
        #expect(!hold.isHolding)
        #expect(container.postsFrameChangedNotifications)
    }
}
