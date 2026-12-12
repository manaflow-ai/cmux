import CmuxNextDesign
import CoreGraphics

/// The sidebar document's blocks above the list's first row (Home's `sec_top`, the pins under it) and where that row
/// started, as Rust `sidebar_rules::Lead` has them. A relaunch draws the saved rows before the document is back; its
/// blocks then arrived above the first row and pushed every row down by their height (the relaunch bench:
/// `insert block("sec_top")`, then each workspace row 32 pt lower, in every window). The layout cache keeps the lead,
/// and the first layout already draws the blocks' rows at their places, so the document's blocks take them and no row
/// moves (Leo, 2026-12-09: "there's also a decent amount of layout shift on the sidebar when it comes back"). Rust
/// decides what is captured and when it is held (`lead_capture`, `lead_shown`); Swift only draws it.
public nonisolated struct SidebarLaunchLead: Codable, Hashable, Sendable {
    public struct Block: Codable, Hashable, Sendable {
        public var id: String
        public var y: Double
        public var height: Double
    }

    public var blocks: [Block]
    public var rows_start: Double

    init(blocks: [Block], rowsStart: Double) { (self.blocks, self.rows_start) = (blocks, rowsStart) }

    init(_ cached: LayoutCacheSidebarLead) {
        self.init(blocks: cached.blocks.map { Block(id: $0.id, y: $0.y, height: $0.height) }, rowsStart: cached.rowsStart)
    }

    var cached: LayoutCacheSidebarLead {
        LayoutCacheSidebarLead(blocks: blocks.map { .init(id: $0.id, y: $0.y, height: $0.height) }, rowsStart: rows_start)
    }

    /// The drawn list's lead for the layout cache (Rust `lead_capture`): its block rows above its first other row; nil
    /// when it starts with a row.
    static func capture(_ rows: [SidebarRow]) -> LayoutCacheSidebarLead? {
        let top = rows.prefix(16).map { row -> RustSidebarRules.LeadRow in
            let (kind, id): (String, String) = if case let .block(id) = row.key { ("block", id) } else { ("row", "") }
            return RustSidebarRules.LeadRow(kind: kind, id: id, y: Double(row.y), height: Double(row.height))
        }
        guard top.first?.kind == "block" else { return nil }
        var request = RustSidebarRules.Request("lead_capture")
        request.rows = Array(top)
        return RustSidebarClient.call("sidebar_rules", request, as: RustSidebarRules.LeadReply.self)?.lead?.cached
    }

    /// Puts `lead`'s block rows in `rows` (a layout's first rows) and answers where the sections' rows start; nil
    /// (the layout's own top padding) without a lead or while filtering.
    static func place(_ lead: Self?, filtering: Bool, rows: inout [SidebarRow]) -> CGFloat? {
        guard let lead, !lead.blocks.isEmpty, !filtering else { return nil }
        for block in lead.blocks {
            rows.append(SidebarRow(
                key: .block(block.id), y: CGFloat(block.y), height: CGFloat(block.height), section: .custom(block.id),
                group: nil, siblingIndex: 0, parentIndex: nil, isLastInGroup: false,
                isCollapsed: false, childCount: 0, groupColor: nil
            ))
        }
        return CGFloat(lead.rows_start)
    }
}

extension SidebarListLaunch {
    /// The saved offset (SidebarListView/applyRestoredScroll()) and the saved lead.
    mutating func restore(scrollY: Double, lead: LayoutCacheSidebarLead?) {
        if scrollY > 0 { restoredScrollY = CGFloat(scrollY) }
        self.lead = lead.map(SidebarLaunchLead.init)
        leadRestored = lead != nil
    }

    /// Sets the blocks' heights in `o`, and the held lead while Rust says this layout draws it (`lead_shown`): until
    /// the document's blocks are in the list. A spent lead is forgotten: one Rust call a layout until then, none after.
    @MainActor mutating func setBlocks(_ o: inout SidebarLayoutOptions, heights: [String: CGFloat], model: SidebarModel, hasBlocks: Bool) {
        o.blockHeights = heights
        guard let held = lead else { return }
        var request = RustSidebarRules.Request("lead_shown")
        (request.lead, request.awaits_document, request.has_document, request.has_blocks) =
            (held, model.awaitsDocument, model.docDrag != nil, hasBlocks)
        let verdict = RustSidebarClient.call("sidebar_rules", request, as: RustSidebarRules.LeadReply.self)
        if verdict?.spent != false { lead = nil }
        o.lead = verdict?.shown
        if o.lead != nil { leadHeldLayouts += 1 }
    }
}
