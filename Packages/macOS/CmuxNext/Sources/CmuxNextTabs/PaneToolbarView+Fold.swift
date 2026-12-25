import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// A narrow pane's tab row beside a chat (Leo 2026-12-14: "what if we had the terminal/browser icon, maybe even session
/// info, gradually shrink into the ellipsis at narrower widths?"): the room the bar takes, and the tools it folded into
/// the chat's "...", which lead that menu.
extension PaneToolbarView {
    /// The most the bar takes beside a chat's own tools in a pane `width` wide (``cap(width:tabsFloor:keep:)``), beside
    /// its strip's tabs at their readable floor (``TabStripView/readableFloor``; none while the strip hides). A pane of
    /// pinned buttons alone keeps half the pane (``fittedWidth(cap:)``).
    /// Only a chat row with its "..." menu folds buttons before tabs shrink; non-chat panes (terminal, browser,
    /// editor, settings) have no ellipsis to fold pinned buttons into and keep their half-pane cap.
    func cap(in width: CGFloat) -> CGFloat {
        guard nativeItems.contains(where: { $0.id == "chat-menu" }) else { return max(0, width / 2) }
        let tabs = strip.map { $0.isHidden ? 0 : TabRowReadableFloor.width(of: $0) } ?? 0
        return Self.cap(width: width, tabsFloor: tabs, keep: unfoldableWidth)
    }

    /// Half the pane at most, and no more than the tabs leave at their readable floor, so the trailing buttons fold
    /// into the chat's "..." (``foldOrder``: Browser, then Terminal, then Session Info) before a tab's title is cut;
    /// never less than `keep`, what never folds (the "..." itself), while half the pane holds it.
    static func cap(width: CGFloat, tabsFloor: CGFloat, keep: CGFloat) -> CGFloat {
        let half = max(0, width / 2)
        return max(min(keep, half), min(half, width - tabsFloor))
    }

    /// The buttons that never fold (the chat's "...", Exit Zoom) with their gaps and the trailing gap; 0 with none.
    var unfoldableWidth: CGFloat {
        let all = buttons + nativeButtons, foldable = Set(foldOrder)
        let kept = all.indices.filter { !foldable.contains($0) }
        let count = kept.count + (zoomed ? 1 : 0)
        guard count > 0 else { return 0 }
        return kept.reduce(CGFloat.zero) { $0 + all[$1].preferredWidth } + (zoomed ? Metrics.tabBarControlSide : 0)
            + CGFloat(count - 1) * Self.toolGap + Self.trailingGap
    }

    /// The page's tools a narrow bar folded into the chat's "...", in the row's order: every hidden button, and the
    /// one at the fold's edge once less than half of it shows (``FoldPlan/shrinking``), so a sliver is never the only
    /// way to it.
    public var foldedNativeToolIDs: [String] {
        layoutSubtreeIfNeeded()
        let edge = shrinkLeft.flatMap { $0.left < 0.5 ? $0.index - buttons.count : nil }
        return zip(nativeItems, nativeButtons).enumerated().compactMap { offset, pair in
            pair.1.isHidden || offset == edge ? pair.0.id : nil
        }
    }

    /// The page's tools folded into the chat's "...", in the row's order (``foldedNativeToolIDs``).
    func foldedNativeTools() -> [PaneTabRowTool] {
        let folded = Set(foldedNativeToolIDs)
        return nativeItems.filter { folded.contains($0.id) }
    }

    /// A folded tool's row glyph: the button's own (the cmux pack's globe and >_ before an SF Symbol of the same name).
    static func menuGlyph(_ symbol: String) -> NSImage? {
        let icon = IconName(symbol)
        return IconPack.bundled.drawing(for: icon) != nil ? NSImage.icon(icon, size: Metrics.smallIconSize)
            : NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }
}
