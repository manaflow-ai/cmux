import AppKit
import CmuxNextDesign
import CmuxNextDesignTestSupport
@testable import CmuxNextTabs
import CmuxNextTestSupport
import QuartzCore
import Testing

/// Leo (2026-12-29): the `±` (`changes`) diff button must collapse and expand smoothly with animation
/// instead of reserving a permanent blank hole between `[≡]` (`inspector`) and `[>_]` (`terminal`) when
/// a chat has no active diff.
@MainActor @Suite(.designSettingsHeld, .serialized, .closesItsWindows)
struct PaneToolbarChangesSlotAnimationTests {
    private static let toolsWithDiff = [
        PaneTabRowTool(id: "inspector", symbol: "view.list.short", label: "Session Info"),
        PaneTabRowTool(id: "changes", symbol: "plusminus", label: "Changes"),
        PaneTabRowTool(id: "terminal", symbol: "terminal", label: "Terminal"),
        PaneTabRowTool(id: "browser", symbol: "globe", label: "Browser"),
        PaneTabRowTool(id: "chat-menu", symbol: "action.more.vertical", label: "Chat menu",
                       menu: [PaneTabRowMenuItem(id: "rename", label: "Rename")]),
    ]

    private static let toolsWithoutDiff = [
        PaneTabRowTool(id: "inspector", symbol: "view.list.short", label: "Session Info"),
        PaneTabRowTool(id: "terminal", symbol: "terminal", label: "Terminal"),
        PaneTabRowTool(id: "browser", symbol: "globe", label: "Browser"),
        PaneTabRowTool(id: "chat-menu", symbol: "action.more.vertical", label: "Chat menu",
                       menu: [PaneTabRowMenuItem(id: "rename", label: "Rename")]),
    ]

    private func makeOnWindowBar(width: CGFloat = 240, height: CGFloat = 32) -> (window: NSWindow, container: NSView, bar: PaneToolbarView) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 60),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        let bar = PaneToolbarView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        container.addSubview(bar)
        window.contentView = container
        return (window, container, bar)
    }

    private func expectedWidth(for bar: PaneToolbarView) -> CGFloat {
        let count = bar.nativeButtons.count
        let sum = bar.nativeButtons.reduce(CGFloat.zero) { $0 + $1.preferredWidth }
        let gaps = CGFloat(max(count - 1, 0)) * PaneToolbarView.toolGap
        return sum + gaps + PaneToolbarView.trailingGap
    }

    @Test func absentChangesLeavesZeroBlankGapAtRest() {
        let bar = PaneToolbarView(frame: NSRect(x: 0, y: 0, width: 240, height: 32))
        bar.show(nativeItems: Self.toolsWithoutDiff)
        bar.layoutSubtreeIfNeeded()

        let expected4 = expectedWidth(for: bar)
        #expect(abs(bar.tabRowWidth - expected4) < 0.01, "expected exact 4-button width \(expected4), got \(bar.tabRowWidth)")
        #expect(abs(bar.intrinsicContentSize.width - expected4) < 0.01)

        let frames = Dictionary(uniqueKeysWithValues: zip(Self.toolsWithoutDiff.map(\.id), bar.nativeButtons.map(\.frame)))
        let inspector = frames["inspector"]!
        let terminal = frames["terminal"]!
        let gapBetween = terminal.minX - inspector.maxX
        #expect(abs(gapBetween - PaneToolbarView.toolGap) < 0.01,
                "inspector should sit next to terminal with normal toolGap (\(PaneToolbarView.toolGap)), got \(gapBetween)")
    }

    @Test func narrowPaneWithoutDiffFoldsNormallyWithoutPhantomChangesItem() {
        let twoSlots = PaneToolbarView.trailingGap + 2 * PaneToolbarHeaderGlyph.side + PaneToolbarView.toolGap
        let bar = PaneToolbarView(frame: NSRect(x: 0, y: 0, width: twoSlots, height: 32))
        bar.show(nativeItems: Self.toolsWithoutDiff)
        bar.layoutSubtreeIfNeeded()

        let visibleIDs = zip(Self.toolsWithoutDiff.map(\.id), bar.nativeButtons).filter { !$0.1.isHidden }.map(\.0)
        #expect(visibleIDs == ["inspector", "chat-menu"])
        #expect(!bar.foldedNativeToolIDs.contains("changes"))
        #expect(bar.foldedNativeToolIDs == ["terminal", "browser"])
    }

    @Test func offWindowAndReduceMotionSnapImmediately() {
        // Off-window snaps immediately in both directions.
        let offWindow = PaneToolbarView(frame: NSRect(x: 0, y: 0, width: 240, height: 32))
        offWindow.show(nativeItems: Self.toolsWithDiff)
        offWindow.layoutSubtreeIfNeeded()
        let fullWidth = expectedWidth(for: offWindow)
        #expect(abs(offWindow.tabRowWidth - fullWidth) < 0.01)

        let neighborsBefore = [offWindow.nativeButtons[0], offWindow.nativeButtons[2], offWindow.nativeButtons[3], offWindow.nativeButtons[4]]
        let changesButton = offWindow.nativeButtons[1]

        offWindow.show(nativeItems: Self.toolsWithoutDiff)
        offWindow.layoutSubtreeIfNeeded()
        #expect(!(offWindow.changesSlot.motion?.isRunning ?? false))
        #expect(offWindow.changesSlot.collapsing == nil)
        #expect(changesButton.superview == nil, "collapsed button must be removed cleanly")
        #expect(abs(offWindow.tabRowWidth - expectedWidth(for: offWindow)) < 0.01)
        for (a, b) in zip(neighborsBefore, offWindow.nativeButtons) {
            #expect(a === b, "neighbor buttons should be reused in-place")
        }

        offWindow.show(nativeItems: Self.toolsWithDiff)
        offWindow.layoutSubtreeIfNeeded()
        #expect(!(offWindow.changesSlot.motion?.isRunning ?? false))
        #expect(abs(offWindow.tabRowWidth - fullWidth) < 0.01)
        #expect(offWindow.nativeButtons[1].alphaValue == 1)

        // On-window with reduceMotion active also snaps immediately.
        let previousOverride = Motion.reduceMotionOverride
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = previousOverride }

        let (window, _, bar) = makeOnWindowBar()
        defer { window.close() }
        bar.show(nativeItems: Self.toolsWithDiff)
        bar.layoutSubtreeIfNeeded()

        bar.show(nativeItems: Self.toolsWithoutDiff)
        bar.layoutSubtreeIfNeeded()
        #expect(!(bar.changesSlot.motion?.isRunning ?? false))
        #expect(bar.changesSlot.collapsing == nil)
        #expect(abs(bar.tabRowWidth - expectedWidth(for: bar)) < 0.01)

        bar.show(nativeItems: Self.toolsWithDiff)
        bar.layoutSubtreeIfNeeded()
        #expect(!(bar.changesSlot.motion?.isRunning ?? false))
        #expect(abs(bar.tabRowWidth - fullWidth) < 0.01)
    }

    @Test func liveCollapseAndExpandAnimateWidthOpacityAndPositionSmoothly() throws {
        let previousOverride = Motion.reduceMotionOverride
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = previousOverride }

        let (window, container, bar) = makeOnWindowBar()
        defer { window.close() }
        bar.reveal.isEnabled = false // keep revealed alpha at 1 so opacity maps 1:1 to progress

        bar.show(nativeItems: Self.toolsWithDiff)
        bar.layoutSubtreeIfNeeded()
        let width5 = bar.tabRowWidth
        let initialFrames = Dictionary(uniqueKeysWithValues: zip(Self.toolsWithDiff.map(\.id), bar.nativeButtons.map(\.frame)))
        let neighbors = [bar.nativeButtons[0], bar.nativeButtons[2], bar.nativeButtons[3], bar.nativeButtons[4]]
        let outgoingChanges = bar.nativeButtons[1]

        let collapseDuration = Motion.tabs.duration(.disappear, in: window)
        let canAnimate = Motion.tabs.canAnimate(in: bar) && collapseDuration > 0

        // Trigger collapse: `changes` disappears.
        bar.show(nativeItems: Self.toolsWithoutDiff)
        bar.layoutSubtreeIfNeeded()

        for (a, b) in zip(neighbors, bar.nativeButtons) {
            #expect(a === b, "neighbor buttons must stay mounted in-place during collapse")
        }

        if canAnimate {
            try #require((bar.changesSlot.motion?.isRunning ?? false))
            try #require(bar.changesSlot.collapsingButton === outgoingChanges)
            #expect(outgoingChanges.superview === bar, "collapsing button stays mounted during collapse")
            #expect(!outgoingChanges.isEnabled)

            let steps = 6
            let dt = collapseDuration / Double(steps)
            var previousWidth = width5
            var previousAlpha: CGFloat = 1
            var previousInspectorX = initialFrames["inspector"]!.minX

            for stepIndex in 1..<steps {
                container.needsLayout = false
                _ = bar.changesSlot.motion?.motionStep(dt)
                #expect(container.needsLayout, "superview must be marked for layout on every animation tick")
                bar.layoutSubtreeIfNeeded()

                let w = bar.tabRowWidth
                let alpha = outgoingChanges.alphaValue
                let inspectorX = bar.nativeButtons[0].frame.minX
                #expect(w < previousWidth, "step \(stepIndex): width must decrease monotonically (\(w) vs \(previousWidth))")
                #expect(alpha < previousAlpha, "step \(stepIndex): opacity must decrease monotonically (\(alpha) vs \(previousAlpha))")
                #expect(inspectorX > previousInspectorX, "step \(stepIndex): inspector must glide rightward toward terminal")
                // Trailing buttons (`terminal`, `browser`, `chat-menu`) never move.
                #expect(bar.nativeButtons[1].frame == initialFrames["terminal"]!)
                #expect(bar.nativeButtons[2].frame == initialFrames["browser"]!)
                #expect(bar.nativeButtons[3].frame == initialFrames["chat-menu"]!)

                previousWidth = w
                previousAlpha = alpha
                previousInspectorX = inspectorX
            }

            // Finish collapse.
            _ = bar.changesSlot.motion?.motionStep(dt)
            bar.changesSlot.motion?.motionSettle()
            bar.layoutSubtreeIfNeeded()
        }

        let width4 = expectedWidth(for: bar)
        #expect(!(bar.changesSlot.motion?.isRunning ?? false))
        #expect(bar.changesSlot.collapsing == nil)
        #expect(outgoingChanges.superview == nil, "collapsed button must be removed once progress reaches 0")
        #expect(abs(bar.tabRowWidth - width4) < 0.01)
        #expect(abs(bar.intrinsicContentSize.width - width4) < 0.01)
        let settledGap = bar.nativeButtons[1].frame.minX - bar.nativeButtons[0].frame.maxX
        #expect(abs(settledGap - PaneToolbarView.toolGap) < 0.01, "no blank hole after collapse: gap=\(settledGap)")

        // Trigger expand: `changes` reappears.
        let expandDuration = Motion.tabs.duration(.appear, in: window)
        bar.show(nativeItems: Self.toolsWithDiff)
        bar.layoutSubtreeIfNeeded()

        let expandedChanges = bar.nativeButtons[1]
        for (a, b) in zip(neighbors, [bar.nativeButtons[0], bar.nativeButtons[2], bar.nativeButtons[3], bar.nativeButtons[4]]) {
            #expect(a === b, "neighbor buttons must stay mounted in-place during expand")
        }

        if canAnimate && expandDuration > 0 {
            try #require((bar.changesSlot.motion?.isRunning ?? false))
            #expect(abs(bar.tabRowWidth - width4) < 0.01, "expand starts continuously from collapsed width")
            let steps = 6
            let dt = expandDuration / Double(steps)
            var previousWidth = width4
            var previousAlpha: CGFloat = 0

            for stepIndex in 1..<steps {
                _ = bar.changesSlot.motion?.motionStep(dt)
                bar.layoutSubtreeIfNeeded()

                let w = bar.tabRowWidth
                let alpha = expandedChanges.alphaValue
                #expect(w > previousWidth, "step \(stepIndex): width must increase monotonically (\(w) vs \(previousWidth))")
                #expect(alpha > previousAlpha, "step \(stepIndex): opacity must increase monotonically (\(alpha) vs \(previousAlpha))")
                previousWidth = w
                previousAlpha = alpha
            }

            _ = bar.changesSlot.motion?.motionStep(dt)
            bar.changesSlot.motion?.motionSettle()
            bar.layoutSubtreeIfNeeded()
        }

        #expect(!(bar.changesSlot.motion?.isRunning ?? false))
        #expect(abs(bar.tabRowWidth - width5) < 0.01)
        #expect(abs(bar.intrinsicContentSize.width - width5) < 0.01)
        #expect(expandedChanges.alphaValue == 1)
        #expect(HoverReveal.owner(of: expandedChanges) === bar.reveal)
        if let layer = expandedChanges.layer {
            #expect(CATransform3DIsIdentity(layer.transform))
        }
    }

    @Test func midAnimationReversalStaysContinuousWithoutFlickerOrStuckState() throws {
        let previousOverride = Motion.reduceMotionOverride
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = previousOverride }

        let (window, _, bar) = makeOnWindowBar()
        defer { window.close() }
        bar.reveal.isEnabled = false

        bar.show(nativeItems: Self.toolsWithDiff)
        bar.layoutSubtreeIfNeeded()
        let width5 = bar.tabRowWidth
        let originalChanges = bar.nativeButtons[1]

        let collapseDuration = Motion.tabs.duration(.disappear, in: window)
        let expandDuration = Motion.tabs.duration(.appear, in: window)
        guard Motion.tabs.canAnimate(in: bar), collapseDuration > 0, expandDuration > 0 else { return }

        // Start collapsing, step halfway.
        bar.show(nativeItems: Self.toolsWithoutDiff)
        _ = bar.changesSlot.motion?.motionStep(collapseDuration / 2)
        bar.layoutSubtreeIfNeeded()

        let midCollapseProgress = bar.changesSlot.progress
        let midCollapseWidth = bar.tabRowWidth
        #expect(midCollapseProgress > 0.1 && midCollapseProgress < 0.9)

        // Reverse mid-collapse: `changes` reappears!
        bar.show(nativeItems: Self.toolsWithDiff)
        bar.layoutSubtreeIfNeeded()
        #expect(bar.nativeButtons[1] === originalChanges, "mid-collapse reversal must reclaim the mounted button")
        #expect(originalChanges.isEnabled)
        #expect(abs(bar.changesSlot.progress - midCollapseProgress) < 0.001, "reversal must keep progress continuous")
        #expect(abs(bar.tabRowWidth - midCollapseWidth) < 0.01, "reversal must keep width continuous")

        // Step partway through expand, then reverse back to collapse!
        _ = bar.changesSlot.motion?.motionStep(expandDuration / 3)
        bar.layoutSubtreeIfNeeded()
        let midExpandProgress = bar.changesSlot.progress
        let midExpandWidth = bar.tabRowWidth
        #expect(midExpandProgress > midCollapseProgress && midExpandProgress < 1)

        bar.show(nativeItems: Self.toolsWithoutDiff)
        bar.layoutSubtreeIfNeeded()
        #expect(bar.changesSlot.collapsingButton === originalChanges)
        #expect(abs(bar.changesSlot.progress - midExpandProgress) < 0.001)
        #expect(abs(bar.tabRowWidth - midExpandWidth) < 0.01)

        // Settle collapse to 0 cleanly.
        bar.changesSlot.motion?.motionSettle()
        bar.layoutSubtreeIfNeeded()
        #expect(!(bar.changesSlot.motion?.isRunning ?? false))
        #expect(bar.changesSlot.collapsing == nil)
        #expect(originalChanges.superview == nil)
        #expect(abs(bar.tabRowWidth - expectedWidth(for: bar)) < 0.01)

        // Expand cleanly back to full width5.
        bar.show(nativeItems: Self.toolsWithDiff)
        bar.changesSlot.motion?.motionSettle()
        bar.layoutSubtreeIfNeeded()
        #expect(abs(bar.tabRowWidth - width5) < 0.01)
    }

    @Test func crowdedPaneReclaimsSpaceCleanlyWhenSettledWithoutDiff() {
        let items = (0..<6).map { TabItem(id: TabID("t\($0)"), title: "Long Session Tab \($0)") }
        let model = TabStripModel(tabs: items, selectedID: items[0].id)
        let strip = TabStripView(model: model)
        let bar = PaneToolbarView()
        bar.strip = strip

        // 860 pt: wide enough that all 5 tools fit without narrow-pane folding, while 6 tabs remain crowded.
        let paneWidth: CGFloat = 860
        let stripHeight: CGFloat = 34
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: paneWidth, height: 60), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: paneWidth, height: stripHeight))
        container.addSubview(strip)
        container.addSubview(bar)
        window.contentView = container

        func layOutRow() -> (stripWidth: CGFloat, barWidth: CGFloat) {
            let shownTools = bar.paneWidth(in: paneWidth, sharing: true)
            let tools = bar.paneWidth(in: paneWidth, sharing: false)
            let kept = bar.stripSlot(tools, in: paneWidth, of: model, recording: true, sharer: nil)
            let slot = TabRowSlotFit.base(kept: kept, own: shownTools, width: paneWidth, tabs: strip.naturalWidth)
            strip.frame = NSRect(x: 0, y: 0, width: paneWidth - slot, height: stripHeight)
            bar.frame = TabRowSlotFit.toolbarFrame(width: paneWidth, minY: 0, height: stripHeight, slot: slot, tools: tools, shown: shownTools, rowNeed: 0)
            strip.layoutSubtreeIfNeeded()
            strip.syncFromModel()
            bar.layoutSubtreeIfNeeded()
            return (strip.frame.width, bar.frame.width)
        }

        // Tab 0 has diff (`±` shown).
        bar.show(nativeItems: Self.toolsWithDiff)
        let withDiff = layOutRow()

        // Switch to Tab 1 without diff (`±` absent) and settle animation.
        model.selectedID = items[1].id
        bar.show(nativeItems: Self.toolsWithoutDiff)
        bar.changesSlot.settle()
        let withoutDiff = layOutRow()

        let expectedDelta = PaneToolbarHeaderGlyph.side + PaneToolbarView.toolGap
        #expect(abs((withDiff.barWidth - withoutDiff.barWidth) - expectedDelta) < 0.5,
                "settled toolbar without diff must reclaim the changes slot width")
        #expect(abs((withoutDiff.stripWidth - withDiff.stripWidth) - expectedDelta) < 0.5,
                "crowded tab strip must reclaim the collapsed diff slot width")
    }

    @Test func changesSlotInterpolationIsMonotonicSymmetricAndContinuous() {
        let bar = PaneToolbarView(frame: NSRect(x: 0, y: 0, width: 240, height: 32))
        bar.reveal.isEnabled = false
        bar.show(nativeItems: Self.toolsWithDiff)
        bar.layoutSubtreeIfNeeded()
        let width5 = bar.tabRowWidth
        let width4Expected = width5 - (PaneToolbarHeaderGlyph.side + PaneToolbarView.toolGap)
        let inspectorBefore = bar.nativeButtons[0].frame
        let terminalBefore = bar.nativeButtons[2].frame
        let changesButton = bar.nativeButtons[1]

        // Drive the collapse animation directly via changesSlot.animateCollapse with an explicit duration.
        let collapsing = PaneToolbarChangesSlot.Collapsing(
            item: Self.toolsWithDiff[1],
            button: changesButton,
            glassSurface: nil,
            nativeOffset: 1
        )
        bar.nativeButtons.remove(at: 1)
        bar.nativeItems = Self.toolsWithoutDiff
        bar.reveal.remove(changesButton)
        changesButton.isEnabled = false
        bar.changesSlot.animateCollapse(collapsing: collapsing, in: bar, duration: 0.2)
        #expect((bar.changesSlot.motion?.isRunning ?? false))

        var previousWidth = width5
        var previousAlpha: CGFloat = 1
        var previousInspectorX = inspectorBefore.minX
        for _ in 1...4 {
            _ = bar.changesSlot.motion?.motionStep(0.04)
            bar.layoutSubtreeIfNeeded()
            let w = bar.tabRowWidth
            let alpha = changesButton.alphaValue
            let inspectorX = bar.nativeButtons[0].frame.minX
            #expect(w < previousWidth && w > width4Expected)
            #expect(alpha < previousAlpha && alpha > 0)
            #expect(inspectorX > previousInspectorX)
            #expect(bar.nativeButtons[1].frame == terminalBefore, "terminal stays pinned while inspector glides right")
            // Symmetry: changes sits centered between inspector.maxX and terminal.minX.
            let leftGap = changesButton.frame.minX - bar.nativeButtons[0].frame.maxX
            let rightGap = terminalBefore.minX - changesButton.frame.maxX
            #expect(abs(leftGap - rightGap) < 0.5, "changes should remain centered between inspector and terminal (\(leftGap) vs \(rightGap))")
            previousWidth = w
            previousAlpha = alpha
            previousInspectorX = inspectorX
        }

        // Settle collapse to 0 cleanly.
        bar.changesSlot.motion?.motionSettle()
        bar.layoutSubtreeIfNeeded()
        #expect(!(bar.changesSlot.motion?.isRunning ?? false))
        #expect(bar.changesSlot.collapsing == nil)
        #expect(changesButton.superview == nil)
        #expect(abs(bar.tabRowWidth - width4Expected) < 0.01)
        #expect(abs((bar.nativeButtons[1].frame.minX - bar.nativeButtons[0].frame.maxX) - PaneToolbarView.toolGap) < 0.01)
    }

    @Test func minimalModeHiddenControlsNeverFlashDuringCollapseOrExpand() {
        let previousOverride = Motion.reduceMotionOverride
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = previousOverride }

        let (window, _, bar) = makeOnWindowBar()
        defer { window.close() }
        bar.reveal.isEnabled = true
        bar.reveal.restAlpha = 0
        bar.reveal.setPointerInside(false)

        bar.show(nativeItems: Self.toolsWithDiff)
        bar.layoutSubtreeIfNeeded()
        let outgoing = bar.nativeButtons[1]
        #expect(outgoing.alphaValue == 0, "Minimal Mode hides toolbar buttons at rest")

        // Clearing diff in Minimal Mode must never flash the collapsing button visible on frame 0 or mid-collapse.
        bar.show(nativeItems: Self.toolsWithoutDiff)
        #expect(outgoing.alphaValue == 0, "reveal.remove must not flash collapsing button before layout")
        bar.layoutSubtreeIfNeeded()
        #expect(outgoing.alphaValue == 0, "collapsing button must remain at alpha 0 in Minimal Mode at progress 1")
        _ = bar.changesSlot.motion?.motionStep(0.05)
        bar.layoutSubtreeIfNeeded()
        #expect(outgoing.alphaValue == 0, "collapsing button must remain at alpha 0 mid-collapse in Minimal Mode")
        bar.changesSlot.settle()
        bar.layoutSubtreeIfNeeded()

        // Re-adding diff in Minimal Mode must also keep alpha at 0 while hidden at rest.
        bar.show(nativeItems: Self.toolsWithDiff)
        let incoming = bar.nativeButtons[1]
        #expect(incoming.alphaValue == 0)
        bar.layoutSubtreeIfNeeded()
        #expect(incoming.alphaValue == 0)
        _ = bar.changesSlot.motion?.motionStep(0.05)
        bar.layoutSubtreeIfNeeded()
        #expect(incoming.alphaValue == 0)
        bar.changesSlot.settle()
        bar.layoutSubtreeIfNeeded()
        #expect(incoming.alphaValue == 0)
    }
}
