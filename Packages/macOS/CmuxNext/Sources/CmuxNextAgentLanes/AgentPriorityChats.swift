public import AppKit
import CmuxAgentBrands
public import CmuxNextActions
public import CmuxNextAgentActivity
public import CmuxNextBridge
public import CmuxNextDesign
import CmuxNextHomeModel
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
        /// This Mac's tag: its name while `sidebar.showLocalMachine` is on, else nil.
        public var local: @MainActor () -> String?

        public init(remote: @escaping @MainActor () -> [SidebarPriorityMachine], peer: @escaping @MainActor (String) -> String?,
                    local: @escaping @MainActor () -> String?) {
            self.remote = remote
            self.peer = peer
            self.local = local
        }

        /// No other machine, every peer by its own name, this Mac untagged.
        public static var none: Self { Self(remote: { [] }, peer: { _ in nil }, local: { nil }) }
    }

    public let marks: AgentPriorityMarks
    public let stores: [AgentLaneStore]
    /// Set by the App once its machines exist (the app's chats outlive no window).
    public var machines: Machines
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

    /// Rust `chat_pages.priority_*`: the merge of the stores' and machines' chats, a row's move, a folder's name.
    private enum Rules {
        struct Item: Encodable {
            var id: String
            var skip = false
            var peer: String?
            var peerName: String?
        }

        struct Group: Encodable {
            var sort: Bool
            var tag: String?
            var items: [Item]
        }

        struct Merged: Decodable {
            var ids: [String]
            var tags: [String: String]
        }

        static func merge(_ groups: [Group]) -> Merged {
            struct Request: Encodable { var groups: [Group] }
            let fallback = Merged(ids: groups.first?.items.map(\.id) ?? [], tags: [:])
            return (try? HomeRules.call("chat_pages.priority_merge", Request(groups: groups))) ?? {
                assertionFailure("chat_pages.priority_merge: no reply")
                return fallback
            }()
        }

        static func move(_ order: [String], id: String, by step: Int) -> (found: Bool, order: [String]?) {
            struct Request: Encodable { var order: [String]; var id: String; var step: Int }
            struct Reply: Decodable { var found: Bool; var order: [String]? }
            guard let reply: Reply = try? HomeRules.call("chat_pages.priority_move", Request(order: order, id: id, step: step)) else {
                assertionFailure("chat_pages.priority_move: no reply")
                return (false, nil)
            }
            return (reply.found, reply.order)
        }

        static func project(_ cwd: String?) -> String? {
            struct Request: Encodable { var cwd: String? }
            struct Reply: Decodable { var name: String? }
            guard let reply: Reply = try? HomeRules.call("chat_pages.priority_project", Request(cwd: cwd)) else {
                assertionFailure("chat_pages.priority_project: no reply")
                return nil
            }
            return reply.name
        }
    }

    /// The chats as they are now, built once for everything that reads them at one change (the
    /// rows, the next wake, the prune): every lane, each one's machine tag, the Red CI ones and
    /// the other machines they came from.
    public struct Snapshot {
        public let lanes: [AgentActivityLane]
        let tags: [String: String]
        public let failingChecks: Set<String>
        let machines: [SidebarPriorityMachine]
    }

    /// Every lane of every store, then of every other machine's tree, this Mac's first when an id
    /// repeats (a peer's chat that its machine's tree shows too), and each one's machine tag.
    public func snapshot() -> Snapshot {
        let localTag = machines.local()
        let remote = machines.remote()
        var byID: [String: AgentActivityLane] = [:]
        var groups = stores.map { store -> Rules.Group in
            let lanes = Array(store.lanes.values)
            for lane in lanes where byID[lane.id] == nil { byID[lane.id] = lane }
            return Rules.Group(sort: true, tag: localTag, items: lanes.map { lane in
                Rules.Item(id: lane.id, peer: lane.peer, peerName: lane.peer.flatMap { machines.peer($0) })
            })
        }
        for machine in remote {
            let lanes = machine.lanes()
            for lane in lanes where byID[lane.id] == nil { byID[lane.id] = lane }
            groups.append(Rules.Group(sort: false, tag: machine.name ?? localTag, items: lanes.map { Rules.Item(id: $0.id) }))
        }
        // Which chats, in which order and under which machine tag: Rust `chat_pages.priority_merge`.
        let merged = Rules.merge(groups)
        return Snapshot(lanes: merged.ids.compactMap { byID[$0] }, tags: merged.tags, failingChecks: failingChecks, machines: remote)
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

    /// The chats with a pull request whose checks fail (Red CI). Only this Mac's and the Chief
    /// home's: the session tree reads pull requests from a lane's folder and opened URLs, which
    /// another machine's chat tab does not carry, so a remote row is never Red CI.
    public var failingChecks: Set<String> {
        var seen = Set<String>()
        return Set(stores.flatMap { $0.lanes.values }.filter { seen.insert($0.id).inserted && checksFailing($0) }.map(\.id))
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
        var byID: [String: AgentActivityLane] = [:]
        var groups = stores.enumerated().map { index, store -> Rules.Group in
            let lanes = store.lanes
            return Rules.Group(sort: true, items: store.waiting.map { id in
                if let lane = lanes[id] { byID[id] = lane }
                return Rules.Item(id: id, skip: lanes[id] == nil || stores[..<index].contains(where: { $0.lanes[id] != nil }))
            })
        }
        for machine in machines.remote() {
            groups.append(Rules.Group(sort: false, items: machine.waitingLanes().map { lane in
                if byID[lane.id] == nil { byID[lane.id] = lane }
                return Rules.Item(id: lane.id, skip: stores.contains(where: { $0.lanes[lane.id] != nil }))
            }))
        }
        let waiting = Rules.merge(groups).ids.compactMap { byID[$0] }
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

    /// ``unread(now:)`` and ``running(now:)`` as the menu bar's rows: the sidebar's title and harness.
    public func menuBarChats(running: Bool) -> [MenuBarMenuState.Chat] {
        (running ? self.running() : unread()).map { MenuBarMenuState.Chat(id: $0.id, title: $0.title, harness: $0.harness) }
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
        var byID: [String: AgentActivityLane] = [:]
        let groups = stores.enumerated().map { position, store -> Rules.Group in
            let lanes = store.lanes
            return Rules.Group(sort: false, items: store[keyPath: index].map { id in
                if let lane = lanes[id] { byID[id] = lane }
                return Rules.Item(id: id, skip: lanes[id] == nil || stores[..<position].contains(where: { $0.lanes[id] != nil }))
            })
        }
        return Rules.merge(groups).ids.compactMap { byID[$0] }
    }

    /// The chat's row, nil when the view does not list it (archived, snoozed, idle too long).
    public func entry(_ id: String, now: Date = Date()) -> SidebarPriorityEntry? {
        entries(now: now).first { $0.id == id }
    }

    @discardableResult
    public func markRead(_ id: String) -> Bool {
        guard let lane = lane(id) else { return false }
        marks.markRead(lane)
        return true
    }

    @discardableResult
    public func togglePin(_ id: String) -> Bool {
        guard lane(id) != nil else { return false }
        marks.togglePin(id)
        return true
    }

    /// Moves the chat one place earlier (`by: -1`) or later (`by: 1`) among the rows the view shows, and keeps it
    /// there, as a drag to that place does (`AgentPriorityMarks.place`). At the first or last place it stays put.
    /// False when the view does not list the chat.
    @discardableResult
    public func move(_ id: String, by step: Int, now: Date = Date()) -> Bool {
        let moved = Rules.move(entries(now: now).map(\.id), id: id, by: step)
        if let order = moved.order { marks.place(id, in: order) }
        return moved.found
    }

    @discardableResult
    public func snooze(_ id: String, now: Date = Date()) -> Bool {
        guard let lane = lane(id) else { return false }
        marks.snooze(lane, now: now)
        return true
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
            let folder = Rules.project(chat.cwd)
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
