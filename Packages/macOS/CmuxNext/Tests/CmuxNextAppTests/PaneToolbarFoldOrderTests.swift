import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import QuartzCore
import Testing

/// The pane's native top right buttons fold at discrete visibility breakpoints with hysteresis and fast transitions
/// (Leo 2026-12-18, Option #1): Browser, then Terminal, then Changes, then Session Info, never the chat's "...";
/// pinned buttons fold last (#77345). Every resting width settles every button to 100% full size or 100% collapsed into "...".
@MainActor @Suite(.serialized, .closesItsWindows) struct PaneToolbarFoldOrderTests {
    private static let chatTools = [
        PaneTabRowTool(id: "inspector", symbol: "view.list.short", label: "Session Info"),
        PaneTabRowTool(id: "changes", symbol: "plusminus", label: "Changes"),
        PaneTabRowTool(id: "terminal", symbol: "terminal", label: "Terminal"),
        PaneTabRowTool(id: "browser", symbol: "globe", label: "Browser"),
        PaneTabRowTool(id: "chat-menu", symbol: "action.more.vertical", label: "Chat menu",
                       menu: [PaneTabRowMenuItem(id: "rename", label: "Rename")]),
    ]

    private func shown(at width: CGFloat, pins: [PaneToolbarItem] = []) -> (view: PaneToolbarView, ids: [String]) {
        let view = PaneToolbarView(frame: NSRect(x: 0, y: 0, width: width, height: 30))
        view.show(pins, nativeItems: Self.chatTools)
        view.layoutSubtreeIfNeeded()
        let ids = zip(pins.map(\.id) + Self.chatTools.map(\.id), view.buttons + view.nativeButtons)
            .filter { !$0.1.isHidden }.map(\.0)
        return (view, ids)
    }

    /// A page tool is the web header's pill square (``PaneToolbarHeaderGlyph/side``), not the tab row's
    /// ``Metrics/tabBarControlSide``: the room for `slots` of them.
    private func room(_ slots: Int) -> CGFloat {
        PaneToolbarView.trailingGap + CGFloat(slots) * PaneToolbarHeaderGlyph.side + CGFloat(max(0, slots - 1)) * PaneToolbarView.toolGap
    }

    @Test func toolsFoldBrowserThenTerminalThenChangesThenSessionInfoNeverMore() {
        #expect(shown(at: room(5)).ids == ["inspector", "changes", "terminal", "browser", "chat-menu"])
        #expect(shown(at: room(4)).ids == ["inspector", "changes", "terminal", "chat-menu"])
        #expect(shown(at: room(3)).ids == ["inspector", "changes", "chat-menu"])
        #expect(shown(at: room(2)).ids == ["inspector", "chat-menu"])
        #expect(shown(at: room(1)).ids == ["chat-menu"])
        // With no room at all (a 1 pt bar) More hides rather than draw over the tabs (`PaneToolbarView.layout()`).
        #expect(shown(at: 1).ids == [], "More draws outside a bar with no room")
    }

    /// The folded tools are the ones the chat's "..." lists, in the row's order.
    @Test func foldedToolsAreUnderMore() {
        let (view, _) = shown(at: room(3))
        #expect(view.nativeOverflowItems().map(\.title) == ["Terminal", "Browser"])
    }

    /// At every resting width (including mid-threshold widths that previously left a 0.5-scale / 0.5-alpha ghost button),
    /// every visible button sits at 100% full width, full alpha, full tint opacity, and identity scale, while every hidden
    /// button is collapsed into "..." — zero halfway resting buttons!
    @Test func everyRestingWidthHasZeroHalfwayButtons() {
        let side = PaneToolbarHeaderGlyph.side
        let edge = PaneToolbarView.trailingGap - max(0, (Metrics.tabBarControlSide - side) / 2)
        let fullInkAlpha = Palette.textSecondary.alphaComponent
        let view = PaneToolbarView(frame: NSRect(x: 0, y: 0, width: room(5) + 20, height: 30))
        view.show(nativeItems: Self.chatTools)
        view.layoutSubtreeIfNeeded()

        // Sweep down across every breakpoint (including mid-threshold widths like room(5) - 13) and back up.
        let widths = Array(stride(from: room(5) + 20, through: room(1), by: -1.5))
            + Array(stride(from: room(1), through: room(5) + 20, by: 1.5))
        for width in widths {
            let fitted = view.tabRowWidth(fitting: width)
            #expect(fitted <= width + 0.01, "bar never exceeds budget at \(width) pt")
            view.frame.size.width = fitted
            view.layoutSubtreeIfNeeded()

            let more = view.nativeButtons[4]
            #expect(!more.isHidden, "More stays visible at \(width) pt")
            #expect(abs(more.frame.maxX - (fitted - edge)) < 0.01, "More keeps the trailing slot at \(width) pt")

            let foldedIDs = Set(view.foldedNativeToolIDs)
            for (tool, button) in zip(Self.chatTools, view.nativeButtons) {
                if button.isHidden {
                    #expect(foldedIDs.contains(tool.id), "hidden tool \(tool.id) is listed in \"...\" at \(width) pt")
                } else {
                    #expect(!foldedIDs.contains(tool.id), "visible tool \(tool.id) is not duplicated in \"...\" at \(width) pt")
                    #expect(abs(button.frame.width - side) < 0.01, "visible \(tool.id) rests at 100% width (\(button.frame.width) != \(side)) at \(width) pt")
                    #expect(button.alphaValue == 1.0, "visible \(tool.id) rests at full alpha at \(width) pt")
                    let tintAlpha = button.contentTintColor?.alphaComponent ?? 0
                    #expect(abs(tintAlpha - fullInkAlpha) < 0.01, "visible \(tool.id) rests at full tint alpha at \(width) pt")
                    if let layer = button.layer {
                        #expect(layer.opacity == 1.0, "visible \(tool.id) layer rests at full opacity at \(width) pt")
                        #expect(CATransform3DEqualToTransform(layer.transform, CATransform3DIdentity),
                                "visible \(tool.id) layer rests at identity scale at \(width) pt")
                    }
                }
            }
        }
    }

    /// Pins fold after every chat tool but More.
    @Test func pinnedButtonsFoldLast() {
        let pin = PaneToolbarItem(id: "splitRight", title: "Split Right", symbol: "square.split.2x1", shortcut: nil)
        #expect(shown(at: room(2), pins: [pin]).ids == ["splitRight", "chat-menu"])
        #expect(shown(at: room(3), pins: [pin]).ids == ["splitRight", "inspector", "chat-menu"])
        #expect(shown(at: room(1), pins: [pin]).ids == ["chat-menu"])
    }

    @Test func discretePlanNeverExceedsRoomAndMatchesWholeButtonWidths() {
        let widths: [CGFloat] = [24, 24, 24, 24]
        let gap: CGFloat = 2
        let validWidths: Set<CGFloat> = [24, 50, 76, 102]
        for room in stride(from: CGFloat(0), through: 110, by: 0.5) {
            let plan = PaneToolbarView.foldPlan(widths: widths, order: [3, 2, 1], gap: gap, fixed: 0, room: room)
            #expect(validWidths.contains(plan.drawnWidth), "drawnWidth \(plan.drawnWidth) must be a whole-button step at room \(room)")
            if room >= 102 {
                #expect(plan.folded.isEmpty)
            } else if room >= 24 {
                #expect(plan.drawnWidth <= room)
            }
            #expect(!plan.folded.contains(0), "an item outside the order never folds")
        }
    }

    /// Hysteresis prevents rapid flicker when dragging back and forth around a visibility breakpoint.
    @Test func hysteresisPreventsBoundaryOscillation() {
        let widths: [CGFloat] = [24, 24, 24, 24, 24] // 5 buttons, natural = 128, steps: 128, 102, 76, 50, 24
        let order = [3, 2, 1, 0]
        let gap: CGFloat = 2
        let h = PaneToolbarFoldPlanner.hysteresis

        // Start wide (0 folded), drop 1 pt below 128 -> immediately folds button 3 (k = 1).
        let folded = PaneToolbarView.foldPlan(widths: widths, order: order, gap: gap, fixed: 0,
                                              room: 127, previouslyFolded: 0, hysteresis: h)
        #expect(folded.folded == [3])
        #expect(folded.drawnWidth == 102)

        // Jittering right across the 128 pt boundary (up to 128 + h - 0.5) keeps button 3 folded (no flicker).
        for jitter in [CGFloat(128), 130, 134, 128 + h - 0.5, 127, 132] {
            let held = PaneToolbarView.foldPlan(widths: widths, order: order, gap: gap, fixed: 0,
                                                room: jitter, previouslyFolded: 1, hysteresis: h)
            #expect(held.folded == [3], "room \(jitter) inside hysteresis band must not oscillate")
        }

        // Clearing 128 + h cleanly unfolds button 3 back to full row (k = 0).
        let unfolded = PaneToolbarView.foldPlan(widths: widths, order: order, gap: gap, fixed: 0,
                                                room: 128 + h, previouslyFolded: 1, hysteresis: h)
        #expect(unfolded.folded.isEmpty)
        #expect(unfolded.drawnWidth == 128)

        // Stepping back down slightly (still >= 128) stays unfolded (no flicker on the other side either).
        let stillOpen = PaneToolbarView.foldPlan(widths: widths, order: order, gap: gap, fixed: 0,
                                                 room: 128, previouslyFolded: 0, hysteresis: h)
        #expect(stillOpen.folded.isEmpty)
    }

    /// Hysteresis holds across live `PaneToolbarView` divider queries and survives in-place toggle updates.
    @Test func liveToolbarHysteresisAndToggleStability() {
        let view = PaneToolbarView(frame: NSRect(x: 0, y: 0, width: room(5) + 20, height: 30))
        view.show(nativeItems: Self.chatTools)
        view.layoutSubtreeIfNeeded()
        #expect(view.foldedNativeToolIDs.isEmpty)

        // Cross below the 5-button threshold: browser folds cleanly.
        let below = room(5) - 2
        view.frame.size.width = view.tabRowWidth(fitting: below)
        view.layoutSubtreeIfNeeded()
        #expect(view.foldedNativeToolIDs == ["browser"])

        // Oscillate within the hysteresis band [room(5) - 2, room(5) + hysteresis - 1]: browser stays folded.
        let h = PaneToolbarView.foldHysteresis
        for width in [room(5), room(5) + h / 2, room(5) + h - 1, room(5) - 1] {
            view.frame.size.width = view.tabRowWidth(fitting: width)
            view.layoutSubtreeIfNeeded()
            #expect(view.foldedNativeToolIDs == ["browser"], "browser must stay folded inside hysteresis band at \(width)")
        }

        // Toggling Session Info while resting inside the hysteresis band must not reset hysteresis.
        var toggledTools = Self.chatTools
        toggledTools[0] = PaneTabRowTool(id: "inspector", symbol: "view.list.short", label: "Session Info", toggled: true)
        view.show(nativeItems: toggledTools)
        view.frame.size.width = view.tabRowWidth(fitting: room(5) + h / 2)
        view.layoutSubtreeIfNeeded()
        #expect(view.foldedNativeToolIDs == ["browser"], "toggling Session Info must not perturb hysteresis")

        // Expanding past room(5) + hysteresis cleanly unfolds browser back to 100% full width.
        let above = room(5) + h
        view.frame.size.width = view.tabRowWidth(fitting: above)
        view.layoutSubtreeIfNeeded()
        #expect(view.foldedNativeToolIDs.isEmpty)
        #expect(view.nativeButtons[3].frame.width == PaneToolbarHeaderGlyph.side)
    }

    /// Centered scale helper preserves the button's center point, and Reduce Motion suppresses scale/slide animations.
    @Test func centeredScaleAndReduceMotionContract() {
        let rect = CGRect(x: 0, y: 0, width: 24, height: 24)
        let scaled = PaneToolbarFoldAnimator.centeredScale(PaneToolbarFoldAnimator.collapsedScale, in: rect)
        let affine = CATransform3DGetAffineTransform(scaled)
        let center = CGPoint(x: rect.midX, y: rect.midY).applying(affine)
        #expect(abs(center.x - rect.midX) < 0.001)
        #expect(abs(center.y - rect.midY) < 0.001)
        let origin = CGPoint.zero.applying(affine)
        #expect(abs(origin.x - 3.0) < 0.001, "0.75 scale on 24 pt box insets by 3 pt")

        let priorReduce = Motion.reduceMotionOverride
        defer { Motion.reduceMotionOverride = priorReduce }
        Motion.reduceMotionOverride = true

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.closeAfterTest() }
        let view = PaneToolbarView(frame: NSRect(x: 0, y: 0, width: room(5), height: 30))
        view.show(nativeItems: Self.chatTools)
        window.contentView?.addSubview(view)
        view.layoutSubtreeIfNeeded()

        // Fold and unfold under Reduce Motion: no transform animation added, resting state still clean.
        view.frame.size.width = view.tabRowWidth(fitting: room(4))
        view.layoutSubtreeIfNeeded()
        #expect(view.foldedNativeToolIDs == ["browser"])
        for button in view.nativeButtons where !button.isHidden {
            #expect(button.layer?.animation(forKey: "transform") == nil, "Reduce Motion skips transform animations")
        }

        view.frame.size.width = view.tabRowWidth(fitting: room(5) + PaneToolbarView.foldHysteresis)
        view.layoutSubtreeIfNeeded()
        #expect(view.foldedNativeToolIDs.isEmpty)
        for button in view.nativeButtons {
            #expect(button.layer?.animation(forKey: "transform") == nil, "Reduce Motion skips unfold scale animations")
            #expect(CATransform3DEqualToTransform(button.layer?.transform ?? CATransform3DIdentity, CATransform3DIdentity))
        }
    }
}
