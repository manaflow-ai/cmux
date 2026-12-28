public import CoreGraphics

/// The tab row's trailing slot of one pane: the room its toolbar and a chat's tools take at the row's right end, the
/// same whichever of its tabs is selected (Leo 2026-11-07, Trace-ID ask-11b77f340e: "when you navigate between different
/// tabs inside of a pane, and it's like a tight space ... There's a bit of a hop, skip, and a jump. ... the top right
/// button area is somehow, like, shifting its layout"). Each tab's own need is kept from the last time it was selected
/// (its toolbar, and its chat's tools while they fit the row), and the strip gives up the most any tab of the pane needs:
/// a selection, an open or a close then moves neither the tabs nor the toolbar's slot, and a chat's tools land in the
/// slot that was already there. A tab never selected in this pane adds its need the first time it is.
public struct PaneTrailingSlots {
    public init() {}

    /// One tab's need: its toolbar beside it alone, as it fits the pane (`intrinsic`, ``PaneToolbarView/fittedWidth(cap:)``:
    /// never the room of buttons that fold), its toolbar beside its page's tools in the row
    /// (`shared`, nil: the page shares no row), and those tools' need (`tools`), what decides whether they fit. Never
    /// the row's accessories (header/tabRow.ts TAB_ROW_ACCESSORY): they take only the room the tabs leave free
    /// (``TabRowAccessoryFit``), so an accessory kept for a tab not selected left an empty gap the tabs were squeezed
    /// and scrolled beside (#53314).
    public struct Need: Equatable {
        public var intrinsic: CGFloat
        public var shared: CGFloat?
        public var tools: CGFloat?

        public init(intrinsic: CGFloat, shared: CGFloat? = nil, tools: CGFloat? = nil) {
            self.intrinsic = intrinsic
            self.shared = shared
            self.tools = tools
        }

        /// Points the tab takes at the trailing end of a row `width` wide, as `PaneContentView.layout()` lays it:
        /// its toolbar and, while they fit the half of the room the strip gives up, its page's tools.
        public func width(in width: CGFloat) -> CGFloat {
            let half = max(0, width / 2)
            if let shared, let tools, tools > 0 {
                let bar = min(shared, half), room = max(0, width - bar)
                if tools <= room / 2 { return bar + tools }
            }
            return min(intrinsic, half)
        }
    }

    private(set) var needs: [TabID: Need] = [:]
    private var lastPrunedTabs: [TabItem] = []

    /// The selected tab's need now; tabs the pane no longer holds (`live`: its tabs) are dropped.
    public mutating func record(_ need: Need, for id: TabID, live: [TabItem]) {
        let added = needs[id] == nil
        if needs[id] != need { needs[id] = need }
        // O(1) buffer-identity fast path: a tab switch does not mutate `model.tabs`, so skip O(N) Set allocation.
        guard needs.count > 1 else { return }
        if !added, Self.sameBuffer(lastPrunedTabs, live) { return }
        lastPrunedTabs = live
        let ids = Set(live.map(\.id))
        if needs.keys.contains(where: { !ids.contains($0) }) { needs = needs.filter { ids.contains($0.key) } }
    }

    private static func sameBuffer(_ a: [TabItem], _ b: [TabItem]) -> Bool {
        guard a.count == b.count else { return false }
        return a.withUnsafeBufferPointer { ap in b.withUnsafeBufferPointer { bp in ap.baseAddress == bp.baseAddress } }
    }

    /// The most any other tab of the pane takes in a row `width` wide; 0 with none (the selected tab's own is laid
    /// out from the toolbar as it is now, which follows a fold or an interface size at once).
    public func reserve(in width: CGFloat, besides selected: TabID?) -> CGFloat {
        needs.reduce(0) { $1.key == selected ? $0 : max($0, $1.value.width(in: width)) }
    }

    /// The toolbar beside a chat of this pane, from the last time one was selected; nil before then.
    public var parkedChatToolbar: CGFloat? { needs.values.lazy.compactMap { $0.tools == nil ? nil : $0.shared }.max() }
}

/// How a pane's tab row shares its leftover room with a page's row accessories (none today, header/tabRow.ts
/// TAB_ROW_ACCESSORY), #53314: "its many tabs crammed into 1/3 of the space ... one tab is crammed and need to scroll".
/// The strip always gives up its trailing slot (the toolbar and the page's tools, ``PaneTrailingSlots``), and the tabs
/// come next: an accessory takes only what is left once every tab has its full width, so the tabs fill the row up to the
/// tools, shrink only when it is full, and scroll only past that. Before, the summary took up to half of the row and
/// the tabs shrank and scrolled beside it (or beside its empty room, kept for a chat not selected).
public struct TabRowAccessoryFit {
    public init() {}
    /// In a row `width` wide whose trailing slot is `base`, with tabs that need `tabs` to keep their full width
    /// (``TabStripView/naturalWidth``) and accessories that take `accessory`: the slot the strip gives up, and `room`,
    /// the most the accessories may take (offered to the page, ``PaneTabRowSharing/setTabRowAccessoryRoom(_:)``).
    public static func fit(base: CGFloat, accessory: CGFloat, width: CGFloat, tabs: CGFloat) -> (slot: CGFloat, room: CGFloat) {
        let room = max(0, width - base - tabs)
        return (base + min(max(0, accessory), room), room)
    }
}

/// Whether a pane's strip keeps room for another tab's trailing need (``PaneTrailingSlots``): only while its tabs still have
/// their full width beside it. A crowded row gives the room back to the tabs (Lawrence and Leo 2026-11-28: blank space past the +
/// beside tabs that faded and scrolled).
public struct TabRowSlotFit {
    public init() {}
    /// `kept`: the slot with other tabs' needs; `own`: the selected tab's own need; `tabs`: the tabs' full width.
    public static func base(kept: CGFloat, own: CGFloat, width: CGFloat, tabs: CGFloat) -> CGFloat {
        kept > own && tabs > width - kept ? own : kept
    }

    /// The toolbar's width beside a strip that gives up `slot`: `tools` (with the room it keeps for pins another tab
    /// shows) while the slot holds it and the page's tools (`rowNeed`), else `shown`, only the buttons it shows. Crowded
    /// tabs run up to the visible buttons, as in Chromium, and the bar's empty leading room never covers the + button.
    public static func toolbar(slot: CGFloat, tools: CGFloat, shown: CGFloat, rowNeed: CGFloat) -> CGFloat {
        slot < tools + rowNeed ? min(tools, shown.rounded(.up)) : tools // whole points: a fractional gap must not hide a button
    }

    /// The toolbar's frame at the trailing end of a pane `width` wide, beside the strip (see ``toolbar(slot:tools:shown:rowNeed:)``).
    public static func toolbarFrame(width: CGFloat, minY: CGFloat, height: CGFloat, slot: CGFloat, tools: CGFloat, shown: CGFloat, rowNeed: CGFloat) -> CGRect {
        let bar = toolbar(slot: slot, tools: tools, shown: shown, rowNeed: rowNeed)
        return CGRect(x: width - bar, y: minY, width: bar, height: height)
    }
}
