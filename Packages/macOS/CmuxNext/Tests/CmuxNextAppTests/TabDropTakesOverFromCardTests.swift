import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import QuartzCore
import Testing

/// A tab dropped on a strip goes from the drag card's last rect to its slot as one thing, on the strip's one move.
///
/// 2026-12-08, a film of a tab dragged from one pane's strip into another's ("it snaps its width into the new tab
/// position"). The card, the tab's picture at the width it had in its old strip, flew to the gap the strip held open
/// on a spring of its own, and stayed drawn until it rested; the strip's tab went from that gap to its real slot under
/// it. Read at each refresh: let go right of the slot, the card jumped 61 px toward the gap, stood 6 refreshes, and was
/// swapped in one refresh for a tab 48 px further right and 81 px narrower; let go left of it, the card stood over the
/// tab, 15 px short of the gap, for 5 refreshes, then on the gap for 3, before it went.
///
/// Want: the strip lists the tab in the drop's turn at the card's left edge and width; from there its edge and its
/// width run to the slot on the move its neighbours run, with no step larger than that move's own; the card is not
/// drawn after that turn and flies nowhere.
///
/// The seam of the ticks is `TabCloseMotionTests`': the strip in the app's pane content in no window, each 120 Hz tick
/// read from the layers' animations at the move's begin plus k/120 s. The card's rows use a strip in a window that is
/// never shown (`TabDropRollbackTests.Strip`) and the session's own drag. Not asked here: the pixels, and that the
/// card's hide and the tab's first frame reach the screen in one refresh (one Core Animation commit; a film asks that).
@MainActor @Suite(.serialized, .closesItsWindows) struct TabDropTakesOverFromCardTests {
    /// Two device pixels at 2x and a rounding.
    static let edge: CGFloat = 0.75

    /// One drop: the strip's tabs before it, where the gap is, the width the tab carries from its old strip, and how
    /// far right (or, negative, left) of the gap the card is let go.
    nonisolated struct Drop: CustomTestStringConvertible, Sendable {
        let count: Int, index: Int, carried: CGFloat, offset: CGFloat

        var testDescription: String {
            let side = offset < 0 ? "left of the gap" : offset > 0 ? "right of the gap" : "on the gap"
            return "\(count) tabs, gap at \(index), a card \(Int(carried)) wide let go \(side)"
        }
    }

    nonisolated static let drops: [Drop] = [
        Drop(count: 3, index: 1, carried: 120, offset: 60),
        Drop(count: 3, index: 1, carried: 120, offset: -60),
        // The film's fourth drop: one tab, the gap after it, a slot wider than the card, the card let go left of it.
        Drop(count: 1, index: 1, carried: 126, offset: -62),
        // The film's third: a card wider than the slot, let go right of it.
        Drop(count: 6, index: 3, carried: 235, offset: 40),
        Drop(count: 3, index: 3, carried: 120, offset: 0),
    ]

    /// Opens the gap of a tab `carried` wide at `index`, as a drag over the strip does; the card's rect in the tabs'
    /// clip when it is let go `offset` from the gap.
    static func gap(at index: Int, carried: CGFloat, offset: CGFloat, in strip: TabStripView) throws -> CGRect {
        strip.dropPlaceholderIndex = index
        strip.groups.phantomTabWidth = carried
        strip.relayout(animated: false)
        let slot = try #require(strip.result.slot(TabStripView.placeholderID), "SETUP: the strip holds no gap")
        try #require(abs(slot.width - carried) < edge, "SETUP: the gap is \(slot.width) wide, not the carried \(carried)")
        try #require(TabCloseMotionTests.moveKeys(strip).isEmpty, "SETUP: a strip move runs before the drop")
        return CGRect(x: strip.scrollMapping.viewX(slot.x, isPinned: false) + offset, y: 0, width: carried, height: 30)
    }

    /// The ticks of one strip move: its begin plus k/120 s, to its end.
    static func ticks(from begin: CFTimeInterval) throws -> [CFTimeInterval] {
        let seconds = Motion.tabs.duration(MotionTween.tabMove, in: nil)
        try #require(seconds > 3.0 / 120, "SETUP: the strip's move does not animate (\(seconds) s)")
        return (0...Int((seconds * 120).rounded(.up))).map { begin + Double($0) / 120 }
    }

    /// `values` run from their first to their last one way, in steps no larger than the move's own first step, and
    /// by the fraction `progress` gives at each tick (a neighbour's on the same move). Nothing when they do not move.
    static func expectOneRun(_ values: [CGFloat], _ what: String, with progress: [CGFloat]?) {
        guard let first = values.first, let last = values.last, abs(last - first) >= 2 else { return }
        let whole = last - first, largest = abs(whole) * (2 / CGFloat(values.count - 1) + 0.01) + 0.5
        for k in 1..<values.count {
            let step = values[k] - values[k - 1]
            #expect(step * (whole < 0 ? -1 : 1) >= -0.05, "\(what) turns back at tick \(k): \(values[k - 1]) to \(values[k])")
            #expect(abs(step) <= largest, "\(what) jumps \(step) pt at tick \(k), more than the move's own step (\(largest))")
            if let progress {
                #expect(abs((values[k] - first) / whole - progress[k]) < 0.02,
                        "\(what) is \((values[k] - first) / whole) of its way at tick \(k), its neighbour \(progress[k])")
            }
        }
    }

    @Test(arguments: drops)
    func aDroppedTabRunsFromTheCardsRectToItsSlotOnTheStripsOneMove(_ drop: Drop) throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let rig = TabCloseMotionTests.rig(TabCloseMotionTests.tabs(drop.count), selected: "tab0")
            let strip = rig.strip, id = TabID("dropped")
            let card = try Self.gap(at: drop.index, carried: drop.carried, offset: drop.offset, in: strip)
            let others = strip.displayedOrder

            strip.commitPhantom(tabID: id, from: card)
            #expect(strip.awaitsDrop(of: id))
            #expect(!strip.showsDropped(id))
            // The move's intent: the store lists the tab in the drop's pane, selected.
            rig.model.tabs.insert(TabItem(id: id, title: "Dropped"), at: drop.index)
            rig.model.selectedID = id
            strip.sync(fromModel: true)
            rig.pane.layoutSubtreeIfNeeded()
            #expect(strip.showsDropped(id))
            #expect(!strip.awaitsDrop(of: id))
            #expect(strip.result.slot(TabStripView.placeholderID) == nil, "the gap is still held beside the tab")

            let cell = try #require(strip.cells[id], "the dropped tab has no cell")
            let begin = try #require(TabCloseMotionTests.latestMoveBegin(Array(strip.cells.values)), "the drop started no strip move")
            let ticks = try Self.ticks(from: begin)
            let shown = ticks.map { TabCloseMotionTests.shown(cell, at: $0) }
            let slot = try #require(strip.result.slot(id), "the dropped tab has no slot")
            let rest = strip.scrollMapping.viewX(slot.x, isPinned: false)
            #expect(abs(shown[0].x - card.minX) < Self.edge, "the tab starts at \(shown[0]), the card stood at \(card.minX), \(card.width) wide")
            #expect(abs(shown[0].width - card.width) < Self.edge, "the tab starts at \(shown[0]), the card stood at \(card.minX), \(card.width) wide")
            let end = shown[shown.count - 1]
            #expect(abs(end.x - rest) < Self.edge, "the tab ends at \(end), its slot is \(rest), \(slot.width) wide")
            #expect(abs(end.width - slot.width) < Self.edge, "the tab ends at \(end), its slot is \(rest), \(slot.width) wide")
            #expect(!cell.layer.isHidden, "the tab is not drawn whole while it moves")
            #expect(cell.layer.opacity == 1, "the tab is not drawn whole while it moves")

            // A neighbour on the same move: the tab is as far along its way as that one, at every tick.
            var progress: [CGFloat]?
            for other in others where progress == nil {
                let neighbour = try #require(strip.cells[other], "a tab of the strip lost its cell")
                let frames = ticks.map { TabCloseMotionTests.shown(neighbour, at: $0) }
                let xs = frames.map { $0.x }, widths = frames.map { $0.width }
                let run = abs(xs[xs.count - 1] - xs[0]) >= abs(widths[widths.count - 1] - widths[0]) ? xs : widths
                if abs(run[run.count - 1] - run[0]) >= 2 { progress = run.map { ($0 - run[0]) / (run[run.count - 1] - run[0]) } }
            }
            Self.expectOneRun(shown.map { $0.x }, "the tab's left edge", with: progress)
            Self.expectOneRun(shown.map { $0.width }, "the tab's width", with: progress)
        }
    }

    /// The dropped tab's mark and title on every tick of its move, wider and narrower: the mark stays at the tab's
    /// leading edge, the title starts where it rests, and its cut follows the width of that tick (as far from the
    /// tab's end as at rest), so nothing of it comes in one step when the move ends ("the text extending should
    /// animate with it instead of being a flash at the end", a film of 2026-12-08).
    ///
    /// The parts are sampled per display frame and a change holds one sample (`MotionPath.keyframes`), so on a tick
    /// the cut may still be the one of the width a tick before.
    @Test(arguments: [drops[0], drops[3]])
    func theDroppedTabsMarkAndTitleFollowItsWidthOnEveryTick(_ drop: Drop) throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let rig = TabCloseMotionTests.rig(TabCloseMotionTests.tabs(drop.count), selected: "tab0")
            let strip = rig.strip, id = TabID("dropped")
            let card = try Self.gap(at: drop.index, carried: drop.carried, offset: drop.offset, in: strip)
            strip.commitPhantom(tabID: id, from: card)
            // A title no slot here shows whole: its cut is the tab's, at every width.
            rig.model.tabs.insert(TabItem(id: id, title: "A dropped tab whose title is longer than any slot of this strip shows"), at: drop.index)
            rig.model.selectedID = id
            strip.sync(fromModel: true)
            rig.pane.layoutSubtreeIfNeeded()
            let cell = try #require(strip.cells[id], "the dropped tab has no cell")
            let begin = try #require(TabCloseMotionTests.latestMoveBegin(Array(strip.cells.values)), "the drop started no strip move")
            let seconds = Motion.tabs.duration(MotionTween.tabMove, in: nil)
            try #require(seconds > 3.0 / 120, "SETUP: the strip's move does not animate (\(seconds) s)")
            let slot = try #require(strip.result.slot(id), "the dropped tab has no slot")
            try #require(abs(slot.width - card.width) > 20, "SETUP: the slot (\(slot.width)) is as wide as the card (\(card.width)): no width to follow")
            let form = cell.visibility
            let showsBoth = form.showsIcon && form.showsTitle
            try #require(showsBoth, "SETUP: a tab \(slot.width) pt wide shows no mark or no title: \(form)")
            try #require(cell.titleLayer.mask != nil, "SETUP: the title is not cut at rest")

            let first = TabCloseLikeChromeTests.firstFrame(cell, moveBegin: begin)
            try #require(first - begin < seconds / 2, "SETUP: the drop's layout took \(first - begin) s of its \(seconds) s")
            let ticks = Int(((begin + seconds - first) * 120).rounded(.up))
            let rest = TabCloseLikeChromeTests.frame(cell, tick: ticks, at: begin + seconds + 1.0 / 120)
            // From the title's cut to the tab's end, at rest: what the tab keeps free there (its inset, its x).
            let reserve = rest.width - rest.titleEnd
            var problems: [String] = []
            var table: [String] = []
            var widthBefore = card.width
            var widest: CGFloat = 0
            for k in 0...ticks {
                let frame = TabCloseLikeChromeTests.frame(cell, tick: k, at: first + Double(k) / 120)
                table.append(frame.line)
                let (low, high) = (min(widthBefore, frame.width), max(widthBefore, frame.width))
                widest = max(widest, abs(frame.width - rest.width))
                widthBefore = frame.width
                if frame.iconOpacity < 0.999 { problems.append("tick \(k): the mark is hidden (opacity \(frame.iconOpacity))") }
                if abs(frame.iconX - rest.iconX) > 0.5 { problems.append("tick \(k): the mark is at \(frame.iconX) in the tab, at rest at \(rest.iconX)") }
                if frame.titleOpacity < 0.999 { problems.append("tick \(k): the title is hidden (opacity \(frame.titleOpacity))") }
                if abs(frame.titleX - rest.titleX) > 0.5 { problems.append("tick \(k): the title starts at \(frame.titleX) in the tab, at rest at \(rest.titleX)") }
                if frame.titleEnd > high - reserve + 1.5 {
                    problems.append("tick \(k): the title runs to \(frame.titleEnd) in a tab \(frame.width) wide, past its cut there (\(high - reserve))")
                }
                if frame.titleEnd < low - reserve - 1.5 {
                    problems.append("tick \(k): the title is cut at \(frame.titleEnd) in a tab \(frame.width) wide, before its cut there (\(low - reserve))")
                }
            }
            #expect(widest > 20, "SETUP: the tab's width never differs from its slot's by more than \(widest) pt on a tick")
            let report = TabCloseLikeChromeTests.report(problems, table: table)
            #expect(problems.isEmpty, Comment(rawValue: "\(drop.testDescription): \(problems.count) problems\n\(report)"))
        }
    }

    @Test func aTabDroppedBackOnItsOwnStripStartsAtTheCardsRect() throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let rig = TabCloseMotionTests.rig(TabCloseMotionTests.tabs(4), selected: "tab1")
            let strip = rig.strip, id = TabID("tab1")
            let width = try #require(strip.cells[id], "SETUP: the tab has no cell").frame.width
            // The strip hands the tab to the drag (`TabStripView.handOffDrag`).
            strip.detachedID = id
            strip.sync(fromModel: false)
            rig.pane.layoutSubtreeIfNeeded()
            try #require(strip.displayedOrder == ["tab0", "tab2", "tab3"], "SETUP: the strip still lists the dragged tab")
            // The move that closed the tab's room at the hand-off has ended by the time the card is back over the strip.
            for cell in strip.cells.values { TabStripMove.cancel(cell.layer) }
            let card = try Self.gap(at: 2, carried: width, offset: -50, in: strip)

            strip.commitPhantom(tabID: id, from: card)
            rig.pane.layoutSubtreeIfNeeded()
            #expect(strip.showsDropped(id))
            #expect(strip.displayedOrder == ["tab0", "tab2", "tab1", "tab3"])
            let cell = try #require(strip.cells[id], "the dropped tab has no cell")
            let begin = try #require(TabCloseMotionTests.latestMoveBegin([cell]), "the drop started no move of the tab")
            let shown = try Self.ticks(from: begin).map { TabCloseMotionTests.shown(cell, at: $0) }
            let slot = try #require(strip.result.slot(id), "the dropped tab has no slot")
            #expect(abs(shown[0].x - card.minX) < Self.edge, "the tab starts at \(shown[0]), the card stood at \(card.minX), \(card.width) wide")
            #expect(abs(shown[0].width - card.width) < Self.edge, "the tab starts at \(shown[0]), the card stood at \(card.minX), \(card.width) wide")
            #expect(abs(shown[shown.count - 1].x - strip.scrollMapping.viewX(slot.x, isPinned: false)) < Self.edge)
            Self.expectOneRun(shown.map { $0.x }, "the tab's left edge", with: nil)
        }
    }

    @Test func underReduceMotionTheDroppedTabIsAtItsSlotAtOnce() throws {
        try TabCloseMotionTests.withMotion(reduce: true) {
            let rig = TabCloseMotionTests.rig(TabCloseMotionTests.tabs(3), selected: "tab0")
            let strip = rig.strip, id = TabID("dropped")
            let card = try Self.gap(at: 1, carried: 120, offset: 60, in: strip)
            strip.commitPhantom(tabID: id, from: card)
            rig.model.tabs.insert(TabItem(id: id, title: "Dropped"), at: 1)
            strip.sync(fromModel: true)
            rig.pane.layoutSubtreeIfNeeded()
            #expect(TabCloseMotionTests.moveKeys(strip).isEmpty)
            let slot = try #require(strip.result.slot(id), "the dropped tab has no slot")
            let frame = try #require(strip.cells[id], "the dropped tab has no cell").frame
            #expect(abs(frame.minX - strip.scrollMapping.viewX(slot.x, isPinned: false)) < Self.edge)
            #expect(abs(frame.width - slot.width) < Self.edge)
        }
    }

    // MARK: The card

    /// A drag of the tab "dragged" over `strip`'s gap, its card let go at `card` (screen), ready to commit.
    struct Held {
        let session: TabDragSession
        let drag: TabDragSession.Drag
        let proposal: TabDropProposal
        let slot: CGRect
        /// The session's services own what the drag reads.
        let services: AppServices
    }

    static func held(over strip: TabDropRollbackTests.Strip, card: (CGRect) -> CGRect) throws -> Held {
        let payload = TabDragPayload.tab(id: "dragged", sourceStripID: UUID(), width: 120)
        let proposal = try #require(strip.view.dropHitTest(screenPoint: strip.point, payload: payload), "SETUP: the strip takes no drop")
        let slot = try #require(proposal.ghostFrame, "SETUP: the strip's proposal has no slot")
        let rect = card(slot)
        let services = AppServices(environment: AppEnvironment.current([:]))
        let ghost = TabDragGhostPanel(tabImage: nil, tabSize: rect.size, grabOffset: .zero, aspect: nil, scale: 2, onGlass: false)
        let source = TabDragSession.Source(item: .tab("dragged"), payload: payload, screenFrame: rect, grabOffset: .zero, tabOffset: .zero,
                                           windowSize: strip.window.frame.size,
                                           context: TabDragContext(sourcePaneID: "source", sourcePaneTabCount: 2,
                                                                   sourceWorkspaceID: "workspace", sourceWorkspaceTabCount: 2, draggedTabCount: 1))
        let drag = TabDragSession.Drag(source: source, lifecycle: TabDragLifecycle(restore: {}), ghost: ghost,
                                       motion: TabDragGhostMotion(rect: rect, cardness: 0), point: strip.point)
        drag.winner = TabDragSession.Winner(provider: strip.view, proposal: proposal)
        drag.outcome = .strip(stripID: strip.model.stripID, index: 1, groupID: nil)
        return Held(session: services.dragSession, drag: drag, proposal: proposal, slot: slot, services: services)
    }

    /// The hand-over the session makes at the release (`TabDragSession.finish`).
    static func hand(_ drag: TabDragSession.Drag) -> TabDropHandOver? {
        TabDropHandOver(drag.source.payload, on: drag.winner?.provider, slot: drag.winner?.proposal.ghostFrame, outcome: drag.outcome,
                        ghost: drag.ghost, motion: drag.motion)
    }

    /// The film's fourth drop: after the release the card stood over the tab, short of the gap, then on the gap, 8
    /// refreshes in all. Now it is not drawn after the drop's turn: the strip's tab stands in its place.
    @Test func theCardGoesInTheDropsTurnAndFliesNowhere() throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            let strip = TabDropRollbackTests.Strip()
            defer { strip.window.close() }
            let held = try Self.held(over: strip) { CGRect(x: $0.minX - 62, y: $0.minY, width: 120, height: $0.height) }
            let session = held.session, drag = held.drag
            defer { session.finishLanding(); drag.ghost.close() }

            let hand = try #require(Self.hand(drag), "a tab's card over a strip's slot hands nothing over")
            #expect(abs(hand.card.minX - (held.slot.minX - 62)) < 0.5, "the card's rect is \(hand.card)")
            #expect(abs(hand.card.width - 120) < 0.5, "the card's rect is \(hand.card)")
            strip.view.dropEnded(committed: held.proposal, card: hand.card)
            // The move's intent: the store lists the tab in the drop's pane (here, the strip's model).
            strip.model.tabs.append(TabItem(id: "dragged", title: "Moved"))
            strip.model.selectedID = "dragged"
            var synced = 0
            let taken = hand.take(drag.ghost, sync: { synced += 1 })
            #expect(taken == 1, "the hand-over was not taken, or its card lands faded (\(String(describing: taken)))")
            #expect(synced == 1, "the pane's store was pushed into the strip \(synced) times in the drop's turn")
            #expect(strip.view.presentedTabIDs == ["target", "dragged"], "the strip does not list the tab in the drop's turn")
            #expect(strip.view.showsDropped("dragged"))
            #expect(strip.view.dropPlaceholderIndex == nil)
            #expect(drag.ghost.isHidden, "the card is still drawn after the strip's tab took over")
            #expect(drag.ghost.awaited == nil)
        }
    }

    /// Let go while it still falls into the row: the strip's tab starts in the row at the card's left edge and width,
    /// and the card goes in that turn too. It used to end its fall where it stood, fading: the tab was on the glass
    /// twice for those refreshes, and in the wrong place when the strip moved under the card (a film of 2026-12-08: a
    /// pane's only tab dropped into the next pane's strip, the card left over the neighbouring pane for 18 refreshes).
    @Test func aCardStillFallingIntoTheRowGoesInTheDropsTurnToo() throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            let strip = TabDropRollbackTests.Strip()
            defer { strip.window.close() }
            let held = try Self.held(over: strip) { CGRect(x: $0.minX + 30, y: $0.minY - 24, width: 120, height: $0.height) }
            let session = held.session, drag = held.drag
            defer { session.finishLanding(); drag.ghost.close() }

            let hand = try #require(Self.hand(drag))
            #expect(abs(hand.card.minY - held.slot.minY) < 0.5, "the tab's start is \(hand.card)")
            #expect(abs(hand.card.minX - (held.slot.minX + 30)) < 0.5, "the tab's start is \(hand.card)")
            strip.view.dropEnded(committed: held.proposal, card: hand.card)
            strip.model.tabs.append(TabItem(id: "dragged", title: "Moved"))
            let taken = hand.take(drag.ghost, sync: {})
            #expect(taken == 1, "the hand-over of a card still falling was not taken (\(String(describing: taken)))")
            #expect(strip.view.showsDropped("dragged"))
            #expect(drag.ghost.isHidden, "the card is still drawn beside the strip's tab")
            #expect(drag.ghost.awaited == nil)
        }
    }

    /// The strip lists nothing in the drop's turn: the card holds still until it does, then goes.
    @Test func theCardHoldsStillUntilTheStripListsTheTab() throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            let strip = TabDropRollbackTests.Strip()
            defer { strip.window.close() }
            let held = try Self.held(over: strip) { CGRect(x: $0.minX - 62, y: $0.minY, width: 120, height: $0.height) }
            let session = held.session, drag = held.drag
            defer { session.finishLanding(); drag.ghost.close() }

            let hand = try #require(Self.hand(drag))
            strip.view.dropEnded(committed: held.proposal, card: hand.card)
            let taken = hand.take(drag.ghost, sync: {})
            #expect(taken == 1, "the waiting card does not hold whole (\(String(describing: taken)))")
            #expect(!drag.ghost.isHidden)
            #expect(drag.ghost.awaited != nil)
            #expect(drag.ghost.awaitsStrip(ended: false))
            strip.model.tabs.append(TabItem(id: "dragged", title: "Moved"))
            strip.view.syncFromModel()
            #expect(strip.view.showsDropped("dragged"))
            #expect(!drag.ghost.awaitsStrip(ended: false))
            #expect(drag.ghost.awaited == nil)
        }
    }

    /// A drop the strip gave up in its turn (the move was refused): the card lands as it did before.
    @Test func aRefusedDropHandsNothingOver() throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            let strip = TabDropRollbackTests.Strip()
            defer { strip.window.close() }
            let held = try Self.held(over: strip) { CGRect(x: $0.minX - 62, y: $0.minY, width: 120, height: $0.height) }
            let session = held.session, drag = held.drag
            defer { session.finishLanding(); drag.ghost.close() }

            let hand = try #require(Self.hand(drag))
            let settle = try #require(strip.view.dropEnded(committed: held.proposal, card: hand.card))
            settle(false)
            let taken = hand.take(drag.ghost, sync: {})
            #expect(taken == nil, "a drop the strip gave up was taken (\(String(describing: taken)))")
            #expect(!drag.ghost.isHidden)
            #expect(drag.ghost.awaited == nil)
            #expect(strip.view.presentedTabIDs == ["target"])
            #expect(strip.view.dropPlaceholderIndex == nil)
        }
    }
}
