import AppKit
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import QuartzCore
import Testing

/// Wave 29E regression suite for pane horizontal tab switching:
/// 1. Abandoning an active paint hold never flashes the waiting incoming view or parks `kept` on return.
/// 2. `handOff` retires the abandoned incoming view before restoring its unseen placement.
/// 3. Mixed tab switches (tab-row-sharing chat <-> non-sharing browser/page) install at exact final height
///    with 0 spurious ±stripHeight resizes and update `contentHost.frame` synchronously.
/// 4. Same-geometry warm switches do not trigger redundant `PaneContentView.needsLayout` passes.
/// 5. `PaneTrailingSlots.record` preserves closed-tab pruning while fast-pathing unchanged tab buffers.
@MainActor @Suite(.serialized, .closesItsWindows)
struct PaneTabSwitchZeroFlickerTests {
    final class StubParkableView: NSView, PaneParkableContent {
        var hideCount = 0
        override var isHidden: Bool {
            didSet { if isHidden && !oldValue { hideCount += 1 } }
        }
    }

    final class UnseenGatedParkableView: NSView, PaneParkableContent, PaneFirstPaintGated, PanePaintHoldUnseen {
        var awaitsFirstPaint = true
        var unseenActive = false
        var endUnseenSawVisible = false
        var events: [String] = []
        private var waiters: [() -> Void] = []

        func whenFirstPainted(_ body: @escaping () -> Void) {
            if !awaitsFirstPaint { body() } else { waiters.append(body) }
        }

        func drawUnseenForPaintHold() -> Bool {
            unseenActive = true
            events.append("drawUnseen")
            return true
        }

        func endDrawingUnseen() {
            guard unseenActive else { return }
            unseenActive = false
            if !isHidden { endUnseenSawVisible = true }
            events.append("endUnseen(hidden=\(isHidden))")
        }

        override var isHidden: Bool {
            didSet { if isHidden != oldValue { events.append("hidden=\(isHidden)") } }
        }

        func finishPaint() {
            awaitsFirstPaint = false
            let run = waiters
            waiters = []
            run.forEach { $0() }
        }
    }

    final class TabRowSharingChatStub: NSView, PaneParkableContent, PaneTabRowSharing {
        var tabRowToolsWidth: CGFloat? = 128
        var tabRowToolsNeed: CGFloat? = 128
        var onTabRowToolsChange: (() -> Void)?
        var tabRowTakesLoneTab: Bool { false }
        func setTabRow(height: CGFloat, trailingInset: CGFloat) {}
    }

    private func makeWindowedPane(tabs: [TabItem] = [TabItem(id: TabID("a"), title: "A"), TabItem(id: TabID("b"), title: "B"), TabItem(id: TabID("c"), title: "C")]) -> (NSWindow, PaneContentView) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let pane = PaneContentView(stripModel: TabStripModel(tabs: tabs), reveal: LaunchReveal(deadline: .zero))
        pane.barOrder = .aboveToolbar
        pane.frame = window.contentLayoutRect
        window.contentView = pane
        window.orderFrontRegardless()
        pane.layoutSubtreeIfNeeded()
        return (window, pane)
    }

    @Test func switchingBackToKeptTabDuringPaintHoldPreservesKeptAndNeverFlashesIncoming() {
        let (window, pane) = makeWindowedPane()
        defer { window.orderOut(nil); window.close() }

        let chatA = StubParkableView(frame: pane.contentHost.bounds)
        let chatB = UnseenGatedParkableView(frame: pane.contentHost.bounds)

        pane.show(chatA)
        pane.layoutSubtreeIfNeeded()
        let hidesBefore = chatA.hideCount

        // Switch to cold Chat B: Chat A stays kept, Chat B waits unseen.
        pane.show(chatB)
        #expect(pane.paintHold.kept === chatA)
        #expect(chatB.unseenActive)

        // Immediately switch back to Chat A before Chat B finishes painting.
        pane.show(chatA)
        #expect(pane.paintHold.kept == nil)
        #expect(chatA.hideCount == hidesBefore, "returning to kept tab must never hide/park it")
        #expect(!chatB.endUnseenSawVisible, "abandoned incoming tab must be retired hidden BEFORE endDrawingUnseen: \(chatB.events)")
        #expect(chatB.isHidden && chatB.alphaValue == 1)
        #expect(!chatA.isHidden && pane.content === chatA)
        let visible = pane.contentHost.subviews.filter { !$0.isHidden && $0 is PaneParkableContent }
        #expect(visible.count == 1 && visible.first === chatA)
    }

    @Test func switchingToThirdReadyTabDuringPaintHoldRetiresAbandonedIncomingUnseen() {
        let (window, pane) = makeWindowedPane()
        defer { window.orderOut(nil); window.close() }

        let chatA = StubParkableView(frame: pane.contentHost.bounds)
        let chatB = UnseenGatedParkableView(frame: pane.contentHost.bounds)
        let chatC = StubParkableView(frame: pane.contentHost.bounds)

        pane.show(chatA)
        pane.layoutSubtreeIfNeeded()
        pane.show(chatB)
        var afterHoldRan = false
        #expect(pane.paintHold.afterHold(of: chatA) { afterHoldRan = true })

        // Switch directly to ready Chat C while Chat B is still held unseen.
        pane.show(chatC)
        #expect(pane.paintHold.kept == nil)
        #expect(!chatB.endUnseenSawVisible, "abandoned incoming tab flashed visible before retirement: \(chatB.events)")
        #expect(chatA.isHidden && chatB.isHidden && !chatC.isHidden)
        #expect(afterHoldRan, "afterHold callback for replaced outgoing tab must still fire")
        let visible = pane.contentHost.subviews.filter { !$0.isHidden && $0 is PaneParkableContent }
        #expect(visible.count == 1 && visible.first === chatC)
    }

    @Test func handOffDuringRapidColdSwitchesRetiresAbandonedIncomingBeforeEndDrawingUnseen() {
        let (window, pane) = makeWindowedPane()
        defer { window.orderOut(nil); window.close() }

        let chatA = StubParkableView(frame: pane.contentHost.bounds)
        let chatB = UnseenGatedParkableView(frame: pane.contentHost.bounds)
        let chatC = UnseenGatedParkableView(frame: pane.contentHost.bounds)

        pane.show(chatA)
        pane.layoutSubtreeIfNeeded()
        pane.show(chatB)
        pane.show(chatC)

        #expect(pane.paintHold.kept === chatA)
        #expect(!chatB.endUnseenSawVisible, "handOff must retire abandoned incoming view hidden BEFORE endDrawingUnseen: \(chatB.events)")
        #expect(chatB.isHidden && chatB.alphaValue == 1)
        chatC.finishPaint()
        #expect(!chatC.isHidden && chatA.isHidden && chatB.isHidden)
    }

    @Test func mixedTabSwitchFromTabRowSharerToNonSharerNeverResizesIncomingView() {
        let (window, pane) = makeWindowedPane()
        defer { window.orderOut(nil); window.close() }

        let chat = TabRowSharingChatStub(frame: pane.bounds)
        let page = StubParkableView(frame: pane.contentHost.bounds)

        // Warm both tabs.
        pane.show(page)
        pane.layoutSubtreeIfNeeded()
        let settledPageSize = page.frame.size
        let settledNonSharingHost = pane.contentHost.frame

        pane.show(chat)
        pane.layoutSubtreeIfNeeded()
        #expect(pane.contentHost.frame.height > settledNonSharingHost.height, "setup: tab-row-sharing chat should fill pane height")

        var recordedSizes: [CGSize] = []
        page.postsFrameChangedNotifications = true
        let token = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: page, queue: nil) { _ in
            MainActor.assumeIsolated { recordedSizes.append(page.frame.size) }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        for _ in 0..<5 {
            pane.show(page)
            #expect(pane.contentHost.frame == settledNonSharingHost, "contentHost must sync synchronously inside show(_:)")
            pane.layoutSubtreeIfNeeded()
            #expect(page.frame.size == settledPageSize)

            pane.show(chat)
            pane.layoutSubtreeIfNeeded()
        }

        #expect(recordedSizes.isEmpty, "switching from tab-row-sharing chat to non-sharing tab spuriously resized view: \(recordedSizes)")
    }

    @Test func sameGeometryWarmSwitchSkipsRedundantPaneLayout() {
        let items = (0..<10).map { TabItem(id: TabID("t\($0)"), title: "Tab \($0)") }
        let (window, pane) = makeWindowedPane(tabs: items)
        defer { window.orderOut(nil); window.close() }

        let views = items.map { _ in StubParkableView(frame: pane.contentHost.bounds) }
        for view in views {
            pane.show(view)
            pane.layoutSubtreeIfNeeded()
        }

        var layoutRequestedCount = 0
        for round in 0..<2 {
            for view in views {
                pane.show(view)
                if pane.needsLayout { layoutRequestedCount += 1 }
                pane.layoutSubtreeIfNeeded()
                #expect(!view.isHidden && view.frame == pane.contentHost.bounds, "round \(round): view must be visible at exact bounds")
            }
        }
        #expect(layoutRequestedCount == 0, "same-geometry warm switches triggered \(layoutRequestedCount) redundant PaneContentView.layout() passes")

        // Warm switches between two tab-row-sharing chat views at the same geometry also skip redundant layout.
        let chat1 = TabRowSharingChatStub(frame: pane.bounds)
        let chat2 = TabRowSharingChatStub(frame: pane.bounds)
        pane.show(chat1); pane.layoutSubtreeIfNeeded()
        pane.show(chat2); pane.layoutSubtreeIfNeeded()
        var chatLayouts = 0
        for _ in 0..<4 {
            pane.show(chat1); if pane.needsLayout { chatLayouts += 1 }; pane.layoutSubtreeIfNeeded()
            pane.show(chat2); if pane.needsLayout { chatLayouts += 1 }; pane.layoutSubtreeIfNeeded()
        }
        #expect(chatLayouts == 0, "same-geometry warm chat-to-chat switches triggered \(chatLayouts) redundant PaneContentView.layout() passes")
    }

    @Test func paneTrailingSlotsFastPathsUnchangedBufferAndPrunesClosedTabs() {
        var slots = PaneTrailingSlots()
        let tabs = (0..<12).map { TabItem(id: TabID("t\($0)"), title: "Tab \($0)") }
        slots.record(.init(intrinsic: 40), for: tabs[0].id, live: tabs)
        slots.record(.init(intrinsic: 96), for: tabs[1].id, live: tabs)
        #expect(slots.reserve(in: 800, besides: tabs[0].id) == 96)

        // Repeated switches with the same array buffer preserve reserved width.
        for tab in tabs {
            slots.record(.init(intrinsic: tab.id == tabs[1].id ? 96 : 40), for: tab.id, live: tabs)
        }
        #expect(slots.reserve(in: 800, besides: tabs[0].id) == 96)

        // Removing tabs[1] prunes its reserved slot on the next record.
        let remaining = tabs.filter { $0.id != tabs[1].id }
        slots.record(.init(intrinsic: 40), for: remaining[0].id, live: remaining)
        #expect(slots.reserve(in: 800, besides: remaining[0].id) == 40)
    }
}
