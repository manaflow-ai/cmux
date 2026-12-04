import Foundation

/// The section layout reducer: `(document, op) -> document or reject`,
/// checking invariants L1-L6 (plans/cmux-next/sidebar-sections.md 4). It is
/// the store's own reducer (Rust `cmux_layout_reducer::sidebar_layout`, op
/// `sidebar_layout_reduce` of the layout reducer FFI), so the edit a client
/// overlays on its confirmed mirror is the one the store will commit
/// (cx-qvj1: the Swift copy had drifted).
public nonisolated enum SidebarLayoutReducer {
    /// The new document, or the reject. A change bumps `revision` by one;
    /// a no-op returns the document unchanged. When the FFI cannot answer
    /// (it never should), the document comes back unchanged: the store
    /// still checks the op.
    public static func reduce(_ document: SidebarLayoutDocument, _ op: SidebarLayoutOp) -> Result<SidebarLayoutDocument, SidebarLayoutReject> {
        // The document as the app encodes it (`revision` a number), never the
        // daemon's `sidebar_layout.get` JSON, whose `revision` is a string.
        let reply = RustSidebarClient.call("sidebar_layout_reduce", RustLayoutRequest(document: document, op: op), as: RustLayoutReply.self)
        if let next = reply?.document { return .success(next) }
        if let reason = reply?.reject, let reject = SidebarLayoutReject(rawValue: reason) { return .failure(reject) }
        return .success(document)
    }

    /// One answer of the layout planner (Rust `cmux_layout_reducer::sidebar_layout_plan`,
    /// op `sidebar_layout_plan`): an op, ops or an index; all nil when the FFI cannot answer.
    static func plan(_ plan: Plan) -> PlanReply {
        RustSidebarClient.call("sidebar_layout_plan", plan, as: PlanReply.self) ?? PlanReply(op: nil, ops: nil, index: nil)
    }

    /// A planner request, tagged by `plan` (the Rust `Request`).
    enum Plan: Encodable {
        case add(SidebarLayoutDocument, LayoutItemRef, SidebarRegion, SectionLook, showsLabel: Bool,
                 newItem: LayoutItemID, newSection: LayoutSectionID)
        case remove(SidebarLayoutDocument, LayoutItemRef)
        case storedIndex(stored: SidebarLayoutDocument, projected: SidebarLayoutDocument, LayoutSectionID, Int, excluding: LayoutItemID?)
        case translateHiddenIndex(SidebarLayoutOp, projected: SidebarLayoutDocument, stored: SidebarLayoutDocument)
        case regionMove(SidebarRegionDragSubject, shown: [LayoutSection], SidebarLayoutDocument)
        case appSectionMove(LayoutSectionID, SidebarRegion, before: LayoutSectionID?, shown: [LayoutSection], SidebarLayoutDocument)
        case migrate(SidebarLayoutDocument)

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: Key.self)
            func put(_ value: some Encodable, _ key: String) throws { try c.encode(value, forKey: Key(key)) }
            switch self {
            case let .add(document, ref, region, look, showsLabel, newItem, newSection):
                try put("add", "plan"); try put(document, "document"); try put(ref, "ref"); try put(region, "region")
                try put(look, "look"); try put(showsLabel, "shows_label"); try put(newItem, "new_item"); try put(newSection, "new_section")
            case let .remove(document, ref):
                try put("remove", "plan"); try put(document, "document"); try put(ref, "ref")
            case let .storedIndex(stored, projected, section, index, excluding):
                try put("stored_index", "plan"); try put(stored, "stored"); try put(projected, "projected")
                try put(section, "section"); try put(index, "index"); try c.encodeIfPresent(excluding, forKey: Key("excluding"))
            case let .translateHiddenIndex(op, projected, stored):
                try put("translate_hidden_index", "plan"); try put(op, "op"); try put(projected, "projected"); try put(stored, "stored")
            case let .regionMove(subject, shown, document):
                try put("region_move", "plan"); try put(shown, "shown"); try put(document, "document")
                var s = c.nestedContainer(keyedBy: Key.self, forKey: Key("subject"))
                switch subject {
                case let .item(id): try s.encode(id, forKey: Key("item"))
                case let .section(id): try s.encode(id, forKey: Key("section"))
                }
            case let .appSectionMove(id, region, before, shown, document):
                try put("app_section_move", "plan"); try put(id, "id"); try put(region, "region")
                try c.encodeIfPresent(before, forKey: Key("before")); try put(shown, "shown"); try put(document, "document")
            case let .migrate(document):
                try put("migrate", "plan"); try put(document, "document")
            }
        }

        private struct Key: CodingKey {
            let stringValue: String
            init(_ stringValue: String) { self.stringValue = stringValue }
            init?(stringValue: String) { self.init(stringValue) }
            var intValue: Int? { nil }
            init?(intValue: Int) { nil }
        }
    }

    /// `{"op": ...}` (absent: nothing to do), `{"ops": [...]}` or `{"index": n}`.
    struct PlanReply: Decodable {
        let op: SidebarLayoutOp?
        let ops: [SidebarLayoutOp]?
        let index: Int?
    }

    static func locate(_ id: LayoutItemID, in sections: [LayoutSection]) -> (Int, Int)? {
        for (s, section) in sections.enumerated() {
            if let i = section.items.firstIndex(where: { $0.id == id }) { return (s, i) }
        }
        return nil
    }
}

private nonisolated struct RustLayoutRequest: Encodable {
    let document: SidebarLayoutDocument
    let op: SidebarLayoutOp
}

/// `{"document": ...}` or `{"reject": "<reason>"}`.
private nonisolated struct RustLayoutReply: Decodable {
    let document: SidebarLayoutDocument?
    let reject: String?
}
