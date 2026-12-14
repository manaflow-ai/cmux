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

    /// `document` with every op of `ops` folded on in order, a rejected op skipped (its index and reject in
    /// `rejects`): Rust `sidebar_layout_reduce_all`, one bridge call and one document encode for the whole batch
    /// (RFD 0226 row 2), where folding with `reduce` paid one call, encode and decode of the document per op. The
    /// reply carries no document when nothing changed, so an unchanged fold decodes none. An FFI that predates the
    /// op (the app links the pinned FFI until its re-pin) answers nil, and the fold runs op by op as before.
    public static func reduceAll(_ document: SidebarLayoutDocument, _ ops: [SidebarLayoutOp]) -> (document: SidebarLayoutDocument, rejects: [Int: SidebarLayoutReject]) {
        guard !ops.isEmpty else { return (document, [:]) }
        if let reply = RustSidebarClient.call("sidebar_layout_reduce_all", RustLayoutBatchRequest(document: document, ops: ops), as: RustLayoutBatchReply.self) {
            var rejects: [Int: SidebarLayoutReject] = [:]
            for entry in reply.rejects ?? [] { rejects[entry.index] = SidebarLayoutReject(rawValue: entry.reject) }
            return (reply.document ?? document, rejects)
        }
        var visible = document, rejects: [Int: SidebarLayoutReject] = [:]
        for (index, op) in ops.enumerated() {
            switch reduce(visible, op) {
            case .success(let next): visible = next
            case .failure(let reject): rejects[index] = reject
            }
        }
        return (visible, rejects)
    }

    /// `ops` appended to a pending log `pending` over `base`, in one `reduceAll`: the visible document when every op
    /// applies (nil after a reject: the caller refolds the log it keeps), how many of `ops` precede the first reject,
    /// and that reject. A pending op `base` rejects shows nothing, as in a refold; only `ops`' own rejects count.
    public static func append(_ ops: [SidebarLayoutOp], to pending: [SidebarLayoutOp], over base: SidebarLayoutDocument)
        -> (document: SidebarLayoutDocument?, accepted: Int, reject: SidebarLayoutReject?) {
        let (visible, rejects) = reduceAll(base, pending + ops)
        guard let first = rejects.keys.filter({ $0 >= pending.count }).min() else { return (visible, ops.count, nil) }
        return (nil, first - pending.count, rejects[first])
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
        /// `stray_home_item_ops`: removes the items that name a home workspace (`homeRefs`), once per Mac.
        case strayHomeItems(SidebarLayoutDocument, homeRefs: [LayoutItemRef])
        /// `pin_ops` (`pinned`) or the unpins, each planned against the document the earlier ones leave.
        case pinAll(SidebarLayoutDocument, [PinRef], pinned: Bool)
        /// `legacy_pin_migration_ops`: like `pinAll`, skipping refs the top region already shows.
        case legacyPins(SidebarLayoutDocument, [PinRef])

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
            case let .strayHomeItems(document, homeRefs):
                try put("stray_home_items", "plan"); try put(document, "document"); try put(homeRefs, "home_refs")
            case let .pinAll(document, pins, pinned):
                try put("pin_all", "plan"); try put(document, "document"); try put(pins, "pins"); try put(pinned, "pinned")
            case let .legacyPins(document, pins):
                try put("legacy_pins", "plan"); try put(document, "document"); try put(pins, "pins")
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

    /// One ref of a multi-pin (Rust `PinRef`): the ref, its label, and the item id its pin mints.
    struct PinRef: Encodable {
        let ref: LayoutItemRef
        let label: String?
        let newItem: LayoutItemID

        enum CodingKeys: String, CodingKey { case ref, label, newItem = "new_item" }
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

private nonisolated struct RustLayoutBatchRequest: Encodable {
    let document: SidebarLayoutDocument
    let ops: [SidebarLayoutOp]
}

/// `{"document": ...}` only when the fold changed it, and `{"rejects": [{"index", "reject"}]}` for skipped ops.
private nonisolated struct RustLayoutBatchReply: Decodable {
    struct Reject: Decodable { let index: Int; let reject: String }
    let document: SidebarLayoutDocument?
    let rejects: [Reject]?
}

/// `{"document": ...}` or `{"reject": "<reason>"}`.
private nonisolated struct RustLayoutReply: Decodable {
    let document: SidebarLayoutDocument?
    let reject: String?
}
