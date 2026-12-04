extension SidebarDocStore {
    // MARK: Reading

    /// The rows to draw, in order (one FFI call; only on a structural rebuild).
    public func rows(_ request: SidebarViewRequest) -> [SidebarDocRow]? {
        isActive ? mirror.rows(request) : nil
    }

    /// The sections the rows of `request` draw, regrouped by the reducer (one FFI call; only on a structural rebuild).
    func projected(_ request: SidebarViewRequest) -> SidebarDocWire.Projection? {
        if isActive { mirror.count("project") }; return isActive ? mirror.projection(request) : nil
    }

    /// The ops the reducer plans for `request` on the document as shown (`SidebarMirror.plan`); a refusal while the
    /// document is not shown.
    func plan(_ request: [String: Any]) -> Result<[[String: Any]], SidebarMirror.Refusal> {
        isActive ? mirror.plan(request) : .failure(SidebarMirror.Refusal(code: "unavailable"))
    }

    /// Group item `item` sits in Pinned as the sidebar draws it, pending changes included, so a second
    /// Pin/Unpin before the daemon answers undoes the first; nil while the document is not shown. It reads
    /// the projection over the live set `show` used, so the mirror's rows (a drag reads them) stay as shown.
    public func showsPinned(group item: String) -> Bool? {
        guard isActive, shown != nil else { return nil }
        let projection = projection(live: projectionCache?.live ?? Array(lastLive))
        return projection.map { $0.bandGroups.contains { $0.id == item && $0.pinned } } ?? records.isPinned(group: item)
    }

    /// What a drop of `items` may do beside each row (one FFI call per drag).
    /// Pinned takes a drop like any section: a drag into it pins, a drag out unpins, as the palette and
    /// the API do (the reducer remembers where an item came from when it enters Pinned).
    public func acceptance(dragging items: [String]) -> [String: SidebarDocAcceptance] {
        isActive ? mirror.acceptance(dragging: items) : [:]
    }
}
