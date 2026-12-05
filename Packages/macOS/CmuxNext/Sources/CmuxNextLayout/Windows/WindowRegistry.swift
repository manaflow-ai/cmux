public import CoreGraphics
import Foundation

/// App-wide window membership and lifecycle (plans/cmux-next/REWRITE.md
/// "Tab drag", user feedback 2026-09-29): which workspaces each window's
/// sidebar shows, and which windows exist. Everything else a window has
/// (selected workspace, sidebar width, focus, screen switcher) is that
/// window's own `WindowState`.
///
/// Invariants: a window exists only while it lists at least one workspace
/// (user decision 2026-09-30: no "No workspaces in this window" state);
/// every workspace is owned by at most one window, and every live workspace
/// by exactly one after `reconcile`. A window is a view of a space (Lawrence
/// 2026-11-15: a space another window shows is reached from this window, and
/// what it shows there "must be shared"): besides the workspaces it owns, a
/// window lists the workspaces of its current space that another open window
/// owns, as `guests` (`setGuests`). A guest is a second view of the same
/// workspace: its owner keeps it, and closing the owner's window hands it to
/// the first open window that lists it (`close`). Every transition that takes a window's
/// last workspace (close, move, tear-off, daemon removal) removes that
/// window in the same step, the only window too; no window is registered
/// without a workspace. Closing a window never ends terminals: it stays
/// registered (closed, still owning its workspaces) as one closed group that
/// Cmd-Shift-T, History, a Dock click or relaunch restores (cx-gzh.9.3). On a
/// daemon without window records (no closed group) a non-last window's
/// workspaces move to the most recent other open window instead.
///
/// Incognito windows (user decision 2026-09-30) are their own kind: no
/// workspace moves between an incognito window and a normal one (moves and
/// tear-offs across kinds are refused, a tear-off from an incognito window
/// is incognito, orphans and a closed window's workspaces go to a window of
/// their kind only), closing one discards its workspaces instead of handing
/// them over, and they are never saved.
///
/// Pure value type: every transition is a mutating method returning the
/// `Changes` the App animates. `WindowManager` applies them to controllers.
public struct WindowRegistry: Equatable, Sendable {
    public struct Window: Equatable, Sendable, Identifiable {
        public let id: String
        /// Owned workspace ids (`WorkspaceModel.id`), in daemon sidebar
        /// order as of the last membership transition. Never empty for a
        /// registered window. The daemon owns the order; this mirrors it when
        /// membership changes, not on every move (the sidebar draws its own
        /// order): a move must not cost a pass over every workspace.
        public var workspaceIDs: [String]
        /// The listed workspaces another open window owns (a second view of them); always a subset of `workspaceIDs`.
        public var guests: Set<String> = []
        /// The workspaces this window owns: `workspaceIDs` without its guests.
        public var ownedIDs: [String] { guests.isEmpty ? workspaceIDs : workspaceIDs.filter { !guests.contains($0) } }
        /// AppKit screen frame (bottom-left origin).
        public var frame: CGRect?
        /// Display the window was on (`CGDisplayCreateUUIDFromDisplayID`).
        public var display: String?
        /// That display's frame when `frame` was taken: a restore moves the window with its display when the display sits
        /// elsewhere in the arrangement now (#74725). Kept on this side only: Rust's registry answers carry no copy.
        public var displayFrame: CGRect?
        /// False after the user closed it: kept so its workspaces stay
        /// restorable (one closed group).
        public var isOpen = true

        public init(id: String, workspaceIDs: [String] = [], frame: CGRect? = nil, display: String? = nil,
                    displayFrame: CGRect? = nil, isOpen: Bool = true) {
            self.id = id
            self.workspaceIDs = workspaceIDs
            self.frame = frame
            self.display = display
            self.displayFrame = displayFrame
            self.isOpen = isOpen
        }
    }

    /// What a transition did, for animation and focus.
    public struct Changes: Equatable, Sendable {
        /// Windows removed because they lost their last workspace.
        public var emptied: [String] = []
        /// Workspaces whose owner changed, by new owner.
        public var moved: [String: [String]] = [:]
        /// Workspaces of a closed incognito window: no window lists them
        /// any more, and the caller closes them.
        public var discarded: [String] = []

        public var isEmpty: Bool { emptied.isEmpty && moved.isEmpty && discarded.isEmpty }

        public init() {}
    }

    /// Creation order. A write that changes membership rebuilds `owners`
    /// (O(n)); loops that touch several windows write a local copy back once.
    /// A frame or open-state change compares O(windows) (equal arrays share
    /// storage) and rebuilds nothing.
    public private(set) var windows: [Window] = [] {
        didSet {
            let same = windows.count == oldValue.count
                && zip(windows, oldValue).allSatisfy { $0.id == $1.id && $0.workspaceIDs == $1.workspaceIDs && $0.guests == $1.guests }
            if !same { owners = Self.ownerIndex(windows) }
        }
    }
    /// Owning window by workspace id (the first window that lists it as its own, never as a guest), so
    /// `owner(of:)` is O(1): reconcile asks it once per live workspace, which
    /// was O(n²) at 1,000 workspaces (a watchdog trip). Derived from
    /// `windows`; not part of `==`.
    private var owners: [String: String] = [:]
    /// Window ids, front first: key changes and `WindowActivation` orders keep it (`WindowManager.windowDidOrder`).
    public private(set) var recency: [String] = []
    /// Incognito windows, registered or about to be (New Incognito Window
    /// marks the id before its workspace is reported).
    public private(set) var incognito: Set<String> = []
    /// Workspaces of closed incognito windows until the daemons stop
    /// reporting them: reconcile never gives them to a window.
    public private(set) var discarding: Set<String> = []

    public init(windows: [Window] = []) {
        self.windows = windows
        owners = Self.ownerIndex(windows)
        recency = windows.map(\.id)
    }

    public static func == (lhs: WindowRegistry, rhs: WindowRegistry) -> Bool {
        lhs.windows == rhs.windows && lhs.recency == rhs.recency && lhs.incognito == rhs.incognito
            && lhs.discarding == rhs.discarding
    }

    private static func ownerIndex(_ windows: [Window]) -> [String: String] {
        var owners: [String: String] = [:]
        owners.reserveCapacity(windows.reduce(0) { $0 + $1.workspaceIDs.count })
        for window in windows {
            for id in window.workspaceIDs where owners[id] == nil && !window.guests.contains(id) { owners[id] = window.id }
        }
        return owners
    }

    // MARK: Queries

    public func window(_ id: String) -> Window? { windows.first { $0.id == id } }

    public func owner(of workspaceID: String) -> String? { owners[workspaceID] }

    /// Whether window `id` lists `workspaceID`, as its own or as a guest.
    public func lists(_ workspaceID: String, in id: String) -> Bool {
        owners[workspaceID] == id || window(id)?.guests.contains(workspaceID) == true
    }

    /// Whether window `id` lists `workspaceID` as a guest: a second view of a workspace another window owns.
    public func isGuest(_ workspaceID: String, in id: String) -> Bool { window(id)?.guests.contains(workspaceID) == true }

    public var openWindows: [Window] { windows.filter(\.isOpen) }

    /// The open windows' ids, front first.
    public var openRecency: [String] { recency.filter { window($0)?.isOpen == true } }

    /// The front open window `shows` accepts (a saved window that can show a workspace now).
    public func frontOpen(where shows: (Window) -> Bool) -> String? {
        recency.first { id in window(id).map { $0.isOpen && shows($0) } == true }
    }

    /// The most recently active open window, excluding `excluded`.
    /// `incognito` picks the kind: normal windows unless true.
    public func mostRecentOpen(excluding excluded: Set<String> = [], incognito wanted: Bool = false) -> String? {
        let open = Set(openWindows.map(\.id).filter { isIncognito($0) == wanted }).subtracting(excluded)
        return recency.first { open.contains($0) } ?? windows.first { open.contains($0.id) }?.id
    }

    /// The most recently active of `ids` (the windows on screen: the front one), nil when empty.
    public func mostRecent(of ids: [String]) -> String? {
        ids.min { (recency.firstIndex(of: $0) ?? .max) < (recency.firstIndex(of: $1) ?? .max) }
    }

    public func isIncognito(_ windowID: String) -> Bool { incognito.contains(windowID) }

    /// True when moving `workspaceIDs` into window `id` would cross between
    /// an incognito window and a normal one (a workspace no window lists
    /// crosses nothing).
    public func crossesIncognito(_ workspaceIDs: [String], to id: String) -> Bool {
        let target = isIncognito(id)
        return workspaceIDs.contains { owner(of: $0).map { isIncognito($0) != target } ?? false }
    }

    /// Descriptions of broken invariants (empty when consistent): Rust's `registry_apply` `violations` reads them
    /// (`window_registry.rs` `Registry::violations`), so `WindowInvariants` checks the rules the transitions keep.
    /// A registry Rust did not answer about reports that as its one problem.
    public func violations() -> [String] {
        var copy = self
        let reply: (changes: Changes, value: [String])? = copy.apply(Action(kind: "violations"))
        return reply?.value ?? ["registry_apply gave no violations answer"]
    }

    // MARK: Transitions (cmux-layout-reducer `window_registry.rs`, op `registry_apply`; schemas/window-registry/vectors.json)

    /// Registers a new open window owning `workspaceIDs` (taken from their current owners), most recent; one opened
    /// `behind` the others (never key) is the least recent, so the key window stays first (cx-ppw2w). A known id moves
    /// them in. With no workspaces nothing is registered. Workspaces of incognito windows make it incognito; a mix of
    /// both kinds, or normal workspaces for a window marked incognito, opens nothing.
    @discardableResult
    public mutating func openWindow(id: String, workspaceIDs: [String] = [], frame: CGRect? = nil, display: String? = nil,
                                    behind: Bool = false) -> Changes {
        run(Action(kind: "openWindow", id: id, workspaceIds: workspaceIDs, frame: frame.map(Self.frame), display: display,
                   behind: .flag(behind)))
    }

    /// The user closed `id`. A normal window closes like a browser window (cx-gzh.9.3): kept, closed, with its
    /// workspaces, as one closed `window` group Cmd-Shift-T reopens whole; what another open window also lists stays
    /// there, owned by the first such window. With `keepsGroup` false (no window records) a non-last window's
    /// workspaces move to the most recent other open window. An incognito window closes for good, its workspaces
    /// `discarded`.
    @discardableResult
    public mutating func close(_ id: String, keepsGroup: Bool = true) -> Changes {
        run(Action(kind: "close", id: id, keepsGroup: keepsGroup))
    }

    /// Closed window `id`'s group was deleted: its workspaces move to the most recent open window of its kind, else it
    /// opens again (never hidden).
    @discardableResult
    public mutating func releaseClosed(_ id: String) -> Changes { run(Action(kind: "releaseClosed", id: id)) }

    /// Opens window `id` as a view only: it lists `guests`, workspaces other open normal windows own, and owns none
    /// (Open Space in New Window). Nothing moves. With no such workspace, or for a known id, nothing opens.
    public mutating func openView(id: String, guests: [String]) { _ = run(Action(kind: "openView", id: id, guests: guests)) }

    /// Makes open window `id` list exactly `guests` as its guests (the workspaces of its current space another open
    /// window owns), keeping the ones it owns. Only lists change, never which windows exist.
    public mutating func setGuests(_ guests: [String], of id: String) { _ = run(Action(kind: "setGuests", id: id, guests: guests)) }

    /// Opens the most recent closed window again (Dock click, Show cmux). Returns its id, or nil when none is closed.
    public mutating func reopen() -> String? {
        let reply: (changes: Changes, value: String?)? = apply(Action(kind: "reopen"))
        return reply?.value
    }

    /// Marks restored window `id` open or closed (a relaunch keeps a closed
    /// window closed, `WindowRecord.isClosed`).
    public mutating func setRestored(_ id: String, open: Bool) {
        guard let index = windows.firstIndex(where: { $0.id == id }) else { return }
        windows[index].isOpen = open
    }

    /// Opens closed window `id` again (Reopen Closed of its `window` group).
    /// False when it is not a closed window of this app.
    public mutating func reopen(id: String) -> Bool {
        let reply: (changes: Changes, value: Bool)? = apply(Action(kind: "reopenId", id: id))
        return reply?.value ?? false
    }

    public mutating func activate(_ id: String) {
        guard window(id) != nil else { return }
        recency.removeAll { $0 == id }
        recency.insert(id, at: 0)
    }

    /// Window `id` was ordered in behind the app's other windows.
    public mutating func moveToBack(_ id: String) { if window(id) != nil { recency.removeAll { $0 == id }; recency.append(id) } }

    /// Window `id`'s frame and, when known, the display it is on with that display's frame.
    public mutating func setGeometry(_ id: String, frame: CGRect?, display: String?, displayFrame: CGRect? = nil) {
        guard let index = windows.firstIndex(where: { $0.id == id }) else { return }
        windows[index].frame = frame
        if let display {
            windows[index].display = display
            windows[index].displayFrame = displayFrame
        }
    }

    /// Moves `workspaceIDs` into window `id`, before `anchor` when it is already there (else appended). Windows left
    /// empty close. Nothing moves across incognito and normal windows (`crossesIncognito`).
    @discardableResult
    public mutating func move(_ workspaceIDs: [String], to id: String, before anchor: String? = nil) -> Changes {
        run(Action(kind: "move", id: id, workspaceIds: workspaceIDs, anchor: anchor))
    }

    /// Brings membership in line with the daemons: drops `dead` workspaces (known gone; one whose machine is still
    /// connecting is not dead), orders each window like `live`, and gives orphans to their `placements` window (an
    /// open one takes it, an unregistered one opens with it, behind the others when in `behind`, cx-ppw2w); other
    /// orphans go to the most recent open window, else the most recent normal one, else `fallbackWindow`. `held`
    /// orphans stay unowned this time. Windows left empty close.
    @discardableResult
    public mutating func reconcile(live: [String], dead: Set<String>, placements: [String: String] = [:], held: Set<String> = [],
                                   behind: Set<String> = [], fallbackWindow: String) -> Changes {
        run(Action(kind: "reconcile", behind: .ids(behind.sorted()), live: live, dead: dead.sorted(), placements: placements,
                   held: held.sorted(), fallbackWindow: fallbackWindow))
    }

    /// A gather (Move Space to This Window): `move`s `workspaceIDs` into window `id`, then removes those of `givers`
    /// that own no workspace any more (a window left listing only guests does not stay open for them). A view that
    /// never owned one (`openView`) is no giver and stays.
    @discardableResult
    public mutating func gather(_ workspaceIDs: [String], to id: String, from givers: [String]) -> Changes {
        run(Action(kind: "gather", id: id, workspaceIds: workspaceIDs, givers: givers))
    }

    /// Orders each window's workspaces like `live` (the daemons' order); workspaces not in it keep their place after
    /// the ordered ones.
    public mutating func order(like live: [String]) { _ = run(Action(kind: "order", live: live)) }

    /// Workspaces of incognito windows from a run that ended without
    /// closing them (a crash): no window takes them while they close.
    public mutating func markDiscarding(_ ids: [String]) {
        discarding.formUnion(ids)
    }

    /// Marks window `id` incognito: a registered window, or the id New
    /// Incognito Window claims its first workspace for.
    public mutating func markIncognito(_ id: String) {
        incognito.insert(id)
    }

    // MARK: The JSON channel

    @discardableResult
    private mutating func run(_ action: Action) -> Changes {
        let reply: (changes: Changes, value: String?)? = apply(action)
        return reply?.changes ?? Changes()
    }

    /// Rust's answer to `action` on this registry, which takes the registry it returns (unchanged when Rust does not answer).
    private mutating func apply<Value: Decodable>(_ action: Action) -> (changes: Changes, value: Value)? {
        let request = Wire.Request(registry: Wire(windows: windows.map { window in
            Wire.Window(id: window.id, workspaceIds: window.workspaceIDs, guests: window.guests.sorted(), frame: window.frame.map(Self.frame),
                        display: window.display, isOpen: window.isOpen)
        }, recency: recency,
                                                  incognito: incognito.sorted(), discarding: discarding.sorted()), action: action)
        guard let reply: Wire.Reply<Value> = LayoutRules.call("registry_apply", request) else { return nil }
        let wire = reply.registry
        let displayFrames = Dictionary(windows.map { ($0.id, $0.displayFrame) }, uniquingKeysWith: { first, _ in first })
        windows = wire.windows.map { window in
            var next = Window(id: window.id, workspaceIDs: window.workspaceIds, display: window.display,
                              displayFrame: displayFrames[window.id] ?? nil, isOpen: window.isOpen ?? true)
            next.frame = window.frame.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
            next.guests = Set(window.guests ?? [])
            return next
        }
        recency = wire.recency
        incognito = Set(wire.incognito ?? [])
        discarding = Set(wire.discarding ?? [])
        var changes = Changes()
        changes.emptied = reply.changes.emptied
        changes.moved = reply.changes.moved
        changes.discarded = reply.changes.discarded
        return (changes, reply.value)
    }

    private static func frame(_ rect: CGRect) -> Wire.Frame {
        Wire.Frame(x: rect.origin.x, y: rect.origin.y, width: rect.size.width, height: rect.size.height)
    }

    /// One `registry_apply` action, `{kind, ...}` in camelCase.
    private nonisolated struct Action: Encodable {
        enum Behind: Encodable {
            case flag(Bool), ids([String])
            func encode(to encoder: any Encoder) throws {
                var container = encoder.singleValueContainer()
                switch self {
                case let .flag(flag): try container.encode(flag)
                case let .ids(ids): try container.encode(ids)
                }
            }
        }
        var kind: String
        var id: String?
        var workspaceIds: [String]?
        var frame: Wire.Frame?
        var display: String?
        var behind: Behind?
        var keepsGroup: Bool?
        var guests: [String]?
        var anchor: String?
        var live: [String]?
        var dead: [String]?
        var placements: [String: String]?
        var held: [String]?
        var fallbackWindow: String?
        var givers: [String]?
    }

    /// The registry as Rust's `Registry` reads and writes it.
    private nonisolated struct Wire: Codable {
        struct Frame: Codable {
            var x, y, width, height: Double
        }
        struct Window: Codable {
            var id: String
            var workspaceIds: [String]
            var guests: [String]?
            var frame: Frame?
            var display: String?
            var isOpen: Bool?
        }
        struct Changes: Decodable { var emptied: [String], moved: [String: [String]], discarded: [String] }
        struct Request: Encodable { var registry: Wire, action: Action }
        struct Reply<Value: Decodable>: Decodable { var registry: Wire, changes: Changes, value: Value }
        var windows: [Window]
        var recency: [String]
        var incognito: [String]?
        var discarding: [String]?
    }
}
