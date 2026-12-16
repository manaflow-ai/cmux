public import CmuxNextLayout

/// Per-window in-memory dock coordination state (cmux#74660): pending docks awaiting daemon arrival, in-flight
/// empty-edge creations (so rapid double-toggles never spawn duplicate workspaces), and last-arranged shown id
/// (so W4 `docks.reveal` fires only on selection changes and never immediately re-opens a dock just hidden).
@MainActor
public struct WindowDockControllerState {
    /// A workspace awaiting daemon arrival before docking at `edge` (Toggle Dock or classic Dock import).
    public struct Pending: Equatable, Sendable {
        public var edge: DockEdge
        public var hidden: Bool

        public init(edge: DockEdge, hidden: Bool = false) {
            self.edge = edge
            self.hidden = hidden
        }
    }

    public var pending: [String: Pending] = [:]
    public var creating: [DockEdge: Bool] = [:]
    public var lastArrangedShownID: String?
    public var lastSyncedDockedIDs: Set<String> = []

    public init() {}

    /// Begins empty-edge creation for `edge`. Returns false when a create or pending dock is already in flight for
    /// `edge`, flipping its desired hidden state instead of creating a duplicate workspace.
    public mutating func beginCreation(at edge: DockEdge) -> Bool {
        if let hidden = creating[edge] {
            let next = !hidden
            creating[edge] = next
            for (id, item) in pending where item.edge == edge { pending[id]?.hidden = next }
            return false
        }
        if let existing = pending.first(where: { $0.value.edge == edge }) {
            pending[existing.key]?.hidden.toggle()
            return false
        }
        creating[edge] = false
        return true
    }

    /// Pre-registers a newly allocated workspace `id` before sending the create request to the daemon.
    public mutating func reserve(_ id: String, at edge: DockEdge) {
        pending[id] = Pending(edge: edge, hidden: creating[edge] ?? false)
    }

    /// Completes empty-edge creation for `edge`, registering `id` at the final desired visibility or clearing stale
    /// pending entries on failure (`id == nil`).
    public mutating func finishCreation(at edge: DockEdge, workspace id: String?) {
        guard let hidden = creating.removeValue(forKey: edge) else { return }
        if let id {
            pending[id] = Pending(edge: edge, hidden: hidden)
        } else {
            for (key, item) in pending where item.edge == edge { pending[key] = nil }
        }
    }

    /// Registers `id` to dock at `edge` once alive, optionally starting hidden.
    public mutating func dockWhenReported(_ id: String, at edge: DockEdge, hidden: Bool = false) {
        pending[id] = Pending(edge: edge, hidden: hidden)
    }

    /// Removes a pre-registered workspace `id` whose create failed.
    public mutating func cancelReservation(_ id: String) {
        pending[id] = nil
    }

    /// Drains every alive pending dock into `docks` (when `docking` is on).
    public mutating func drain(into docks: inout WindowDocks, docking: Bool, alive: (String) -> Bool) {
        for (id, item) in pending where alive(id) {
            pending[id] = nil
            creating[item.edge] = nil
            if docking { docks.dock(id, at: item.edge, hidden: item.hidden) }
        }
    }

    /// Returns true once whenever the window's docked workspace ID set changed since the last sidebar sync.
    public mutating func takeDockedChange(_ ids: Set<String>) -> Bool {
        guard lastSyncedDockedIDs != ids else { return false }
        lastSyncedDockedIDs = ids
        return true
    }

    /// Applies W4 (`docks.reveal(shown)`) only when `shown` changed since the last arrangement, so hiding a focused
    /// dock never immediately re-opens it in the same turn.
    public mutating func revealIfSelectionChanged(_ shown: String, in docks: inout WindowDocks) {
        if shown != lastArrangedShownID { _ = docks.reveal(shown) }
        lastArrangedShownID = shown
    }
}
