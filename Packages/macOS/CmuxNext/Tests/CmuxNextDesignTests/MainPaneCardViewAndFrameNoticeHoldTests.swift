import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite(.closesItsWindows) struct MainPaneCardViewAndFrameNoticeHoldTests {
    @Test func mainPaneCardSkipsUnchangedFrameAndCornerCallbacks() {
        let card = MainPaneCardView(frame: NSRect(x: 10, y: 20, width: 300, height: 200))
        var frameCalls = 0
        var clipCalls = 0
        card.onFrameChange = { frameCalls += 1 }
        card.onClipChange = { clipCalls += 1 }

        // Setting the exact same origin/size does not fire onFrameChange.
        card.setFrameOrigin(NSPoint(x: 10, y: 20))
        card.setFrameSize(NSSize(width: 300, height: 200))
        #expect(frameCalls == 0)

        card.setFrameOrigin(NSPoint(x: 12, y: 20))
        card.setFrameSize(NSSize(width: 320, height: 200))
        #expect(frameCalls == 2)

        // Setting cornerRadius from 0 -> 12 toggles masksToBounds once and fires onClipChange once.
        #expect(card.setCornerRadius(12))
        #expect(card.layer?.cornerRadius == 12)
        #expect(card.layer?.masksToBounds == true)
        #expect(clipCalls == 1)

        // Repeating the same cornerRadius or clipsSlidingDock is a no-op.
        #expect(!card.setCornerRadius(12))
        card.clipsSlidingDock = false
        #expect(clipCalls == 1)

        // Back to 0 clears masksToBounds and fires onClipChange once.
        #expect(card.setCornerRadius(0))
        #expect(card.layer?.masksToBounds == false)
        #expect(clipCalls == 2)
    }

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
