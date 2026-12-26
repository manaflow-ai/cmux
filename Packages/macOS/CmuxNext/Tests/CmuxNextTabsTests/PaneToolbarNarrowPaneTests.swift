import AppKit
import CmuxNextDesign
import CmuxNextDesignTestSupport
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// A narrow pane folds the chat's tools into its "..." before its tabs lose their titles (Leo 2026-12-14: "what if we
/// had the terminal/browser icon, maybe even session info, gradually shrink into the ellipsis at narrower widths?").
@MainActor @Suite(.designSettingsHeld, .serialized, .closesItsWindows) struct PaneToolbarNarrowPaneTests {
    private static let chatTools = [
        PaneTabRowTool(id: "inspector", symbol: "view.list.short", label: "Session Info"),
        PaneTabRowTool(id: "changes", symbol: "plusminus", label: "Changes"),
        PaneTabRowTool(id: "terminal", symbol: "terminal", label: "Terminal"),
        PaneTabRowTool(id: "browser", symbol: "globe", label: "Browser"),
        PaneTabRowTool(id: "chat-menu", symbol: "action.more.vertical", label: "Chat menu",
                       menu: [PaneTabRowMenuItem(id: "fork", label: "Fork"),
                              PaneTabRowMenuItem(id: "delete", label: "Delete")]),
    ]

    private func toolbar() -> PaneToolbarView {
        let view = PaneToolbarView(frame: NSRect(x: 0, y: 0, width: 400, height: 30))
        view.show(nativeItems: Self.chatTools)
        return view
    }

    /// The bar in a pane `width` wide beside tabs whose readable floor is `floor`, laid out as the pane lays it.
    private func shown(_ view: PaneToolbarView, pane width: CGFloat, floor: CGFloat) -> [String] {
        let cap = PaneToolbarView.cap(width: width, tabsFloor: floor, keep: view.unfoldableWidth)
        view.frame.size.width = view.tabRowWidth(fitting: cap)
        view.layoutSubtreeIfNeeded()
        return zip(Self.chatTools.map(\.id), view.nativeButtons).filter { !$0.1.isHidden }.map(\.0)
    }

    @Test func capLeavesTheTabsTheirFloorButKeepsTheMenu() {
        #expect(PaneToolbarView.cap(width: 400, tabsFloor: 0, keep: 30) == 200)
        #expect(PaneToolbarView.cap(width: 400, tabsFloor: 330, keep: 30) == 70)
        #expect(PaneToolbarView.cap(width: 400, tabsFloor: 390, keep: 30) == 30, "the \"...\" always stays")
        #expect(PaneToolbarView.cap(width: 40, tabsFloor: 390, keep: 30) == 20, "never past half the pane")
    }

    @Test func narrowingFoldsBrowserThenTerminalThenChangesThenSessionInfoNeverMore() {
        let view = toolbar(), floor: CGFloat = 300
        var order: [String] = [], last = Self.chatTools.map(\.id)
        for width in stride(from: CGFloat(700), through: 280, by: -1) {
            let ids = shown(view, pane: width, floor: floor)
            #expect(ids.contains("chat-menu"), "the \"...\" never folds (\(width) pt)")
            #expect(Set(ids).isSubset(of: Set(last)), "a narrower pane never brings a button back (\(width) pt)")
            order += last.filter { !ids.contains($0) }
            last = ids
        }
        #expect(order == ["browser", "terminal", "changes", "inspector"])
    }

    @Test func sameWidthSameRowAndWideningNeverFolds() {
        // The plan reads the pane's width and the tabs' count, never its own last answer: the same width gives the same
        // row whichever way the divider came, and a wider pane never folds more.
        let view = toolbar(), floor: CGFloat = 300
        var previous = shown(view, pane: 380, floor: floor)
        for width in stride(from: CGFloat(380), through: 520, by: 0.5) {
            let ids = shown(view, pane: width, floor: floor)
            #expect(ids.count >= previous.count, "widening to \(width) pt folded a button")
            #expect(shown(view, pane: width - 0.5, floor: floor) == shown(view, pane: width - 0.5, floor: floor))
            previous = ids
        }
        let down = shown(view, pane: 431, floor: floor)
        _ = shown(view, pane: 600, floor: floor)
        #expect(shown(view, pane: 431, floor: floor) == down)
    }

    @Test func aStripNotYetLaidOutStillKeepsItsTabsReadable() {
        // The ui-proof shot of PR 83014 showed every icon beside tabs cut to "Kunlun": the floor read a layout result
        // that a strip has only once it lays out in a window. It reads the model now.
        let tabs = ["a", "b", "c", "d"].map { TabItem(id: TabID($0), title: $0) }
        let strip = TabStripView(model: TabStripModel(tabs: tabs, selectedID: TabID("a")))
        #expect(TabRowReadableFloor.width(of: strip) >= CGFloat(TabRowReadableFloor.tabCount) * strip.metrics.maxTabWidth)
        let view = toolbar()
        view.strip = strip
        let narrow = view.paneWidth(in: 300, sharing: true)
        #expect(narrow <= view.unfoldableWidth + 0.5, "a 300 pt pane folds every tool but the \"...\" (\(narrow) pt)")
    }

    @Test func foldedToolsAreReportedInRowOrderForTheMenu() {
        let view = toolbar()
        let two = PaneToolbarView.trailingGap + 2 * Metrics.tabBarControlSide + PaneToolbarView.toolGap
        view.frame.size.width = two
        view.layoutSubtreeIfNeeded()
        #expect(view.foldedNativeToolIDs == ["changes", "terminal", "browser"])
        view.frame.size.width = 400
        view.layoutSubtreeIfNeeded()
        #expect(view.foldedNativeToolIDs.isEmpty)
    }

    @Test func ellipsisFallbackMenuListsFoldedToolsFirstWithGlyphsAndSeparator() throws {
        let view = toolbar()
        var invoked: [String] = []
        view.onNativeTool = { id, item in invoked.append(item.map { "\(id)/\($0)" } ?? id) }
        // Narrow to show only the ellipsis button so all 4 tools fold into "...".
        view.frame.size.width = view.unfoldableWidth
        view.layoutSubtreeIfNeeded()
        #expect(view.foldedNativeToolIDs == ["inspector", "changes", "terminal", "browser"])
        let chatMenu = try #require(Self.chatTools.last)
        let menu = try #require(view.menu(for: chatMenu))
        let titles = menu.items.map { $0.isSeparatorItem ? "---" : $0.title }
        #expect(titles == ["Session Info", "Changes", "Terminal", "Browser", "---", "Fork", "Delete"])
        for index in 0..<4 {
            #expect(menu.items[index].image != nil, "folded item \(titles[index]) keeps its glyph")
        }
        // Triggering a folded item runs its native tool callback cleanly.
        let terminalItem = menu.items[2]
        let target = try #require(terminalItem.target as? NSObject)
        let action = try #require(terminalItem.action)
        _ = target.perform(action, with: terminalItem)
        #expect(invoked == ["terminal"])
    }

    @Test func nonChatPanesKeepHalfPaneCapForPinnedButtonsAndClearStaleChatPopups() {
        let tabs = ["zsh", "server", "logs"].map { TabItem(id: TabID($0), title: $0) }
        let strip = TabStripView(model: TabStripModel(tabs: tabs, selectedID: TabID("zsh")))
        let view = PaneToolbarView(frame: NSRect(x: 0, y: 0, width: 400, height: 30))
        view.strip = strip
        let pins = [
            PaneToolbarItem(id: "splitRight", title: "Split Right", symbol: "rectangle.split.2x1", shortcut: nil),
            PaneToolbarItem(id: "splitDown", title: "Split Down", symbol: "rectangle.split.1x2", shortcut: nil),
        ]
        // Non-GUI-chat pane (Terminal / Browser / Editor) has no chat-menu in nativeItems: cap stays half the pane.
        view.show(pins, zoomed: false, reserving: 2, nativeItems: [])
        #expect(view.cap(in: 420) == 210, "non-chat pane with pinned buttons must not collapse at TabRowReadableFloor")
        #expect(view.paneWidth(in: 420, sharing: true) == view.tabRowWidth, "pinned buttons stay visible in a 420 pt terminal pane")
        #expect(view.foldedNativeToolIDs.isEmpty)

        // Switching from a GUI chat tab with an open page popup to a non-chat tab clears pagePopup cleanly.
        view.show([], nativeItems: Self.chatTools)
        view.pagePopup = (id: "chat-menu", hold: view.reveal.hold())
        view.show(pins, nativeItems: [])
        #expect(view.pagePopup == nil, "switching away from a chat clears any open page popup hold")
    }

    @Test func innerPaneHasZeroIdleChevronGapAndRevealsOnPlusHoverWhileRightmostKeepsDragRoom() {
        _ = NSApplication.shared
        let tabs = [TabItem(id: TabID("t1"), title: "First"), TabItem(id: TabID("t2"), title: "Second")]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 200),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        defer { window.closeAfterTest() }

        let strip = TabStripView(model: TabStripModel(tabs: tabs, selectedID: TabID("t1")))
        strip.showsNewTabMenuButton = true
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 200))
        strip.frame = NSRect(x: 0, y: 200 - TabStripView.preferredHeight, width: 600, height: TabStripView.preferredHeight)
        container.addSubview(strip)
        window.contentView = container

        // Inner pane: zero idle chevron space AND zero titlebarTrailingRoom.
        strip.touchesWindowTrailingEdge = false
        strip.layoutSubtreeIfNeeded()
        #expect(strip.titlebarTrailingRoom == 0, "inner pane reserves no trailing titlebar drag room")
        #expect(strip.newTabControlsWidth == strip.metrics.newTabButtonWidth, "no idle space reserved for hidden chevron")
        #expect(strip.newTabMenuButton.alphaValue == 0, "chevron hidden at rest")
        #expect(!strip.newTabMenuButton.inline, "uncrowded inner pane places hover chevron beside +")
        #expect(strip.newTabMenuButton.frame.minX == strip.newTabButton.frame.maxX)

        // Hovering + reveals the chevron beside +, and gliding onto ⌄ keeps it revealed without flicker.
        let plusMid = strip.newTabButton.convert(NSPoint(x: strip.newTabButton.bounds.midX, y: strip.newTabButton.bounds.midY), to: strip)
        let chooserMid = strip.newTabMenuButton.convert(NSPoint(x: strip.newTabMenuButton.bounds.midX, y: strip.newTabMenuButton.bounds.midY), to: strip)
        strip.updateHover(at: plusMid, moved: true)
        #expect(strip.newTabMenuButton.alphaValue == 1, "hovering + reveals ⌄")
        strip.updateHover(at: chooserMid, moved: true)
        #expect(strip.newTabMenuButton.alphaValue == 1, "gliding from + onto ⌄ keeps ⌄ revealed")
        strip.updateHover(at: NSPoint(x: 590, y: 15), moved: true)
        #expect(strip.newTabMenuButton.alphaValue == 0, "leaving + and ⌄ hides ⌄ again")

        // Crowded inner pane: uses trailing room right of + without crossing strip bounds or shifting +.
        strip.frame = NSRect(x: 0, y: 200 - TabStripView.preferredHeight, width: 320, height: TabStripView.preferredHeight)
        strip.layoutSubtreeIfNeeded()
        #expect(strip.newTabMenuButton.inline, "crowded inner pane uses compact chooser placement")
        #expect(strip.newTabMenuButton.frame.maxX <= strip.bounds.width + 0.5)

        // Rightmost pane: preserves draggable titlebarTrailingRoom AND still hides chevron with zero chevron gap until hover.
        strip.frame = NSRect(x: 0, y: 200 - TabStripView.preferredHeight, width: 320, height: TabStripView.preferredHeight)
        strip.touchesWindowTrailingEdge = true
        strip.layoutSubtreeIfNeeded()
        #expect(strip.titlebarTrailingRoom > 0, "rightmost pane preserves draggable titlebar area")
        #expect(strip.newTabControlsWidth == strip.metrics.newTabButtonWidth, "rightmost pane reserves zero extra chevron gap")
        #expect(!strip.newTabMenuButton.inline, "rightmost pane always has drag room beside + for the split chevron")
        #expect(strip.newTabMenuButton.frame.minX == strip.newTabButton.frame.maxX)
        #expect(strip.newTabMenuButton.alphaValue == 0, "rightmost chevron stays hidden until + is hovered")
    }

    /// Crowded inner pane across every density (including default `.compact`): hovering + reveals ⌄ in the trailing
    /// room right of + with 0.0 pt shift of the + glyph, >= 2 pt separation between + and ⌄, seamless split fill with
    /// zero double-paint, and flicker-free glide.
    @Test(arguments: DensityPreset.allCases)
    func crowdedInnerPaneHoverRevealsChevronWithoutShiftingPlus(_ preset: DensityPreset) {
        _ = NSApplication.shared
        let design = DesignSettings.shared
        let savedDensity = design.densityTokens
        design.densityTokens = preset.tokens
        defer { design.densityTokens = savedDensity }
        let tabs = (1...6).map { TabItem(id: TabID("t\($0)"), title: "Long Tab Title \($0)") }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        defer { window.closeAfterTest() }

        let strip = TabStripView(model: TabStripModel(tabs: tabs, selectedID: TabID("t1")))
        strip.showsNewTabMenuButton = true
        strip.touchesWindowTrailingEdge = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        strip.frame = NSRect(x: 0, y: 200 - TabStripView.preferredHeight, width: 320, height: TabStripView.preferredHeight)
        container.addSubview(strip)
        window.contentView = container
        strip.layoutSubtreeIfNeeded()

        let scale = window.backingScaleFactor
        let plusFrame = strip.newTabButton.frame
        let chooserFrame = strip.newTabMenuButton.frame
        #expect(strip.newTabMenuButton.inline, "crowded inner pane enters compact hover chooser placement")
        #expect(chooserFrame.maxX <= strip.bounds.width + 0.5, "⌄ never crosses into PaneToolbarView")
        #expect(chooserFrame.maxX > plusFrame.maxX, "⌄ uses the available trailing endGap space right of +")

        // Rest geometry of +.
        let restGeom = PlusButtonLook.geometry(in: strip.newTabButton.bounds, segment: strip.newTabButton.look.segment,
                                               hoverStyle: strip.newTabButton.hoverStyle, showsChevron: strip.newTabButton.showsChevron,
                                               roundsAsTabBarControl: strip.newTabButton.look.roundsAsTabBarControl,
                                               trailingFillInset: strip.newTabButton.trailingFillInset, scale: scale)
        let restGlyphX = plusFrame.minX + restGeom.glyphCenter.x - strip.newTabButton.glyphLean
        #expect(strip.newTabButton.glyphLean == 0, "+ has zero lean at rest")
        if preset == .compact {
            MathProofEmitter.renderView(strip, name: "plus-button-rest-compact",
                                        source: "PaneToolbarNarrowPaneTests.crowdedInnerPaneHoverRevealsChevronWithoutShiftingPlus")
        }

        // Hovering + reveals ⌄ with 0.0 pt shift of +.
        let plusCenter = strip.newTabButton.convert(NSPoint(x: strip.newTabButton.bounds.midX, y: strip.newTabButton.bounds.midY), to: strip)
        strip.updateHover(at: plusCenter, moved: true)
        strip.layoutSubtreeIfNeeded()
        #expect(strip.newTabMenuButton.alphaValue == 1, "hovering + reveals ⌄")
        #expect(strip.newTabButton.isHovered)
        #expect(!strip.newTabMenuButton.stripHovered)
        #expect(strip.newTabButton.glyphLean == 0, "hovering + on crowded inner pane must not shift + left")

        let hoverGeom = PlusButtonLook.geometry(in: strip.newTabButton.bounds, segment: strip.newTabButton.look.segment,
                                                hoverStyle: strip.newTabButton.hoverStyle, showsChevron: strip.newTabButton.showsChevron,
                                                roundsAsTabBarControl: strip.newTabButton.look.roundsAsTabBarControl,
                                                trailingFillInset: strip.newTabButton.trailingFillInset, scale: scale)
        let hoverGlyphX = plusFrame.minX + hoverGeom.glyphCenter.x - strip.newTabButton.glyphLean
        let hoverShiftPt = abs(hoverGlyphX - restGlyphX)
        #expect(hoverShiftPt == 0, "+ glyph center X shifts 0.0 pt on hover")

        // Positive glyph separation between + right edge and ⌄ left edge.
        let plusGlyphRight = hoverGlyphX + Metrics.addGlyphExtent / 2
        let chooserGlyphLeft = chooserFrame.midX - PlusButtonLook.chevronHalfWidth
        let glyphSeparationPt = chooserGlyphLeft - plusGlyphRight
        #expect(glyphSeparationPt >= 2, "clean separation between + (\(plusGlyphRight)) and ⌄ (\(chooserGlyphLeft))")

        if MathProofEmitter.isEnabled {
            let tag = String(describing: preset)
            let src = "PaneToolbarNarrowPaneTests.crowdedInnerPaneHoverRevealsChevronWithoutShiftingPlus(\(tag))"
            MathProofEmitter.record("plus_button_hover_shift_\(tag)", op: .lte, actual: hoverShiftPt, expected: 0.0, unit: "pt", source: src)
            MathProofEmitter.record("plus_button_glyph_lean_\(tag)", op: .eq, actual: strip.newTabButton.glyphLean, expected: 0.0, unit: "pt", source: src)
            MathProofEmitter.record("plus_chevron_separation_\(tag)", op: .gte, actual: glyphSeparationPt, expected: 2.0, unit: "pt", source: src)
            MathProofEmitter.record("chooser_strip_overflow_\(tag)", op: .lte, actual: max(0, chooserFrame.maxX - strip.bounds.width), expected: 0.5, unit: "pt", source: src)
            if preset == .compact {
                MathProofEmitter.renderView(strip, name: "plus-button-hover-compact", source: src)
            }
        }

        // Seamless split fill with zero double-paint overlap in `.split` mode.
        if strip.trailingButtons == .split {
            #expect(strip.newTabButton.splitSegment)
            #expect(!strip.newTabMenuButton.fillLayer.isHidden, "compact .split chooser paints its trailing half fill")
            let plusFillMaxX = plusFrame.minX + strip.newTabButton.look.fillLayer.frame.maxX
            #expect(abs(plusFillMaxX - chooserFrame.minX) <= 0.5, "+ fill maxX (\(plusFillMaxX)) meets ⌄ minX (\(chooserFrame.minX)) seamlessly")
        }

        // Gliding from + onto ⌄ (including the overlapping strip) and back keeps ⌄ revealed with zero flicker.
        let chooserCenter = strip.newTabMenuButton.convert(NSPoint(x: strip.newTabMenuButton.bounds.midX, y: strip.newTabMenuButton.bounds.midY), to: strip)
        strip.updateHover(at: chooserCenter, moved: true)
        #expect(strip.newTabMenuButton.alphaValue == 1, "gliding onto ⌄ keeps ⌄ revealed")
        #expect(strip.newTabMenuButton.stripHovered)
        #expect(!strip.newTabButton.isHovered, "hover moves exclusively to ⌄ on overlap")

        strip.updateHover(at: plusCenter, moved: true)
        #expect(strip.newTabMenuButton.alphaValue == 1, "gliding back onto + keeps ⌄ revealed")
        #expect(strip.newTabButton.isHovered)
        #expect(!strip.newTabMenuButton.stripHovered)

        // Leaving both hides ⌄ again and keeps + at 0.0 pt shift.
        strip.updateHover(at: NSPoint(x: 4, y: 15), moved: true)
        #expect(strip.newTabMenuButton.alphaValue == 0, "leaving + and ⌄ hides ⌄ again")
        #expect(strip.newTabButton.glyphLean == 0)
    }
}
