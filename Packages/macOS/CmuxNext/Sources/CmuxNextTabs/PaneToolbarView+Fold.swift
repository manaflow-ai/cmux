import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// A narrow pane's tab row beside a chat (Leo 2026-12-14, 2026-12-18 Option #1): discrete visibility breakpoints with
/// hysteresis and fast transitions so buttons settle either at 100% full size or 100% folded into the chat's "..."
/// (never left half-sized or half-faded at rest).
extension PaneToolbarView {
    typealias FoldPlan = PaneToolbarFoldPlan

    /// Hysteresis band (in points) required to unfold a folded button on expand.
    static let foldHysteresis = PaneToolbarFoldPlanner.hysteresis

    /// A chat tool's place in the fold, by its wire id (header/nativeRowTools.ts): lower folds first, nil never.
    /// Browser, then Terminal, then Changes, then Needs You / PR chips, then Session Info / Summary; never the chat's
    /// "...". Pinned pane buttons fold last of all (#77345).
    static func foldRank(nativeID id: String) -> Int? {
        switch id {
        case "chat-menu": nil
        case "needsYou", "pullRequest": 1
        case "inspector", "summary": 2
        default: 0
        }
    }

    static let pinnedFoldRank = 3

    /// Every foldable button's index in ``buttons`` + ``nativeButtons``, the first to fold first: by rank, then the
    /// trailing one first within a rank. The + menu's creation buttons fold before anything (they stay in its menu).
    var foldOrder: [Int] {
        var ranked: [(rank: Int, index: Int)] = []
        for (index, item) in items.enumerated() {
            ranked.append((item.alwaysVisible ? -1 : Self.pinnedFoldRank, index))
        }
        for (offset, item) in nativeItems.enumerated() {
            guard let rank = Self.foldRank(nativeID: item.id) else { continue }
            ranked.append((rank, items.count + offset))
        }
        return ranked.sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.index > $1.index }.map(\.index)
    }

    /// Stable identity keys matching ``buttons`` + ``nativeButtons`` for fold transition tracking.
    var foldButtonKeys: [String] {
        items.map { "pin:\($0.id)" } + nativeItems.map { "native:\($0.id)" }
    }

    /// The discrete fold plan for buttons that must fit `room` points (the bar's width less its trailing gap).
    func foldPlan(room: CGFloat, previouslyFolded: Int = 0, hysteresis: CGFloat = 0) -> FoldPlan {
        Self.foldPlan(widths: (buttons + nativeButtons).map(\.preferredWidth), order: foldOrder, gap: Self.toolGap,
                      fixed: zoomed ? Metrics.tabBarControlSide + Self.toolGap : 0, room: room,
                      previouslyFolded: previouslyFolded, hysteresis: hysteresis)
    }

    /// Pure discrete breakpoint plan (delegating to ``PaneToolbarFoldPlanner``).
    static func foldPlan(
        widths: [CGFloat],
        order: [Int],
        gap: CGFloat,
        fixed: CGFloat,
        room: CGFloat,
        previouslyFolded: Int = 0,
        hysteresis: CGFloat = 0
    ) -> FoldPlan {
        PaneToolbarFoldPlanner.plan(widths: widths, order: order, gap: gap, fixed: fixed, room: room,
                                    previouslyFolded: previouslyFolded, hysteresis: hysteresis)
    }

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

    /// The page's tools a narrow bar folded into the chat's "...", in the row's order: every hidden button.
    public var foldedNativeToolIDs: [String] {
        layoutSubtreeIfNeeded()
        return zip(nativeItems, nativeButtons).compactMap { item, button in
            button.isHidden ? item.id : nil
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
