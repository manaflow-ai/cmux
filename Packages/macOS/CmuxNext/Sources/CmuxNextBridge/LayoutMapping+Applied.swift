/// What a workspace content last laid out: the mapped tree and the daemon's
/// layout capabilities. An equal one applies nothing (perf I3): a store
/// change outside the workspace's layout, or the echo of the window's own
/// gesture, maps to the same tree.
public struct LayoutAppliedTree {
    public private(set) var result: LayoutMapping.Result?
    public private(set) var edgeDocks = false
    public private(set) var rows = false

    public init() {}

    /// Records the tree; true when what it lays out differs from the last one. Handles alone do
    /// not count: the daemon's echo of an optimistic split renumbers the new pane, not the tree.
    public mutating func update(_ result: LayoutMapping.Result, edgeDocks: Bool, rows: Bool) -> Bool {
        defer { (self.result, self.edgeDocks, self.rows) = (result, edgeDocks, rows) }
        // A screen whose layout record caught up (`lagging`) lays out again even when its tree maps the same: the
        // sizes a shown close kept over the lagging tree end with it.
        return self.result?.screens != result.screens || self.result?.lagging != result.lagging || self.edgeDocks != edgeDocks || self.rows != rows
    }
}
