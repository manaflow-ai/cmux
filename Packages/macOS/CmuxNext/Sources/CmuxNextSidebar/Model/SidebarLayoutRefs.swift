import CmuxNextCompat

/// Whether a window's `SidebarModel.layout` holds an item of a ref, one observed cell per ref someone reads
/// (`followTopItems`: the Chief, Home). The layout is rewritten on every document batch (its revision moves, a
/// workspace was made or moved), so a reader of the whole layout re-ran per batch; a reader of a cell re-runs only
/// when that ref's presence changes. Each layout write checks the refs read so far (a handful), never the rows.
@MainActor
public final class SidebarLayoutRefs {
    private let cells = ObservedMap<LayoutItemRef, Bool>()
    /// The refs read so far: each layout write answers these.
    private var watched: Set<LayoutItemRef> = []
    private var layout: SidebarLayoutDocument = .defaults

    public init() {}

    /// Whether the layout holds an item of `ref`; observes that ref's cell only.
    public func places(_ ref: LayoutItemRef) -> Bool {
        if watched.insert(ref).inserted { cells[ref] = layout.firstItem(with: ref) != nil }
        return cells[ref] ?? false
    }

    /// The window's layout now (`SidebarModel.layout`'s `didSet`): a cell whose answer is the same notifies nobody.
    func note(_ layout: SidebarLayoutDocument) {
        self.layout = layout
        for ref in watched { cells[ref] = layout.firstItem(with: ref) != nil }
    }
}
