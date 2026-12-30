import AppKit
import CmuxNextDesign
import CmuxNextDesignTestSupport
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// Leo (2026-12-27): toggling the `±` (`changes`) diff button across tab switches or mid-chat
/// must NEVER shift `[≡]` (`inspector`), `[+]`, the tab strip width, or any horizontal tab cell.
@MainActor @Suite(.designSettingsHeld, .serialized, .closesItsWindows)
struct PaneToolbarChangesSlotNoShiftTests {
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

    @Test func togglingDiffKeepsButtonFramesAndToolbarWidthIdentical() {
        let bar = PaneToolbarView(frame: NSRect(x: 0, y: 0, width: 240, height: 32))
        bar.show(nativeItems: Self.toolsWithDiff)
        bar.layoutSubtreeIfNeeded()
        let widthWithDiff = bar.tabRowWidth
        let intrinsicWithDiff = bar.intrinsicContentSize.width
        let framesWithDiff = Dictionary(uniqueKeysWithValues: zip(Self.toolsWithDiff.map(\.id), bar.nativeButtons.map(\.frame)))

        bar.show(nativeItems: Self.toolsWithoutDiff)
        bar.layoutSubtreeIfNeeded()
        let widthWithoutDiff = bar.tabRowWidth
        let intrinsicWithoutDiff = bar.intrinsicContentSize.width
        let framesWithoutDiff = Dictionary(uniqueKeysWithValues: zip(Self.toolsWithoutDiff.map(\.id), bar.nativeButtons.map(\.frame)))

        #expect(abs(widthWithDiff - widthWithoutDiff) < 0.01, "tabRowWidth shifted when diff disappeared: \(widthWithDiff) -> \(widthWithoutDiff)")
        #expect(abs(intrinsicWithDiff - intrinsicWithoutDiff) < 0.01, "intrinsicContentSize shifted when diff disappeared: \(intrinsicWithDiff) -> \(intrinsicWithoutDiff)")
        for id in ["inspector", "terminal", "browser", "chat-menu"] {
            let a = framesWithDiff[id]
            let b = framesWithoutDiff[id]
            #expect(a == b, "button \(id) shifted when diff toggled: \(String(describing: a)) -> \(String(describing: b))")
        }
    }

    @Test func togglingDiffInCrowdedPaneNeverShiftsTabStripOrHorizontalTabs() {
        // 6 tabs in a 680 pt pane: crowded enough that TabRowSlotFit would previously shrink the toolbar
        // by ~28 pt and expand/shift every tab cell + the `+` button whenever `±` disappeared.
        let items = (0..<6).map { TabItem(id: TabID("t\($0)"), title: "Long Session Tab \($0)") }
        let model = TabStripModel(tabs: items, selectedID: items[0].id)
        let strip = TabStripView(model: model)
        let bar = PaneToolbarView()
        bar.strip = strip

        let paneWidth: CGFloat = 680
        let stripHeight: CGFloat = 34
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: paneWidth, height: 60), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: paneWidth, height: stripHeight))
        container.addSubview(strip)
        container.addSubview(bar)
        window.contentView = container

        func layOutRow() -> (stripWidth: CGFloat, barWidth: CGFloat, plusFrame: NSRect, tabFrames: [TabID: CGRect]) {
            let shownTools = bar.paneWidth(in: paneWidth, sharing: true)
            let tools = bar.paneWidth(in: paneWidth, sharing: false)
            let kept = bar.stripSlot(tools, in: paneWidth, of: model, recording: true, sharer: nil)
            let slot = TabRowSlotFit.base(kept: kept, own: shownTools, width: paneWidth, tabs: strip.naturalWidth)
            strip.frame = NSRect(x: 0, y: 0, width: paneWidth - slot, height: stripHeight)
            bar.frame = TabRowSlotFit.toolbarFrame(width: paneWidth, minY: 0, height: stripHeight, slot: slot, tools: tools, shown: shownTools, rowNeed: 0)
            strip.layoutSubtreeIfNeeded()
            strip.syncFromModel()
            bar.layoutSubtreeIfNeeded()
            let tabFrames = Dictionary(uniqueKeysWithValues: items.compactMap { item in strip.cells[item.id].map { (item.id, $0.frame) } })
            return (strip.frame.width, bar.frame.width, strip.newTabButton.frame, tabFrames)
        }

        // Tab 0 has diff (`±` shown).
        bar.show(nativeItems: Self.toolsWithDiff)
        let withDiff = layOutRow()

        // Switch to Tab 1 without diff (`±` absent).
        model.selectedID = items[1].id
        bar.show(nativeItems: Self.toolsWithoutDiff)
        let withoutDiff = layOutRow()

        // Switch back to Tab 0 with diff (`±` reappears).
        model.selectedID = items[0].id
        bar.show(nativeItems: Self.toolsWithDiff)
        let backWithDiff = layOutRow()

        #expect(abs(withDiff.stripWidth - withoutDiff.stripWidth) < 0.01, "strip width shifted: \(withDiff.stripWidth) -> \(withoutDiff.stripWidth)")
        #expect(abs(withDiff.barWidth - withoutDiff.barWidth) < 0.01, "toolbar width shifted: \(withDiff.barWidth) -> \(withoutDiff.barWidth)")
        #expect(withDiff.plusFrame == withoutDiff.plusFrame, "`+` button shifted: \(withDiff.plusFrame) -> \(withoutDiff.plusFrame)")
        #expect(withDiff.tabFrames == withoutDiff.tabFrames, "horizontal tabs moved or resized when diff toggled")
        #expect(withDiff.tabFrames == backWithDiff.tabFrames)
    }

    @Test func narrowPaneFoldsReservedDiffSlotBeforeInspectorAndNeverListsPhantomOverflowItem() {
        let twoSlots = PaneToolbarView.trailingGap + 2 * PaneToolbarHeaderGlyph.side + PaneToolbarView.toolGap
        let bar = PaneToolbarView(frame: NSRect(x: 0, y: 0, width: twoSlots, height: 32))
        bar.show(nativeItems: Self.toolsWithoutDiff)
        bar.layoutSubtreeIfNeeded()

        let visibleIDs = zip(Self.toolsWithoutDiff.map(\.id), bar.nativeButtons).filter { !$0.1.isHidden }.map(\.0)
        #expect(visibleIDs == ["inspector", "chat-menu"], "reserved diff slot must fold before inspector: got \(visibleIDs)")
        #expect(!bar.foldedNativeToolIDs.contains("changes"), "reserved diff slot must never appear in foldedNativeToolIDs")
        #expect(bar.foldedNativeToolIDs == ["terminal", "browser"])
    }
}
