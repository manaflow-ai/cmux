import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import QuartzCore
import Testing

@MainActor @Suite(.serialized, .closesItsWindows) struct TabStripAnimationDesyncFixesTests {
    // MARK: - 1. Zombie dying cells under high load

    @Test func noteClosingUsesMoveBeginInsteadOfCurrentMediaTime() throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let rig = TabCloseMotionTests.rig(TabCloseMotionTests.tabs(3), selected: TabID("tab0"))
            let strip = rig.strip
            let closingID = TabID("tab1")
            strip.dying.insert(closingID)

            let move = try #require(strip.stripMove(.tabClose))
            // Simulate a slow relayout (> 20 ms completion slack) between stripMove creation and noteClosing.
            let stallUntil = CACurrentMediaTime() + 0.035
            while CACurrentMediaTime() < stallUntil {}

            strip.noteClosing(closingID, moved: true, move: move)
            let expected = move.begin + move.duration(closing: true)
            let actual = try #require(strip.goesAt[closingID])
            #expect(abs(actual - expected) < 1e-6,
                    "goesAt (\(actual)) must anchor to move.begin + duration (\(expected)), not CACurrentMediaTime()")
        }
    }

    @Test func moveEndedRetiresRemainingDyingCellsWhenNoMovesRemainInFlight() throws {
        let rig = TabCloseMotionTests.rig(TabCloseMotionTests.tabs(3), selected: TabID("tab0"))
        let strip = rig.strip
        let dyingID = TabID("tab1")

        strip.dying.insert(dyingID)
        strip.goesAt[dyingID] = CACurrentMediaTime() + 10.0
        strip.movesInFlight = [101, 102]

        var stillSawEmptyDying: Bool?
        strip.whenStill {
            stillSawEmptyDying = strip.dying.isEmpty && strip.cells[dyingID] == nil
        }

        // First move ends while another is still in flight: dying cell with future goesAt stays.
        strip.moveEnded(101)
        #expect(strip.dying.contains(dyingID))
        #expect(strip.cells[dyingID] != nil)
        #expect(stillSawEmptyDying == nil)

        // Last move ends: safety net must retire any remaining dying cell before firing whenStill.
        strip.moveEnded(102)
        #expect(strip.movesInFlight.isEmpty)
        #expect(strip.dying.isEmpty)
        #expect(strip.cells[dyingID] == nil)
        #expect(stillSawEmptyDying == true)
    }

    // MARK: - 2. No double relayout on drag release

    @Test func endDragRunsSingleRelayoutWhetherMovedOrReturned() throws {
        let rig = TabCloseMotionTests.rig(TabCloseMotionTests.tabs(4), selected: TabID("tab0"))
        let strip = rig.strip
        let firstCell = try #require(strip.cells[TabID("tab0")])

        // Case A: moved to a new index.
        let startPoint = strip.convert(CGPoint(x: firstCell.frame.midX, y: firstCell.frame.midY), from: strip.tabsClip)
        strip.beginDrag(TabStripPress(id: TabID("tab0"), start: startPoint))
        strip.drag?.currentIndex = 2
        let layoutsBeforeMoved = strip.rowPasses.layouts
        strip.endDrag()
        #expect(strip.rowPasses.layouts - layoutsBeforeMoved == 1,
                "endDrag with index change ran \(strip.rowPasses.layouts - layoutsBeforeMoved) relayouts instead of 1")

        // Reset override and test Case B: released back at original index.
        strip.discardPendingReorder()
        let secondCell = try #require(strip.cells[TabID("tab1")])
        let secondStart = strip.convert(CGPoint(x: secondCell.frame.midX, y: secondCell.frame.midY), from: strip.tabsClip)
        strip.beginDrag(TabStripPress(id: TabID("tab1"), start: secondStart))
        let layoutsBeforeUnchanged = strip.rowPasses.layouts
        strip.endDrag()
        #expect(strip.rowPasses.layouts - layoutsBeforeUnchanged == 1,
                "endDrag back to original slot ran \(strip.rowPasses.layouts - layoutsBeforeUnchanged) relayouts instead of 1")
    }

    @Test func endMultiDragRunsSingleRelayoutOnMoveAndCancel() throws {
        let rig = TabCloseMotionTests.rig(TabCloseMotionTests.tabs(4), selected: TabID("tab0"))
        let strip = rig.strip
        _ = rig.model.click(TabID("tab1"), .toggle)
        strip.sync(fromModel: true, animating: false)

        // Move multi-selection to index 2.
        let cell0 = try #require(strip.cells[TabID("tab0")])
        let start = strip.convert(CGPoint(x: cell0.frame.midX, y: cell0.frame.midY), from: strip.tabsClip)
        strip.beginDrag(TabStripPress(id: TabID("tab0"), start: start))
        try #require(!strip.dragCompanions.isEmpty, "SETUP: multi-drag should hide companion tabs")
        strip.drag?.currentIndex = 2
        let layoutsBeforeMove = strip.rowPasses.layouts
        strip.endDrag()
        #expect(strip.rowPasses.layouts - layoutsBeforeMove == 1,
                "endMultiDrag ran \(strip.rowPasses.layouts - layoutsBeforeMove) relayouts instead of 1")

        // Cancel multi-selection drag.
        strip.discardPendingReorder()
        let cell0Again = try #require(strip.cells[TabID("tab0")])
        let startAgain = strip.convert(CGPoint(x: cell0Again.frame.midX, y: cell0Again.frame.midY), from: strip.tabsClip)
        strip.beginDrag(TabStripPress(id: TabID("tab0"), start: startAgain))
        try #require(!strip.dragCompanions.isEmpty)
        let layoutsBeforeCancel = strip.rowPasses.layouts
        strip.cancelDrag()
        #expect(strip.rowPasses.layouts - layoutsBeforeCancel == 1,
                "cancelled endMultiDrag ran \(strip.rowPasses.layouts - layoutsBeforeCancel) relayouts instead of 1")
    }

    @Test func endGroupDragRunsSingleRelayoutOnMoveAndCancel() throws {
        let groupID = TabGroupID("g1")
        let tabs = [
            TabItem(id: TabID("tab0"), title: "G0", groupID: groupID),
            TabItem(id: TabID("tab1"), title: "G1", groupID: groupID),
            TabItem(id: TabID("tab2"), title: "Plain"),
        ]
        let model = TabStripModel(tabs: tabs, groups: [TabGroupItem(id: groupID, name: "Group", colorToken: .blue)], selectedID: TabID("tab0"))
        let strip = TabStripView(model: model)
        strip.frame = NSRect(x: 0, y: 0, width: 700, height: TabStripView.preferredHeight)
        strip.layoutSubtreeIfNeeded()

        let chip = try #require(strip.groups.chips[groupID])
        let start = strip.convert(CGPoint(x: chip.frame.midX, y: chip.frame.midY), from: strip.tabsClip)

        // Move group to index 1.
        strip.beginGroupDrag(TabStripGroupState.Press(groupID: groupID, start: start))
        strip.groups.drag?.currentTabIndex = 1
        let layoutsBeforeMove = strip.rowPasses.layouts
        strip.endGroupDrag()
        #expect(strip.rowPasses.layouts - layoutsBeforeMove == 1,
                "endGroupDrag with index change ran \(strip.rowPasses.layouts - layoutsBeforeMove) relayouts instead of 1")

        // Cancel group drag back to original index.
        strip.discardPendingReorder()
        strip.beginGroupDrag(TabStripGroupState.Press(groupID: groupID, start: start))
        let layoutsBeforeCancel = strip.rowPasses.layouts
        strip.cancelGroupDrag()
        #expect(strip.rowPasses.layouts - layoutsBeforeCancel == 1,
                "cancelled endGroupDrag ran \(strip.rowPasses.layouts - layoutsBeforeCancel) relayouts instead of 1")
    }

    // MARK: - 3. TabOcclusion precomputed cover + horizontal bounding-interval skip

    @Test func tabOcclusionMatchesBruteForceReferenceAndHandlesSpringOvershoot() throws {
        let now = CACurrentMediaTime()
        let metrics = TabStripMetrics()
        let height = metrics.tabHeight

        func makeCell(_ name: String, x: CGFloat, width: CGFloat = 120) -> TabCell {
            let cell = TabCell(item: TabItem(id: TabID(name), title: name))
            cell.metrics = metrics
            cell.frame = CGRect(x: x, y: 0, width: width, height: height)
            return cell
        }

        func addEaseMove(_ cell: TabCell, dx: CGFloat, dw: CGFloat = 0, duration: CFTimeInterval = 0.2) {
            let timing = CAMediaTimingFunction(controlPoints: 0.2, 0.0, 0.0, 1.0)
            if dx != 0 {
                let anim = CABasicAnimation(keyPath: "position")
                anim.isAdditive = true
                anim.fromValue = NSValue(point: CGPoint(x: dx, y: 0))
                anim.toValue = NSValue(point: .zero)
                anim.duration = duration
                anim.timingFunction = timing
                anim.beginTime = cell.layer.convertTime(now, from: nil)
                cell.layer.add(anim, forKey: "tab.move.1.position")
            }
            if dw != 0 {
                let anim = CABasicAnimation(keyPath: "bounds.size")
                anim.isAdditive = true
                anim.fromValue = NSValue(size: CGSize(width: dw, height: 0))
                anim.toValue = NSValue(size: .zero)
                anim.duration = duration
                anim.timingFunction = timing
                anim.beginTime = cell.layer.convertTime(now, from: nil)
                cell.layer.add(anim, forKey: "tab.move.1.size")
            }
        }

        // Selected tab moves from x=0 to x=240 (crossing tab1 at x=120 and tab2 at x=240).
        let selectedID = TabID("sel")
        let sel = makeCell("sel", x: 240)
        addEaseMove(sel, dx: -240, dw: -20)

        let crossingLeft = makeCell("crossL", x: 120)
        addEaseMove(crossingLeft, dx: 120)

        let crossingRight = makeCell("crossR", x: 360)
        // From x=60, where the selected pill (0 to 100) covers it: from x=200 the pill's edge only met it at rest, at 360.
        addEaseMove(crossingRight, dx: -300)

        // Distant moving tabs that never cross [0, 360].
        let farA = makeCell("farA", x: 700)
        addEaseMove(farA, dx: 80)
        let farB = makeCell("farB", x: 900)
        addEaseMove(farB, dx: -40)

        // Underdamped spring tab: starts at x=480 and rests at x=420, but high initial velocity
        // overshoots left into the selected pill range -> xBounds returns nil so it falls back and masks.
        let springTab = makeCell("spring", x: 420)
        let spring = CASpringAnimation(keyPath: "position")
        spring.isAdditive = true
        spring.fromValue = NSValue(point: CGPoint(x: 60, y: 0))
        spring.toValue = NSValue(point: .zero)
        spring.mass = 1
        spring.stiffness = 220
        spring.damping = 4
        spring.initialVelocity = 30
        spring.duration = spring.settlingDuration
        spring.beginTime = springTab.layer.convertTime(now, from: nil)
        springTab.layer.add(spring, forKey: "tab.move.1.position")

        let cells: [TabID: TabCell] = [
            selectedID: sel,
            TabID("crossL"): crossingLeft,
            TabID("crossR"): crossingRight,
            TabID("farA"): farA,
            TabID("farB"): farB,
            TabID("spring"): springTab,
        ]

        #expect(MotionPath(springTab.layer, "position", now: now).xBounds(from: now, to: now + 0.5) == nil)
        let farBounds = try #require(MotionPath(farA.layer, "position", now: now).xBounds(from: now, to: now + 0.2))
        #expect(farBounds.lowerBound <= 700 && farBounds.upperBound >= 780)

        let masked = TabOcclusion.update(cells: cells, selected: selectedID, band: 0)

        #expect(masked[TabID("crossL")] != nil)
        #expect(masked[TabID("crossR")] != nil)
        #expect(masked[TabID("spring")] != nil)
        #expect(masked[TabID("farA")] == nil)
        #expect(masked[TabID("farB")] == nil)
        #expect(farA.layer.mask == nil)
        #expect(farB.layer.mask == nil)

        // Verify keyframes of crossingLeft match a brute-force reference evaluation.
        let mask = crossingLeft.occlusionMask
        let posAnim = try #require(mask.animation(forKey: TabOcclusion.keys[0]) as? CAKeyframeAnimation)
        let sizeAnim = try #require(mask.animation(forKey: TabOcclusion.keys[1]) as? CAKeyframeAnimation)
        let posValues = try #require(posAnim.values as? [NSValue]).map(\.pointValue)
        let sizeValues = try #require(sizeAnim.values as? [NSValue]).map(\.sizeValue)
        #expect(posValues.count == sizeValues.count && posValues.count > 2)

        let begin = mask.convertTime(posAnim.beginTime, to: nil)
        let end = begin + posAnim.duration
        let coverPath = TabOcclusion.Path(sel, now: begin)
        let cellPath = TabOcclusion.Path(crossingLeft, now: begin)
        let keyTimes = try #require(posAnim.keyTimes).map(\.doubleValue)
        for (idx, kt) in keyTimes.enumerated() {
            let t = begin + kt * posAnim.duration
            let isLast = idx == keyTimes.count - 1
            let cf = isLast ? crossingLeft.frame : cellPath.frame(at: t)
            let sf = isLast ? sel.frame : coverPath.frame(at: t)
            let pill = metrics.pillFrame(slotWidth: sf.width, height: height).offsetBy(dx: sf.minX, dy: sf.minY)
            let expected = TabOcclusion.visible(frame: cf, cover: pill) ?? CGRect(origin: .zero, size: cf.size)
            #expect(abs(posValues[idx].x - expected.midX) < 1e-4)
            #expect(abs(sizeValues[idx].width - expected.width) < 1e-4)
        }
        #expect(end > begin)
    }

    @Test func motionPathXBoundsContainsAllSampledValuesForOpposingAdditiveCurves() throws {
        let now = CACurrentMediaTime()
        let layer = CALayer()
        layer.position = CGPoint(x: 300, y: 0)

        let fast = CABasicAnimation(keyPath: "position")
        fast.isAdditive = true
        fast.fromValue = NSValue(point: CGPoint(x: 120, y: 0))
        fast.toValue = NSValue(point: .zero)
        fast.duration = 0.15
        fast.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.0, 0.0, 1.0)
        fast.beginTime = layer.convertTime(now, from: nil)
        layer.add(fast, forKey: "a")

        let slow = CABasicAnimation(keyPath: "position")
        slow.isAdditive = true
        slow.fromValue = NSValue(point: CGPoint(x: -90, y: 0))
        slow.toValue = NSValue(point: .zero)
        slow.duration = 0.30
        slow.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 0.2, 1.0)
        slow.beginTime = layer.convertTime(now, from: nil)
        layer.add(slow, forKey: "b")

        let path = MotionPath(layer, "position", now: now)
        let bounds = try #require(path.xBounds(from: now, to: now + 0.30))
        for t in MotionPath.times(from: now, to: now + 0.30, count: 60) {
            let x = path.value(at: t).x
            #expect(x >= bounds.lowerBound - 1e-6 && x <= bounds.upperBound + 1e-6,
                    "x=\(x) at t=\(t - now) fell outside xBounds=\(bounds)")
        }
    }

    // MARK: - 4. Stand-in -> real tab handover preserves animation continuity

    @Test func standInHandoverDoesNotKillInFlightCloseWhenNewTabAnimationIsOff() throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let hadNewTab = DesignSettings.shared.enabledAnimations.contains(.newTab)
            DesignSettings.shared.enabledAnimations.remove(.newTab)
            defer {
                if hadNewTab { DesignSettings.shared.enabledAnimations.insert(.newTab) }
            }

            let standInID = TabID("standin-1")
            let realID = TabID("real-1")
            let tabs = [
                TabItem(id: TabID("tab0"), title: "Zero"),
                TabItem(id: TabID("tab1"), title: "One"),
                TabItem(id: standInID, title: "New Tab"),
            ]
            let rig = TabCloseMotionTests.rig(tabs, selected: standInID)
            let strip = rig.strip
            let originalStandInCell = try #require(strip.cells[standInID])

            // Close tab0 -> enters dying with an in-flight close animation.
            rig.model.tabs.removeAll { $0.id == TabID("tab0") }
            strip.sync(fromModel: true)
            try #require(strip.dying.contains(TabID("tab0")), "SETUP: tab0 should be closing with motion")

            // Pure stand-in -> real tab handover while tab0 is still closing.
            rig.model.successors[realID] = standInID
            rig.model.tabs = [
                TabItem(id: TabID("tab1"), title: "One"),
                TabItem(id: realID, title: "Real Tab"),
            ]
            rig.model.selectedID = realID
            strip.sync(fromModel: true)

            #expect(strip.cells[realID] === originalStandInCell,
                    "handover must reuse the stand-in cell")
            #expect(strip.dying.contains(TabID("tab0")),
                    "pure stand-in handover with ui.animations.newTab off must not kill in-flight close animation")
        }
    }

    // MARK: - 5. Group drag-out honors drop index & syncGroupMembership settles cleanly

    @Test(.enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"), .timeLimit(.minutes(2)))
    func removingTabFromGroupAtIndexMovesTabToDroppedSlot() async throws {
        try await AppHarnessWindows.withApp { services, connection in
            let pane = try MoveToNewWindowTests.firstPane(services)
            let b1 = try await MoveToNewWindowTests.browserTab(in: pane, services, connection)
            let b2 = try await MoveToNewWindowTests.browserTab(in: pane, services, connection)
            try await PinnedPageTests.until({ pane.tabs.count >= 3 })

            // Group b1 and b2 together; initial pane order is [t0, b1(G), b2(G)].
            let controller = try #require(services.paneController(for: pane))
            controller.handleGroup(.createGroup(TabGroupItem(id: TabGroupID("tmp"), name: "G", colorToken: .blue), tabs: [StripTabID(b1.id), StripTabID(b2.id)]))
            try await PinnedPageTests.until({ b1.tabGroup != nil && b2.tabGroup == b1.tabGroup })

            // Drag b2 out of the group to display index 0 (before t0).
            controller.handleGroup(.removeFromGroup(StripTabID(b2.id), index: 0))
            try await PinnedPageTests.until({ b2.tabGroup == nil && pane.tabs.first?.id == b2.id })
            #expect(b2.tabGroup == nil)
            #expect(pane.tabs.first?.id == b2.id,
                    "removing tab from group with index 0 must place it at index 0, got \(pane.tabs.map(\.id))")

            // syncGroupMembership returns false when membership already matches (.keep).
            #expect(controller.syncGroupMembership(of: b2, to: nil) == false)
        }
    }
}
