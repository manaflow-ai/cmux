public import CmuxNextDesign

/// A window's docked workspaces (plans/cmux-next/docked-workspace-DESIGN.md): up to four edge docks, each holding an
/// ordinary workspace, around the stage that shows the workspace the sidebar selects. Pure value: the window
/// controller places it (``WindowFrameGeometry``) and the window record persists it. Rules W1 to W5 live here.
///
/// ```swift
/// var docks = WindowDocks()
/// docks.dock("ws-logs", at: .bottom)            // W1: one dock per edge
/// docks.stage(focused: "ws-logs", previous: "ws-app", recency: [], listed: ["ws-app", "ws-logs"]) // "ws-app"
/// ```
public nonisolated struct WindowDocks: Hashable, Sendable {
    /// One edge's docked workspace.
    public struct Dock: Hashable, Sendable {
        /// The edge it holds.
        public var edge: DockEdge
        /// `WorkspaceModel.id` of the docked workspace.
        public var workspace: String
        /// `docked` takes space from the stage; `overlay` (UI "Floating") floats over its edge.
        public var mode: DockMode
        /// Width (left, right) or height (top, bottom) as permille of the frame, 100...900.
        public var extentPermille: Int
        /// Toggled off: kept, not placed.
        public var hidden: Bool
        /// The Home Chief pane's no-tab-bar mode, per dock: a pane of the docked workspace that shows one tab has
        /// no tab bar; a second tab dragged in brings it back while it is there (``hidesTabBar(shownTabs:)``).
        public var hidesTabBar: Bool = false

        /// Whether a pane of this dock's workspace that shows `shownTabs` tabs draws no tab bar: the same rule as
        /// the Home Chief pane (``DockColumn/hidesTabBar(shownTabs:)``), so a tab dragged in stays reachable.
        public func hidesTabBar(shownTabs: Int) -> Bool { hidesTabBar && shownTabs <= 1 }
    }

    /// What Toggle did to an edge.
    public enum ToggleResult: Hashable, Sendable {
        /// The dock was hidden and shows now.
        case shown
        /// The dock showed and is hidden now.
        case hidden
        /// The edge holds no dock: the caller docks a new workspace there.
        case empty
    }

    /// The extent a new dock gets: 30% of the frame.
    public static let defaultExtentPermille = 300
    /// The extents the record may hold.
    public static let extentRange = 100...900

    /// The docks in edge order (left, right, top, bottom).
    public private(set) var all: [Dock] = []
    /// Which docks own the frame's corners (W7).
    public var orientation: FrameOrientation

    /// An empty frame.
    /// - Parameter orientation: which docks own the corners; column-major (side docks) by default.
    public init(orientation: FrameOrientation = .columnMajor) {
        self.orientation = orientation
    }

    /// The docks drawn now: every one not hidden.
    public var visible: [Dock] { all.filter { !$0.hidden } }

    /// No dock at all.
    public var isEmpty: Bool { all.isEmpty }

    /// The dock at `edge`, hidden or not.
    public func dock(at edge: DockEdge) -> Dock? { all.first { $0.edge == edge } }

    /// The edge that holds `workspace`.
    public func edge(of workspace: String) -> DockEdge? { all.first { $0.workspace == workspace }?.edge }

    /// `workspace` is in a dock (hidden or not).
    public func isDocked(_ workspace: String) -> Bool { edge(of: workspace) != nil }

    /// The workspace IDs held in any dock (hidden or shown).
    public var workspaceIDs: Set<String> { Set(all.map(\.workspace)) }

    /// The workspace the left sidebar highlights: `focused` unless it is in `docked`, in which case the stage
    /// workspace (so focusing a dock keeps the stage's row highlighted rather than clearing sidebar selection).
    public static func sidebarWorkspace(docked: Set<String>, focused: String?, stage: String?,
                                        recency: [String], listed: @autoclosure () -> [String]) -> String? {
        guard let focused else { return nil }
        guard docked.contains(focused) else { return focused }
        let members = listed()
        let candidates = Set(members)
        func free(_ id: String?) -> String? {
            guard let id, candidates.contains(id), !docked.contains(id) else { return nil }
            return id
        }
        return free(stage) ?? recency.lazy.compactMap(free).first ?? members.lazy.compactMap(free).first
    }

    /// The workspace to remember for a space when leaving it: `focused` unless it is docked, in which case `stage`.
    public static func rememberedWorkspace(docked: Set<String>, focused: String?, stage: String?) -> String? {
        guard let focused else { return nil }
        return docked.contains(focused) ? stage : focused
    }

    /// The most recently used non-docked workspace distinct from `focused`.
    public static func lastUsed(docked: Set<String>, focused: String?, recency: [String]) -> String? {
        recency.first { $0 != focused && !docked.contains($0) }
    }

    /// Reorders `members` so free (non-docked) workspaces precede docked ones, preserving relative order.
    public static func preferringFree(_ members: [String], docked: Set<String>) -> [String] {
        guard !docked.isEmpty else { return members }
        return members.filter { !docked.contains($0) } + members.filter { docked.contains($0) }
    }

    /// Workspaces that may draw beside the focused one: floating docks first (on top), then `viewSet`,
    /// then non-floating docks, then `stage`, deduplicated in order.
    public func besideIDs(viewSet: [String], stage: String?, enabled: Bool) -> [String] {
        let shown = enabled ? visible : []
        var ids = shown.filter { $0.mode == .overlay }.map(\.workspace) + viewSet
        ids += shown.filter { $0.mode != .overlay }.map(\.workspace)
        if enabled, let stage { ids.append(stage) }
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    /// Workspaces kept visible beside one another (`keepsWorkspaceViewVisible`): empty when neither a dock nor `viewSet` is active.
    public func keptVisibleIDs(viewSet: [String], stage: String?, enabled: Bool) -> Set<String> {
        let shown = enabled ? visible : []
        guard !shown.isEmpty || !viewSet.isEmpty else { return [] }
        var kept = Set(shown.map(\.workspace) + viewSet)
        if !shown.isEmpty, let stage { kept.insert(stage) }
        return kept
    }

    /// Whether workspace `id` is drawn beside the focused one: in `viewSet`, a shown dock, or `stage`.
    public func isOnScreenBeside(_ id: String, viewSet: [String], stage: String?, enabled: Bool) -> Bool {
        viewSet.contains(id) || (enabled && (visible.contains { $0.workspace == id } || stage == id))
    }

    /// Docks `workspace` at `edge` (W1, W2): it leaves any other edge, and the workspace the edge held goes back to the
    /// sidebar. Returns that displaced workspace.
    @discardableResult
    public mutating func dock(_ workspace: String, at edge: DockEdge, mode: DockMode = .docked,
                       extentPermille: Int = WindowDocks.defaultExtentPermille, hidden: Bool = false) -> String? {
        let displaced = dock(at: edge).flatMap { $0.workspace == workspace ? nil : $0.workspace }
        // The workspace keeps its own tab-bar mode when it moves to another edge.
        let hidesTabBar = all.first { $0.workspace == workspace }?.hidesTabBar ?? false
        all.removeAll { $0.edge == edge || $0.workspace == workspace }
        all.append(Dock(edge: edge, workspace: workspace, mode: mode,
                        extentPermille: min(max(extentPermille, Self.extentRange.lowerBound), Self.extentRange.upperBound),
                        hidden: hidden, hidesTabBar: hidesTabBar))
        all.sort { Self.order($0.edge) < Self.order($1.edge) }
        return displaced
    }

    /// Removes `workspace`'s dock; false when it has none.
    public mutating func undock(_ workspace: String) -> Bool {
        let before = all.count
        all.removeAll { $0.workspace == workspace }
        return all.count != before
    }

    /// Changes just the width of the workspace whose divider was pressed.
    public mutating func resizeRight(_ workspace: String, extent: Int) -> Bool {
        guard let index = all.firstIndex(where: { $0.edge == .right && $0.workspace == workspace && !$0.hidden && $0.mode == .docked }) else { return false }
        let maximum = visible.contains { $0.edge == .left } ? 400 : 500
        let width = min(max(extent, Self.extentRange.lowerBound), maximum)
        guard all[index].extentPermille != width else { return false }
        all[index].extentPermille = width
        return true
    }

    /// Hides or shows the dock at `edge`.
    public mutating func toggle(_ edge: DockEdge) -> ToggleResult {
        guard let index = all.firstIndex(where: { $0.edge == edge }) else { return .empty }
        all[index].hidden.toggle()
        return all[index].hidden ? .hidden : .shown
    }

    /// Shows `workspace`'s dock when it is hidden (W4: selecting a docked workspace shows it). True when it changed.
    public mutating func reveal(_ workspace: String) -> Bool {
        guard let index = all.firstIndex(where: { $0.workspace == workspace && $0.hidden }) else { return false }
        all[index].hidden = false
        return true
    }

    /// Docked <-> Floating for `workspace`'s dock; the new mode, nil when it has no dock.
    public mutating func toggleFloating(_ workspace: String) -> DockMode? {
        guard let index = all.firstIndex(where: { $0.workspace == workspace }) else { return nil }
        all[index].mode = all[index].mode == .overlay ? .docked : .overlay
        return all[index].mode
    }

    /// Moves `workspace`'s dock to `edge`, keeping its mode, extent and tab-bar mode, and shows it (W1: a dock that
    /// held `edge` goes back to the sidebar). Returns that displaced workspace; nil, and nothing changes, when
    /// `workspace` has no dock.
    @discardableResult
    public mutating func move(_ workspace: String, to edge: DockEdge) -> String? {
        guard let current = all.first(where: { $0.workspace == workspace }) else { return nil }
        return dock(workspace, at: edge, mode: current.mode, extentPermille: current.extentPermille)
    }

    /// Turns the no-tab-bar mode of `workspace`'s dock on or off; the new value, nil when it has no dock.
    @discardableResult
    public mutating func toggleTabBar(_ workspace: String) -> Bool? {
        guard let index = all.firstIndex(where: { $0.workspace == workspace }) else { return nil }
        all[index].hidesTabBar.toggle()
        return all[index].hidesTabBar
    }

    /// Sets the no-tab-bar mode of `workspace`'s dock; false when it has no dock.
    @discardableResult
    public mutating func setHidesTabBar(_ hides: Bool, of workspace: String) -> Bool {
        guard let index = all.firstIndex(where: { $0.workspace == workspace }) else { return false }
        all[index].hidesTabBar = hides
        return true
    }

    /// Whether a pane of `workspace` that shows `shownTabs` tabs draws no tab bar because its dock is in the
    /// no-tab-bar mode (``Dock/hidesTabBar(shownTabs:)``); false for a workspace in no dock.
    public func hidesTabBar(of workspace: String, shownTabs: Int) -> Bool {
        all.first { $0.workspace == workspace }?.hidesTabBar(shownTabs: shownTabs) ?? false
    }

    /// The dock the window-dock actions act on: the one holding `focused`, else the first shown one, else the
    /// first hidden one; nil with no dock.
    public func target(focused: String?) -> Dock? {
        all.first { $0.workspace == focused } ?? visible.first ?? all.first
    }

    /// Keeps only the docks whose workspace `keeping` accepts (W3: a workspace that closed or left the window).
    public mutating func prune(keeping: (String) -> Bool) {
        all.removeAll { !keeping($0.workspace) }
    }

    /// The workspace the stage shows (W5): the focused one unless it is docked; else the previous stage while the
    /// window lists it; else the most recent listed workspace not docked; else the first listed one not docked.
    public func stage(focused: String?, previous: String?, recency: [String], listed: [String]) -> String? {
        let candidates = Set(listed)
        func free(_ id: String?) -> String? {
            guard let id, candidates.contains(id), !isDocked(id) else { return nil }
            return id
        }
        return free(focused) ?? free(previous) ?? recency.lazy.compactMap(free).first ?? listed.lazy.compactMap(free).first
    }

    private static func order(_ edge: DockEdge) -> Int { DockEdge.allCases.firstIndex(of: edge) ?? 0 }
}
