public import AppKit
import CmuxAgentBrands
public import CmuxNextActions
public import CmuxNextAgentActivity
public import CmuxNextBridge
public import CmuxNextDaemon
public import CmuxNextDesign
public import CmuxNextSidebar
public import Foundation
import os

/// The chats the Priority view ranks (every lane of this Mac's acpmux and the Chief home's, and
/// every agent chat on the other machines the app shows: ``SidebarPriorityMachine``) and what a
/// row does to one: mark read, pin, snooze, archive. One per app: the registered row
/// actions write through it, so a hover button, the row's menu and the palette change the same
/// marks (`AgentPriorityMarks`). Each returns false when no store lists the chat.
@MainActor
public final class AgentPriorityChats {
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "sidebar.priority")

    /// The machines the rows name, read inside an observation scope.
    public struct Machines {
        /// The other machines whose daemon trees list agent chats.
        public var remote: @MainActor () -> [SidebarPriorityMachine]
        /// The display name of the machine an acpmux peer is; nil when none matches (the row
        /// then shows the peer's name).
        public var peer: @MainActor (String) -> String?
        public var peerID: @MainActor (String) -> String?
        /// This Mac's tag: its name while `sidebar.showLocalMachine` is on, else nil.
        public var local: @MainActor () -> String?
        /// This Mac's stable machine identity, used to keep duplicate session ids separate.
        public var localID: @MainActor () -> String?
        /// A tab this Mac's app already shows for a session, optionally on the named machine.
        public var localTab: @MainActor (String, String?) -> String?

        public init(remote: @escaping @MainActor () -> [SidebarPriorityMachine], peer: @escaping @MainActor (String) -> String?,
                    local: @escaping @MainActor () -> String?, localID: @escaping @MainActor () -> String? = { nil },
                    peerID: @escaping @MainActor (String) -> String? = { _ in nil },
                    localTab: @escaping @MainActor (String, String?) -> String? = { _, _ in nil }) {
            self.remote = remote
            self.peer = peer
            self.peerID = peerID
            self.local = local
            self.localID = localID
            self.localTab = localTab
        }

        /// No other machine, every peer by its own name, this Mac untagged.
        public static var none: Self { Self(remote: { [] }, peer: { _ in nil }, local: { nil }, localID: { nil }, localTab: { _, _ in nil }) }
    }

    public let marks: AgentPriorityMarks
    public let stores: [AgentLaneStore]
    /// Set by the App once its machines exist (the app's chats outlive no window).
    public var machines: Machines
    /// The sessions open tabs show, by session (the Priority view's `isOpened`); the App gives it its tabs.
    public let openedSessions = AgentOpenedSessions()
    private let ranking = AgentPriorityRanking()
    /// `_acpmux/archive` for a session on the acpmux socket at the first argument.
    private let archiveRequest: @Sendable (_ socketPath: String, _ sessionId: String) async throws -> Void
    /// `_acpmux/archive {archived: false}`: an archive's Undo (toasts v2). Nil: Undo only shows the row again here.
    private let unarchiveRequest: (@Sendable (_ socketPath: String, _ sessionId: String) async throws -> Void)?
    /// Whether a chat's pull request checks fail (Red CI), by default the session tree feed's answer.
    private let checksFailing: @MainActor (AgentActivityLane) -> Bool

    /// The chats acpmux reports archived (the Archived fold's rows), by default the app's turn store's.
    public let archivedChats: AgentTurnStateStore.ArchivedChats

    public init(marks: AgentPriorityMarks = .shared, stores: [AgentLaneStore] = [.shared, .chief], machines: Machines = .none,
                checksFailing: (@MainActor (AgentActivityLane) -> Bool)? = nil,
                archivedChats: AgentTurnStateStore.ArchivedChats? = nil,
                archive: @escaping @Sendable (_ socketPath: String, _ sessionId: String) async throws -> Void,
                unarchive: (@Sendable (_ socketPath: String, _ sessionId: String) async throws -> Void)? = nil) {
        self.marks = marks
        self.stores = stores
        self.machines = machines
        self.checksFailing = checksFailing ?? { SidebarSessionTreeFeed.shared.checksFailing($0) }
        self.archivedChats = archivedChats ?? AgentTurnStateStore.shared.archivedChats
        self.archiveRequest = archive
        self.unarchiveRequest = unarchive
    }

    /// The chats as they are now, built once for everything that reads them at one change (the
    /// rows, the next wake, the prune): every lane, each one's machine tag, the Red CI ones and
    /// the other machines they came from.
    public struct Snapshot {
        public let lanes: [AgentActivityLane]
        let tags: [String: String]
        /// The stable machine that supplied each retained lane; absent for compatibility fixtures without ids.
        let origins: [String: String]
        public let failingChecks: Set<String>
        let machines: [SidebarPriorityMachine]
    }

    /// Every lane of every store, then of every other machine's tree, this Mac's first when an id
    /// repeats (a peer's chat that its machine's tree shows too), and each one's machine tag.
    public func snapshot() -> Snapshot {
        let localTag = machines.local()
        let localID = machines.localID()
        let remote = machines.remote()
        let totalLocal = stores.reduce(0) { $0 + $1.lanes.count }
        let needsSeen = stores.count > 1 || !remote.isEmpty
        var seen = Set<String>()
        if needsSeen { seen.reserveCapacity(totalLocal) }
        var lanes: [AgentActivityLane] = []
        lanes.reserveCapacity(totalLocal)
        var tags: [String: String] = [:]
        tags.reserveCapacity(totalLocal)
        var origins: [String: String] = [:]
        if localID != nil || !remote.isEmpty { origins.reserveCapacity(totalLocal) }
        var peers: [String: String] = [:]
        var failing = Set<String>()
        for store in stores {
            let storeLanes = store.lanes.values.sorted { $0.id < $1.id }
            for lane in storeLanes {
                if needsSeen, !seen.insert(lane.id).inserted { continue }
                lanes.append(lane)
                tags[lane.id] = lane.peer.map { machines.peer($0) ?? $0 } ?? localTag
                if let peer = lane.peer { peers[lane.id] = machines.peerID(peer) }
                if let localID { origins[lane.id] = localID }
                if checksFailing(lane) { failing.insert(lane.id) }
            }
        }
        for machine in remote {
            for lane in machine.lanes() {
                if !seen.insert(lane.id).inserted {
                    if let owner = peers[lane.id], owner == machine.machineID { origins[lane.id] = owner }
                    continue
                }
                lanes.append(lane)
                tags[lane.id] = machine.name ?? localTag
                if let machineID = machine.machineID { origins[lane.id] = machineID }
            }
        }
        return Snapshot(lanes: lanes, tags: tags, origins: origins, failingChecks: failing, machines: remote)
    }

    /// Every chat the view ranks.
    public var lanes: [AgentActivityLane] { snapshot().lanes }

    /// Every watched store and every other machine's tree is live: `lanes` is every chat, not a
    /// gap, so a chat missing from it may lose its marks.
    public var complete: Bool { complete(machines.remote()) }

    /// `complete` for the machines a `Snapshot` came from.
    public func complete(_ snapshot: Snapshot) -> Bool { complete(snapshot.machines) }

    private func complete(_ remote: [SidebarPriorityMachine]) -> Bool {
        stores.allSatisfy { $0.live || $0.socketPath == nil } && remote.allSatisfy(\.live)
    }

    public func lane(_ id: String) -> AgentActivityLane? {
        stores.lazy.compactMap { $0.lanes[id] }.first ?? lanes.first { $0.id == id }
    }

    /// The id of the tab that shows the chat on the other machine whose row it is (the first
    /// machine whose tree shows it, as `snapshot` takes it); nil when no machine's tree does.
    public func remoteTab(showing id: String) -> String? {
        machines.remote().lazy.compactMap { $0.tab(showing: id) }.first
    }

    /// The tab to reveal for a retained row, restricted to that row's machine when known.
    public func openTarget(for id: String) -> (tab: String, machine: String?)? {
        let built = snapshot()
        let machine = built.origins[id]
        if let tab = machines.localTab(id, machine) { return (tab, machine) }
        for source in built.machines where machine == nil || source.machineID == machine {
            if let tab = source.tab(showing: id) { return (tab, source.machineID) }
        }
        return nil
    }

    /// The chats with a pull request whose checks fail (Red CI). Only this Mac's and the Chief
    /// home's: the session tree reads pull requests from a lane's folder and opened URLs, which
    /// another machine's chat tab does not carry, so a remote row is never Red CI.
    public var failingChecks: Set<String> {
        var failing = Set<String>()
        if stores.count == 1, let only = stores.first {
            for lane in only.lanes.values where checksFailing(lane) { failing.insert(lane.id) }
            return failing
        }
        var seen = Set<String>()
        for store in stores {
            for lane in store.lanes.values where seen.insert(lane.id).inserted && checksFailing(lane) {
                failing.insert(lane.id)
            }
        }
        return failing
    }

    /// The rows as the Priority view ranks them now, Red CI included and each named by its
    /// machine, so a row's menu and the palette read the state the row shows.
    public func entries(now: Date = Date()) -> [SidebarPriorityEntry] {
        entries(snapshot(), now: now)
    }

    /// The rows of `snapshot`.
    public func entries(_ snapshot: Snapshot, now: Date = Date()) -> [SidebarPriorityEntry] {
        // A chat acpmux reports archived (from the chat menu, another window or the CLI) lists in the
        // Archived fold, not among the ranked rows.
        let archived = archivedChats
        let lanes = archived.count == 0 ? snapshot.lanes : snapshot.lanes.filter { !archived.contains($0.id) }
        return ranking.entries(lanes, marks: marks.state, now: now, failingChecks: snapshot.failingChecks) { snapshot.tags[$0.id] }
    }

    /// The chats waiting for the person, in the order Go to Next Agent Needing Input visits them
    /// (``AgentPriorityRanking/needingInput(_:marks:now:)``). Reads each store's waiting index
    /// (``AgentLaneStore/waiting``) and the other machines' tabs with an unread question, never
    /// every lane's row: this runs on the action's own turn and for the menu bar's count. A
    /// session an earlier store lists is that store's, as in ``snapshot()``.
    public func needingInput(now: Date = Date()) -> [AgentActivityLane] {
        var waiting: [AgentActivityLane] = []
        var seen = Set<String>()
        for (index, store) in stores.enumerated() {
            let lanes = store.lanes
            for id in store.waiting.sorted() where !stores[..<index].contains(where: { $0.lanes[id] != nil }) {
                if let lane = lanes[id], seen.insert(id).inserted { waiting.append(lane) }
            }
        }
        for machine in machines.remote() {
            for lane in machine.waitingLanes() where seen.insert(lane.id).inserted
                && !stores.contains(where: { $0.lanes[lane.id] != nil }) {
                waiting.append(lane)
            }
        }
        return AgentPriorityRanking.needingInput(waiting, marks: marks.state, now: now)
    }

    /// The menu bar's Unread chats (``AgentPriorityRanking/unread(_:marks:now:)``), from each
    /// store's unread index (``AgentLaneStore/unread``), never every lane: this runs each time the
    /// menu opens. This Mac's and the Chief home's chats only; the other machines' trees keep no
    /// unread index.
    public func unread(now: Date = Date()) -> [AgentActivityLane] {
        AgentPriorityRanking.unread(indexed(\.unread), marks: marks.state, now: now)
    }

    /// The menu bar's Running chats (``AgentPriorityRanking/running(_:marks:now:)``), from each
    /// store's working index (``AgentLaneStore/working``), as ``unread(now:)`` reads.
    public func running(now: Date = Date()) -> [AgentActivityLane] {
        AgentPriorityRanking.running(indexed(\.working), marks: marks.state, now: now)
    }

    /// ``unread(now:)`` and ``running(now:)`` as the menu bar's rows: the sidebar's title and
    /// harness, the chat's workspace by name (`workspaceName`, by workspace id) and its folder.
    public func menuBarChats(running: Bool, workspaceName: (String) -> String? = { _ in nil }) -> [MenuBarMenuState.Chat] {
        (running ? self.running() : unread()).map { menuBarChat($0, workspaceName: workspaceName) }
    }

    /// ``menuBarChats(running:workspaceName:)`` with each chat's workspace named as `store`'s
    /// sidebar names it (none for Home).
    public func menuBarChats(running: Bool, store: DaemonStore) -> [MenuBarMenuState.Chat] {
        menuBarChats(running: running) { AgentChatTabTitle.workspaceName(store.workspace(id: $0)) }
    }

    /// One lane as a menu bar chat (``menuBarChats(running:workspaceName:)``).
    public func menuBarChat(_ lane: AgentActivityLane, workspaceName: (String) -> String?) -> MenuBarMenuState.Chat {
        MenuBarMenuState.Chat(id: lane.id, title: lane.title, harness: lane.harness,
                              workspace: lane.workspaceID.flatMap(workspaceName), project: lane.project)
    }

    /// A menu bar chat row's harness mark (the sidebar's), the sidebar's person mark for an unknown harness.
    public static func menuBarImage(harness: String?) -> NSImage? {
        let side = NSFont.menuFont(ofSize: 0).pointSize + 2
        if let brand = AgentBrandCatalog.brand(for: harness), let image = AgentBrandCatalog.templateImage(brand: brand.rawValue, size: side) {
            return image
        }
        let image = NSImage(systemSymbolName: "person.crop.circle", accessibilityDescription: harness)
        image?.isTemplate = true
        return image
    }

    /// The lanes of each store's `index`, a session an earlier store lists being that store's.
    private func indexed(_ index: KeyPath<AgentLaneStore, Set<String>>) -> [AgentActivityLane] {
        var out: [AgentActivityLane] = []
        var seen = Set<String>()
        for (position, store) in stores.enumerated() {
            let lanes = store.lanes
            for id in store[keyPath: index] where !stores[..<position].contains(where: { $0.lanes[id] != nil }) {
                if let lane = lanes[id], seen.insert(id).inserted { out.append(lane) }
            }
        }
        return out
    }

    /// Hides the chat here at once, then archives it in the acpmux that reports it (this Mac's or
    /// the Chief home's; another machine's chat has no socket here and is not archived). A refusal (a peer's chat this acpmux does not own, a dropped socket)
    /// shows the chat again.
    /// The Archived fold lists it at once too (acpmux's next push confirms it).
    @discardableResult
    public func archive(_ id: String) -> Bool {
        guard let store = stores.first(where: { $0.lanes[id] != nil }), let socketPath = store.socketPath,
              let lane = store.lanes[id] else { return false }
        marks.archive(id)
        let listed = archivedChats.byID[id]
        if listed == nil {
            archivedChats.set(id, AgentTurnStateStore.ArchivedChat(id: id, title: lane.title, cwd: lane.cwd,
                                                                   archivedAtMs: UInt64(max(0, Date().timeIntervalSince1970 * 1000))))
        }
        let archive = archiveRequest, marks = marks, archived = archivedChats
        // task-owner: one archive request; ends when acpmux answers or its deadline passes
        Task {
            do { try await archive(socketPath, id) } catch {
                Self.logger.error("priority archive failed: \(String(describing: error), privacy: .public)")
                marks.unarchive(id)
                if listed == nil { archived.set(id, nil) }
            }
        }
        return true
    }

    /// Whether the chat is archived: acpmux reports it so, or a row's Archive just hid it.
    public func isArchived(_ id: String) -> Bool {
        archivedChats.contains(id) || marks.state.archived.contains(id)
    }

    /// The Archived fold's rows: the `limit` newest archives, each with its folder's name.
    public func archivedEntries(limit: Int) -> [SidebarArchivedChat] {
        archivedChats.newest(limit: limit).map { chat in
            let folder = chat.cwd.map { ($0 as NSString).lastPathComponent }.flatMap { $0.isEmpty || $0 == "/" ? nil : $0 }
            return SidebarArchivedChat(id: chat.id, title: chat.title, project: folder,
                                       archivedAt: chat.archivedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) })
        }
    }

    /// Restore: the chat leaves the Archived fold at once and lists again (its Priority mark goes too),
    /// then acpmux drops its `archived` tag: in the acpmux whose lanes list it, else in each watched one
    /// in turn until one knows the session. A refusal from all of them lists it under Archived again.
    /// False when the chat is not archived.
    @discardableResult
    public func restore(_ id: String) -> Bool {
        guard isArchived(id) else { return false }
        let listed = archivedChats.byID[id]
        let wasMarked = marks.state.archived.contains(id)
        marks.unarchive(id)
        archivedChats.set(id, nil)
        let owner = stores.first(where: { $0.lanes[id] != nil })?.socketPath
        let sockets = owner.map { [$0] } ?? stores.compactMap(\.socketPath)
        guard !sockets.isEmpty else { return true }
        guard let restore = unarchiveRequest else { return true }
        let marks = marks, archived = archivedChats
        // task-owner: one restore request per watched acpmux at most; ends when one answers or each deadline passes
        Task {
            var lastError: (any Error)?
            for socket in sockets {
                do { try await restore(socket, id); return } catch { lastError = error }
            }
            Self.logger.error("priority restore failed: \(String(describing: lastError), privacy: .public)")
            if wasMarked { marks.archive(id) }
            if let listed, archived.byID[id] == nil { archived.set(id, listed) }
        }
        return true
    }

    /// An archived chat's Undo toast (toasts v2).
    public static let archivedToastID = "chat-archived"

    /// ``archive(_:)`` with an Undo toast (toasts v2, Leo: "closing a tab or workspace, or archiving a session, shows a
    /// one-line toast with an inline Undo"): `message(title)` in `window`; Undo is ``unarchive(_:socketPath:)``.
    @discardableResult
    public func archive(_ id: String, undo toasts: CmuxToastCenter, in window: NSWindow?, message: (String) -> String) -> Bool {
        // Read before the archive hides the row: its title, and its acpmux (whose lists may drop the chat).
        let title = entry(id)?.title ?? id
        guard let socketPath = socketPath(of: id), archive(id) else { return false }
        toasts.showUndo(message(title), id: Self.archivedToastID, in: window) { [weak self] in self?.unarchive(id, socketPath: socketPath) }
        return true
    }

    /// The socket of the acpmux that reports the chat (this Mac's or the Chief home's); nil for another machine's.
    public func socketPath(of id: String) -> String? {
        stores.first(where: { $0.lanes[id] != nil })?.socketPath
    }

    /// An archive's Undo (toasts v2): the row shows again here at once, as a refused archive's does, and the acpmux at
    /// `socketPath` (read before the archive: its lists may have dropped the chat since) lists it again
    /// (`_acpmux/archive {archived: false}`).
    public func unarchive(_ id: String, socketPath: String) {
        marks.unarchive(id)
        archivedChats.set(id, nil)
        guard let unarchive = unarchiveRequest else { return }
        // task-owner: one unarchive request; ends when acpmux answers or its deadline passes
        Task {
            do { try await unarchive(socketPath, id) } catch {
                Self.logger.error("priority unarchive failed: \(String(describing: error), privacy: .public)")
            }
        }
    }
}
