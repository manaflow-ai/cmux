import Foundation

/// The terminal tabs this phone opened lately, by their Mac's durable terminal id: what a
/// relaunch needs to attach the tab it restores before the Mac's Workspaces list is read.
///
/// A terminal session is made from the Mac's tree (`LiveCoordinator.terminalSession`): the tab's
/// surface number and its terminal's id. On a cold launch the tree comes with the whole list, so
/// the tab on screen attached only after every page of it (1,002 workspaces on a shaped pair,
/// 2026-12-13: the terminal took its first key 1.0 to 1.3 s after the list's last page, about
/// 5 s after the link was up). With the id kept here the session is made at once and attaches
/// as soon as the link serves, beside the list's read.
///
/// What is kept can be stale (the tab closed, the Mac's daemon restarted and numbered its
/// surfaces again), so it is never trusted: a session made from it asks the Mac where that
/// terminal is first (`resolve-terminal`) and attaches only when the answer is the tab's own
/// surface (`DaemonTerminalSession`, `fromKept`). Anything else waits for the list, as before.
///
/// Bounded: the newest `limit` tabs, a few hundred bytes each.
public final class KeptTerminals: @unchecked Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var account: String
        public var mac: String
        public var tab: String
        /// The terminal's durable id (`terminal_resource_id`, else `terminal_id`). Nil when the
        /// Mac's list names no terminal (`list-workspaces-slim-v2`): the tab is kept by ``tabResource``.
        public var terminal: String?
        /// The tab's durable id (`tab_resource_id`), kept when the list names no terminal.
        public var tabResource: String?
        /// The tab's folder when it was last listed (relative file links resolve against it).
        public var directory: String?
    }

    public static let limit = 32

    private let lock = NSLock()
    private let read: () -> [Entry]
    private let write: ([Entry]) -> Void
    private var entries: [Entry]?

    public init(load: @escaping () -> [Entry], save: @escaping ([Entry]) -> Void) {
        read = load
        write = save
    }

    /// The kept terminal of a tab, or nil.
    public func entry(account: String, macID: String, tabID: String) -> Entry? {
        lock.withLock { loaded().last { $0.account == account && $0.mac == macID && $0.tab == tabID } }
    }

    /// The tab was listed by its Mac with this terminal: kept as the newest.
    public func note(account: String, macID: String, tabID: String, terminalID: String?, tabResourceID: String? = nil, directory: String?) {
        guard terminalID != nil || tabResourceID != nil else { return }
        let entry = Entry(account: account, mac: macID, tab: tabID, terminal: terminalID,
                          tabResource: terminalID == nil ? tabResourceID : nil, directory: directory)
        lock.withLock {
            var all = loaded()
            if all.last == entry { return }
            all.removeAll { $0.account == account && $0.mac == macID && $0.tab == tabID }
            all.append(entry)
            if all.count > Self.limit { all.removeFirst(all.count - Self.limit) }
            entries = all
            write(all)
        }
    }

    /// The Mac no longer has that terminal on that tab.
    public func forget(account: String, macID: String, tabID: String) {
        lock.withLock {
            var all = loaded()
            let before = all.count
            all.removeAll { $0.account == account && $0.mac == macID && $0.tab == tabID }
            guard all.count != before else { return }
            entries = all
            write(all)
        }
    }

    // MARK: What a session is made from, and what the list says of it

    /// Where a terminal tab is, and whether that is the list's word or a guess from what was kept.
    public struct Place: Equatable, Sendable {
        public var surface: Int
        public var terminalID: String?
        /// The tab's durable id, when the list (or what was kept) names no terminal for it.
        public var tabResourceID: String? = nil
        /// From what the phone kept, before the list: the session has the Mac confirm it
        /// (`DaemonTerminalSession.fromKept`).
        public var kept: Bool
        /// The run of the Mac's daemon the list that gave `surface` is from (`DaemonTree.generation`);
        /// nil for a kept place and for a list that names none (an older Mac).
        public var generation: String? = nil
    }

    /// Where the tab `tabID` of a Mac is. With the Mac's list (`tree`), only what the list says:
    /// a tab it does not name has no place, whatever was kept. Before the list came in this run
    /// (`tree` nil), what the phone kept of that account's tab on that Mac, if anything.
    public func place(tabID: String, account: String, macID: String, tree: DaemonTree?) -> Place? {
        if let tree {
            guard let surface = tree.surfaces[tabID] else { return nil }
            return Place(surface: surface, terminalID: tree.terminals[tabID].map { $0.resourceID ?? $0.id },
                         tabResourceID: tree.terminalTabs[tabID], kept: false, generation: tree.generation)
        }
        guard let kept = entry(account: account, macID: macID, tabID: tabID),
              let surface = DaemonTree.surface(tabID: tabID) else { return nil }
        return Place(surface: surface, terminalID: kept.terminal, tabResourceID: kept.terminal == nil ? kept.tabResource : nil, kept: true)
    }

    /// A session was made at `place`: a tab the list named is kept for the next launch.
    public func opened(_ place: Place, tabID: String, account: String, macID: String, tree: DaemonTree?) {
        guard !place.kept else { return }
        note(account: account, macID: macID, tabID: tabID, terminalID: place.terminalID, tabResourceID: place.tabResourceID,
             directory: tree?.directories[tabID])
    }

    /// The Mac's whole list came: each session made from what was kept (`fromKept`) hears what
    /// the list says of its tab, and what is kept follows the list. A tab the list does not name
    /// is forgotten and its session is told nothing: it stays unattached unless the Mac had
    /// confirmed it, and goes with its page as any closed tab's does.
    @MainActor
    public func listed(_ tree: DaemonTree, account: String, macID: String, sessions: [(tabID: String, session: DaemonTerminalSession)]) {
        for (tabID, session) in sessions where session.fromKept {
            let listed = tree.terminals[tabID].map { $0.resourceID ?? $0.id }
            // A list that names no terminal (the second slim row) names the tab instead.
            let tab = listed == nil ? tree.terminalTabs[tabID] : nil
            guard tree.surfaces[tabID] != nil, listed != nil || tab != nil else {
                forget(account: account, macID: macID, tabID: tabID)
                if tree.surfaces[tabID] != nil { session.listed(terminalID: nil, generation: tree.generation) }
                continue
            }
            note(account: account, macID: macID, tabID: tabID, terminalID: listed, tabResourceID: tab, directory: tree.directories[tabID])
            session.listed(terminalID: listed, tabResourceID: tab, generation: tree.generation)
        }
    }

    private func loaded() -> [Entry] {
        if let entries { return entries }
        let all = read()
        entries = all
        return all
    }

    /// JSON under `key` in `defaults`.
    public convenience init(defaults: UserDefaults, key: String = "cmuxMobile.keptTerminals") {
        self.init(
            load: { defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? [] },
            save: { entries in
                if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: key) }
            }
        )
    }

    /// The app's store: survives relaunches.
    public static let standard = KeptTerminals(defaults: .standard)

    public static func inMemory(_ initial: [Entry] = []) -> KeptTerminals {
        let box = Box(initial)
        return KeptTerminals(load: { box.value }, save: { box.value = $0 })
    }

    private final class Box: @unchecked Sendable {
        var value: [Entry]
        init(_ value: [Entry]) { self.value = value }
    }
}
