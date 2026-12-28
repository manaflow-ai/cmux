import AppKit
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDesign
import CmuxNextTabs
import Testing

/// Regression tests for Chat <-> Terminal dead-text overlap during tab switches:
/// when `PaneContentView.show(_:)` takes a paint hold whose `whenFirstPainted` completes
/// synchronously (for example a `TerminalHostView` whose reveal frame lands during `install`),
/// `outgoing` must still be retired so both see-through views never remain visible in `contentHost`.
@MainActor @Suite struct PaneContentSyncPaintHoldOverlapTests {
    private final class StubParkableView: NSView, PaneParkableContent {
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
        }
        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    }

    private final class SyncGatedParkableView: NSView, PaneParkableContent, PaneFirstPaintGated {
        var awaitsFirstPaint = true
        var neverPainted = false
        var syncComplete = true
        private var pending: [() -> Void] = []

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
        }
        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        func whenFirstPainted(_ body: @escaping () -> Void) {
            if syncComplete {
                awaitsFirstPaint = false
                body()
            } else {
                pending.append(body)
            }
        }

        func flushPaint() {
            awaitsFirstPaint = false
            let callbacks = pending
            pending.removeAll()
            callbacks.forEach { $0() }
        }
    }

    @Test func synchronousPaintHoldRetiresOutgoingViewWithNoOverlap() {
        _ = NSApplication.shared
        let pane = PaneContentView(stripModel: TabStripModel())
        pane.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        pane.layoutSubtreeIfNeeded()

        let outgoing = StubParkableView(frame: pane.contentHost.bounds)
        pane.show(outgoing)
        #expect(!outgoing.isHidden)

        // Incoming tab reports `awaitsFirstPaint == true` during the hold check, then completes
        // synchronously inside `whenFirstPainted` (mirroring `TerminalHostView.whenRevealPainted`).
        let incoming = SyncGatedParkableView(frame: pane.contentHost.bounds)
        pane.show(incoming)

        #expect(pane.content === incoming)
        #expect(!incoming.isHidden)
        #expect(incoming.alphaValue == 1)
        #expect(outgoing.isHidden, "outgoing tab must be retired so its see-through text cannot overlap incoming")
        let visibleParkable = pane.contentHost.subviews.filter { !$0.isHidden && $0 is PaneParkableContent }
        #expect(visibleParkable.count == 1, "expected strictly 1 visible tab content view, got \(visibleParkable.count)")
        #expect(visibleParkable.first === incoming)
    }

    @Test func rapidSwitchesAcrossAsyncAndSyncHoldsLeaveStrictlyOneVisibleView() {
        _ = NSApplication.shared
        let pane = PaneContentView(stripModel: TabStripModel())
        pane.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        pane.layoutSubtreeIfNeeded()

        let chatA = StubParkableView(frame: pane.contentHost.bounds)
        let termB = SyncGatedParkableView(frame: pane.contentHost.bounds)
        let chatC = SyncGatedParkableView(frame: pane.contentHost.bounds)
        chatC.syncComplete = false

        pane.show(chatA)
        // Switch Chat A -> Terminal B (synchronous paint hold)
        pane.show(termB)
        // Switch Terminal B -> Chat C (async hold), then back to Chat A before Chat C finishes
        pane.show(chatC)
        pane.show(chatA)
        chatC.flushPaint()

        #expect(pane.content === chatA)
        let visibleParkable = pane.contentHost.subviews.filter { !$0.isHidden && $0 is PaneParkableContent }
        #expect(visibleParkable.count == 1, "expected strictly 1 visible tab content view after rapid switches, got \(visibleParkable.count)")
        #expect(visibleParkable.first === chatA)
        #expect(termB.isHidden)
        #expect(chatC.isHidden)
    }

    @Test func launchImageRetiresOutgoingChatImmediatelyInsteadOfHoldingOverPicture() {
        _ = NSApplication.shared
        let pane = PaneContentView(stripModel: TabStripModel())
        pane.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        pane.layoutSubtreeIfNeeded()

        let outgoing = StubParkableView(frame: pane.contentHost.bounds)
        pane.show(outgoing)
        #expect(!outgoing.isHidden)

        // Incoming cold/hibernated chat installs its saved picture before `pane.show(incoming)`:
        // `showLaunchImage` and `show(_:)` must retire `outgoing` immediately instead of holding it over the picture.
        pane.showLaunchImage(NSImage(size: NSSize(width: 800, height: 600)))
        let incoming = SyncGatedParkableView(frame: pane.contentHost.bounds)
        incoming.syncComplete = false
        pane.show(incoming)

        #expect(pane.paintHold.kept == nil, "paintHold must not keep outgoing chat over incoming launchImageView")
        #expect(outgoing.isHidden, "outgoing chat must be retired immediately so its text cannot double over launchImageView")
        #expect(pane.launchImageView != nil)
    }

    @Test func showLaunchImageDuringActivePaintHoldEndsHoldAndRetiresOutgoingChat() {
        _ = NSApplication.shared
        let pane = PaneContentView(stripModel: TabStripModel())
        pane.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        pane.layoutSubtreeIfNeeded()

        let outgoing = StubParkableView(frame: pane.contentHost.bounds)
        pane.show(outgoing)

        let incoming = SyncGatedParkableView(frame: pane.contentHost.bounds)
        incoming.syncComplete = false
        pane.show(incoming)
        #expect(pane.paintHold.kept === outgoing)

        // Async disk read delivers the incoming chat picture while the paint hold is still active.
        pane.showLaunchImage(NSImage(size: NSSize(width: 800, height: 600)))
        #expect(pane.paintHold.kept == nil, "showLaunchImage must end any active paint hold before adding the picture")
        #expect(outgoing.isHidden, "outgoing chat must be hidden before launchImageView paints underneath")
        #expect(pane.launchImageView != nil)
    }

    @Test func switchingBetweenReadyTabsRetiresOutgoingBeforeInstallingIncoming() {
        _ = NSApplication.shared
        let pane = PaneContentView(stripModel: TabStripModel())
        pane.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        pane.layoutSubtreeIfNeeded()

        final class ObserveOutgoingHiddenView: NSView, PaneParkableContent {
            weak var outgoing: NSView?
            var outgoingWasHiddenOnMove = false
            override func viewDidMoveToSuperview() {
                super.viewDidMoveToSuperview()
                if superview != nil { outgoingWasHiddenOnMove = outgoing?.isHidden == true }
            }
        }

        let chatA = StubParkableView(frame: pane.contentHost.bounds)
        pane.show(chatA)
        #expect(!chatA.isHidden)

        let chatB = ObserveOutgoingHiddenView(frame: pane.contentHost.bounds)
        chatB.outgoing = chatA
        pane.show(chatB)

        #expect(chatB.outgoingWasHiddenOnMove, "outgoing tab must be retired before incoming tab is installed to avoid simultaneous overlap")
        #expect(chatA.isHidden)
        #expect(!chatB.isHidden)
        #expect(pane.parked.contains { $0.view === chatA }, "retired outgoing tab must stay tracked in pane.parked")
    }
}
