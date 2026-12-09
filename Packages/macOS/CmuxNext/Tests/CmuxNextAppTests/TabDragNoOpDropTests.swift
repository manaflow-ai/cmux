import AppKit
@testable import CmuxNextTabs
import CmuxNextDesignTokens
import CmuxNextTestSupport
import Testing

/// A tab drag that ends where it started changes nothing and plays no move but the dragged tab's own
/// slide back (Leo 2026-12-09: "when you have it placed at the end among multiple tabs in a pane. you drag it to
/// the left, then decide against the drag and put it back to the end, an animation kinda plays erroneously").
/// Two paths end there: a release inside the strip (`endDrag`), and a drag the pointer took past the tear-off
/// distance and brought back, which the App's drag session cancels (`TabDragResolver`: the tab's own place is
/// no target) and the strip restores (`restoreDetachedTab`). The restored tab comes back at its slot, never as
/// a new tab growing in, and the ghost lands on that slot (`restingScreenFrame`), not where the tab was when it
/// left the strip.
@MainActor @Suite(.serialized, .closesItsWindows) struct TabDragNoOpDropTests {
    @MainActor final class Harness {
        let model: TabStripModel
        let strip: TabStripView
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 120), styleMask: [.borderless], backing: .buffered, defer: false)
        private(set) var intents: [TabStripIntent] = []

        init(tabs: Int = 4) {
            model = TabStripModel(tabs: (0..<tabs).map { TabItem(id: TabID("t\($0)"), title: "Tab \($0)") }, selectedID: TabID("t0"))
            strip = TabStripView(model: model)
            strip.dragsWindowFromEmptySpace = false
            // The strip sits in the window's middle: a drag can leave it by the tear-off distance below.
            strip.frame = NSRect(x: 0, y: 40, width: 900, height: TabStripView.preferredHeight)
            window.contentView = NSView(frame: window.contentRect(forFrameRect: window.frame))
            window.contentView?.addSubview(strip)
            window.orderFrontRegardless()
            strip.layoutSubtreeIfNeeded()
            model.intentHandler = { [unowned self] intent in
                self.intents.append(intent)
                if case .select(let id) = intent { self.model.selectedID = id }
            }
        }

        var order: [String] { strip.presentedTabIDs.map(\.rawValue) }

        /// A point inside tab `id`, in window coordinates; `dx` from its leading edge, `dy` from the strip's middle.
        func point(_ id: String, dx: CGFloat = 30, dy: CGFloat = 0) throws -> CGPoint {
            let cell = try #require(strip.cells[TabID(id)], "no cell for \(id)")
            let inStrip = strip.convert(CGPoint(x: cell.frame.minX + dx, y: cell.frame.midY), from: strip.tabsClip)
            return strip.convert(CGPoint(x: inStrip.x, y: inStrip.y + dy), to: nil)
        }

        func event(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                            pressure: type == .leftMouseUp ? 0 : 1))
        }

        /// Presses at `from`, drags through `through` in small steps, and stays pressed.
        func drag(from: CGPoint, through: [CGPoint]) throws {
            strip.mouseDown(with: try event(.leftMouseDown, at: from))
            var last = from
            for target in through {
                for step in 1...8 {
                    let t = CGFloat(step) / 8
                    let p = CGPoint(x: last.x + (target.x - last.x) * t, y: last.y + (target.y - last.y) * t)
                    strip.mouseDragged(with: try event(.leftMouseDragged, at: p))
                }
                last = target
            }
        }

        var reorders: [TabStripIntent] {
            intents.filter {
                switch $0 {
                case .reorder, .reorderTabs, .addToGroup, .removeFromGroup: true
                default: false
                }
            }
        }

        var handOff: TabDragStart? {
            intents.lazy.compactMap { if case .dragBegan(let start) = $0 { start } else { nil } }.first
        }

        /// Ends every move in flight but the dragged tab's: what moves after this, a release started.
        func settleNeighbours(of id: String) {
            for (key, cell) in strip.cells where key.rawValue != id { cell.layer.removeAllAnimations() }
            strip.newTabButton.layer?.removeAllAnimations()
        }

        /// The tabs other than `id` with a move in flight.
        func movingNeighbours(of id: String) -> [String] {
            strip.cells.filter { $0.key.rawValue != id && !($0.value.layer.animationKeys() ?? []).isEmpty }.map(\.key.rawValue).sorted()
        }
    }

    /// Where each case's tab goes on its way and comes back: past two tabs and back, toward the side it can go.
    static let cases: [(tab: String, via: String, dx: CGFloat)] = [("t0", "t2", 60), ("t1", "t3", 60), ("t3", "t1", 10)]

    // MARK: Released inside the strip

    @Test(arguments: [0, 1, 2]) func aReleaseAtTheOwnSlotSendsNoMoveAndMovesNoNeighbour(_ index: Int) throws {
        let (tab, via, dx) = Self.cases[index]
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        let before = harness.order
        let start = try harness.point(tab)
        try harness.drag(from: start, through: [try harness.point(via, dx: dx), start])
        #expect(harness.strip.drag?.currentIndex == harness.strip.drag?.originalIndex, "back at its slot, the drag still points elsewhere")
        // The neighbours slid away and back during the drag; the release itself must start nothing for them.
        harness.settleNeighbours(of: tab)
        harness.strip.mouseUp(with: try harness.event(.leftMouseUp, at: start))
        #expect(harness.reorders.isEmpty, "a drop at the own slot sent \(harness.reorders)")
        #expect(harness.order == before)
        #expect(harness.strip.orderOverride == nil, "a drop at the own slot left a local order")
        #expect(harness.movingNeighbours(of: tab).isEmpty, "the drop moved \(harness.movingNeighbours(of: tab)), which never left their slots")
        #expect((harness.strip.newTabButton.layer?.animationKeys() ?? []).isEmpty, "the drop moved the + button")
    }

    // MARK: Torn off and brought back (the App's session cancels; the strip restores)

    @Test(arguments: [0, 1, 2]) func aTornOffTabBroughtBackReturnsAtItsSlotWithNoOpening(_ index: Int) throws {
        let (tab, via, dx) = Self.cases[index]
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        let before = harness.order
        let id = TabID(tab)
        let slot = try #require(harness.strip.cells[id]?.frame)
        let start = try harness.point(tab)
        // In the strip past two tabs, then down past the tear-off distance: the App's session takes the tab there.
        let away = try harness.point(via, dx: dx)
        try harness.drag(from: start, through: [away, CGPoint(x: away.x, y: away.y - 90)])
        let handOff = try #require(harness.handOff, "the drag never left the strip")
        #expect(harness.strip.detachedID == id)
        // The session resolves the own place to `.cancel` and restores the tab (`TabDragLifecycle.cancel`).
        harness.settleNeighbours(of: tab)
        harness.strip.restoreDetachedTab(id)
        #expect((harness.strip.newTabButton.layer?.animationKeys() ?? []).isEmpty, "the + slid in from where it hid")
        let cell = try #require(harness.strip.cells[id])
        #expect(harness.reorders.isEmpty, "a cancelled drag sent \(harness.reorders)")
        #expect(harness.order == before)
        #expect(cell.frame == slot, "the restored tab is at \(cell.frame), its slot is \(slot)")
        #expect((cell.layer.animationKeys() ?? []).isEmpty, "the restored tab opened like a new tab: \(cell.layer.animationKeys() ?? [])")
        // The ghost lands where the tab rests now, which a drag that went a slot or more away is not where it tore off.
        let resting = try #require(harness.strip.restingScreenFrame(of: .tab(id: tab, sourceStripID: harness.model.stripID)))
        let slotOnScreen = harness.window.convertToScreen(harness.strip.tabsClip.convert(slot, to: nil))
        #expect(resting == slotOnScreen)
        #expect(abs(handOff.screenFrame.minX - resting.minX) > slot.width / 2,
                "the case does not tear off away from the slot (tore off at \(handOff.screenFrame), rests at \(resting))")
    }

    @Test func aRestoreAfterAMoveTheModelMadeStillShowsTheTabWhereTheModelHasIt() throws {
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        let start = try harness.point("t3")
        try harness.drag(from: start, through: [CGPoint(x: start.x, y: start.y - 90)])
        #expect(harness.strip.detachedID == TabID("t3"))
        // Another client moved it first meanwhile: the restore shows the model's place, and the ghost lands there.
        harness.model.tabs = ["t3", "t0", "t1", "t2"].map { TabItem(id: TabID($0), title: $0) }
        harness.strip.syncFromModel()
        harness.strip.restoreDetachedTab(TabID("t3"))
        #expect(harness.order == ["t3", "t0", "t1", "t2"])
        let first = try #require(harness.strip.cells[TabID("t3")]?.frame)
        let resting = try #require(harness.strip.restingScreenFrame(of: .tab(id: "t3", sourceStripID: harness.model.stripID)))
        #expect(resting == harness.window.convertToScreen(harness.strip.tabsClip.convert(first, to: nil)))
    }

    /// The session's own-place path: the pointer back over the tab's own slot opens the gap there (a stay is
    /// previewed, `TabDropVerdict.stay`), and the release cancels with no commit (`dropEnded(committed: nil)`).
    @Test(arguments: [0, 1, 2]) func aTornOffTabReleasedOverItsOwnPlaceFillsItsGapAndNothingMoves(_ index: Int) throws {
        let (tab, via, dx) = Self.cases[index]
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        let before = harness.order
        let id = TabID(tab)
        let slot = try #require(harness.strip.cells[id]?.frame)
        let start = try harness.point(tab)
        let away = try harness.point(via, dx: dx)
        try harness.drag(from: start, through: [away, CGPoint(x: away.x, y: away.y - 90)])
        let handOff = try #require(harness.handOff, "the drag never left the strip")
        // Back over its own slot: the gap opens where it was.
        let own = harness.window.convertToScreen(harness.strip.tabsClip.convert(slot, to: nil))
        let payload = TabDragPayload.tab(id: tab, sourceStripID: harness.model.stripID, width: handOff.screenFrame.width)
        let proposal = try #require(harness.strip.dropHitTest(screenPoint: CGPoint(x: own.midX, y: own.midY), payload: payload))
        #expect(proposal.ghostFrame == own, "the gap over its own place is at \(String(describing: proposal.ghostFrame)), its slot at \(own)")
        harness.settleNeighbours(of: tab)
        // The release: no commit. Then the lifecycle's restore, which finds nothing left to restore.
        _ = harness.strip.dropEnded(committed: nil)
        harness.strip.restoreDetachedTab(id)
        let cell = try #require(harness.strip.cells[id])
        #expect(harness.strip.detachedID == nil)
        #expect(harness.reorders.isEmpty, "a cancelled drag sent \(harness.reorders)")
        #expect(harness.order == before)
        #expect(cell.frame == slot, "the tab is at \(cell.frame), its slot is \(slot)")
        #expect((cell.layer.animationKeys() ?? []).isEmpty, "the tab opened in its own gap: \(cell.layer.animationKeys() ?? [])")
        #expect(harness.movingNeighbours(of: tab).isEmpty, "the release moved \(harness.movingNeighbours(of: tab)): the gap closed and opened again")
        #expect(harness.strip.restingScreenFrame(of: payload) == own, "the ghost would land off the tab's slot")
    }

    /// Escape over another slot of its own strip: the gap there closes, and the tab is back at its own slot.
    @Test func escapeOverAnotherSlotClosesThatGapAndRestoresTheTabAtItsSlot() throws {
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        let id = TabID("t3")
        let slot = try #require(harness.strip.cells[id]?.frame)
        let start = try harness.point("t3")
        try harness.drag(from: start, through: [CGPoint(x: start.x, y: start.y - 90)])
        let handOff = try #require(harness.handOff)
        let payload = TabDragPayload.tab(id: "t3", sourceStripID: harness.model.stripID, width: handOff.screenFrame.width)
        let other = harness.window.convertToScreen(harness.strip.tabsClip.convert(try #require(harness.strip.cells[TabID("t0")]?.frame), to: nil))
        _ = try #require(harness.strip.dropHitTest(screenPoint: CGPoint(x: other.minX + 4, y: other.midY), payload: payload))
        #expect(harness.strip.dropPlaceholderIndex == 0)
        _ = harness.strip.dropEnded(committed: nil)
        #expect(harness.strip.dropPlaceholderIndex == nil, "the gap away from its own place stayed open")
        harness.strip.restoreDetachedTab(id)
        #expect(harness.order == ["t0", "t1", "t2", "t3"])
        #expect(harness.strip.cells[id]?.frame == slot)
        #expect((harness.strip.cells[id]?.layer.animationKeys() ?? []).isEmpty, "the restored tab opened like a new tab")
    }
}
