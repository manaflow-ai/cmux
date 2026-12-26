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
    @Test func completionCanStartTheNextHoldWithoutLosingItsViewsOrCallbacks() {
        for synchronous in [true, false] {
            let host = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
            let outgoing = StubParkableView(frame: host.bounds)
            let first = SyncGatedParkableView(frame: host.bounds)
            let second = SyncGatedParkableView(frame: host.bounds)
            first.syncComplete = synchronous
            second.syncComplete = false
            host.addSubview(outgoing)
            host.addSubview(first)
            host.addSubview(second)
            let hold = PanePaintHold(owner: "test.pane.reentrant-hold")
            var secondEnded = 0
            var secondRetired = 0
            hold.begin(outgoing: outgoing, incoming: first, in: host, release: { $0.removeFromSuperview() }, ended: {
                hold.begin(outgoing: first, incoming: second, in: host, release: { $0.removeFromSuperview() },
                           ended: { secondEnded += 1 })
                #expect(hold.afterHold(of: first) { secondRetired += 1 })
            })
            if !synchronous { first.flushPaint() }

            #expect(outgoing.superview == nil)
            #expect(hold.kept === first)
            #expect(first.alphaValue == 1)
            #expect(second.alphaValue == 0)
            #expect(secondRetired == 0, "the prior hold drained the newer hold's callback")

            second.flushPaint()
            #expect(hold.kept == nil)
            #expect(first.superview == nil)
            #expect(second.alphaValue == 1)
            #expect(secondEnded == 1)
            #expect(secondRetired == 1)
            hold.cancel()
        }
    }

}
