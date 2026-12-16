import Foundation

/// One agent chat the Mac's acpmux knows (`_acpmux/sessions`), as the Chats list shows it.
public struct AgentChatListing: Identifiable, Hashable, Sendable {
    /// acpmux's session id.
    public var id: String
    /// The chat's title, nil before it has one (the list then says "New chat", as the Mac does).
    public var title: String?
    /// The harness id (`claude`, `codex`), what a tab of it names.
    public var harness: String
    /// The chat's folder on the Mac (absolute).
    public var cwd: String
    /// acpmux's status: `idle`, `ready`, `running`, `waiting`, `disconnected` or `closed`.
    public var status: String
    public var updatedAt: Date?
    /// Archived on the Mac (the `archived` tag): the lists hide it until it is unarchived.
    public var archived: Bool
    /// The last prompt, for search and the row's second line.
    public var lastPrompt: String?

    public init(id: String, title: String?, harness: String, cwd: String, status: String, updatedAt: Date?,
                archived: Bool, lastPrompt: String? = nil) {
        self.id = id
        self.title = title
        self.harness = harness
        self.cwd = cwd
        self.status = status
        self.updatedAt = updatedAt
        self.archived = archived
        self.lastPrompt = lastPrompt
    }

    /// The title the list shows (the Mac's `handlers.agentChats.untitled`).
    public var displayTitle: String {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "New chat" : trimmed
    }

    /// Working now, or waiting on the person.
    public var isActive: Bool { status == "running" || status == "waiting" }
}

/// One page of the Mac's chats, newest first, and the cursor of the next page (nil: the end).
public struct AgentChatPage: Hashable, Sendable {
    public var chats: [AgentChatListing]
    public var nextCursor: String?

    public init(chats: [AgentChatListing], nextCursor: String?) {
        self.chats = chats
        self.nextCursor = nextCursor
    }
}

/// Which chats the list shows: the Mac's lists (archived hidden), or its archived ones.
public enum AgentChatScope: String, CaseIterable, Hashable, Sendable {
    case chats = "Chats"
    case archived = "Archived"
}

extension AgentChatListing {
    /// The chats of `scope` that match `query`, in the given (newest first) order. A query
    /// matches the title, the folder, the agent and the last prompt, as the Mac's chats page
    /// searches title, folder and harness; every word must match (case and accents ignored).
    public static func filter(_ chats: [AgentChatListing], scope: AgentChatScope, query: String) -> [AgentChatListing] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        return chats.filter { chat in
            guard chat.archived == (scope == .archived) else { return false }
            guard !words.isEmpty else { return true }
            let haystack = [chat.displayTitle, chat.cwd, chat.harness, chat.lastPrompt ?? ""].joined(separator: "\n")
            return words.allSatisfy { haystack.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }
}

/// A chat's state as the Mac's acpmux last told this phone (no request): what a row shown takes
/// in place while the Chats list is open (``AgentChatsBackend/liveAgentChat(_:on:)``).
public struct AgentChatLive: Hashable, Sendable {
    public var id: String
    public var title: String?
    public var status: String
    public var updatedAt: Date?
    public var lastPrompt: String?
    public var archived: Bool
    /// One of this Mac's own chats, not a peer's (another machine's): only those are listed.
    public var local: Bool

    public init(id: String, title: String?, status: String, updatedAt: Date?, lastPrompt: String?, archived: Bool, local: Bool) {
        self.id = id
        self.title = title
        self.status = status
        self.updatedAt = updatedAt
        self.lastPrompt = lastPrompt
        self.archived = archived
        self.local = local
    }
}

/// What the phone already holds of a Mac's chat list on this connection
/// (``AgentChatsBackend/heldAgentChats(on:)``): the list it follows for the Feed and the workspace
/// rows, current to the Mac's last word.
public struct AgentChatsHeld: Hashable, Sendable {
    /// The newest chats held, in the Mac's list order (newest first), at most a page of them.
    public var chats: [AgentChatListing]
    /// The phone holds every chat of the Mac: one it does not hold is gone.
    public var complete: Bool

    public init(chats: [AgentChatListing], complete: Bool) {
        self.chats = chats
        self.complete = complete
    }
}

/// Which chats the Mac told this phone about since a revision
/// (``AgentChatsBackend/agentChatChanges(on:since:)``).
public struct AgentChatChanges: Hashable, Sendable {
    /// The revision these changes run to: the next call passes it.
    public var revision: Int
    /// The chats told changed, by id. Nil: the backend can't say which (a page of the list landed,
    /// or more changed than it keeps), so every row shown takes its state again.
    public var ids: Set<String>?

    public init(revision: Int, ids: Set<String>?) {
        self.revision = revision
        self.ids = ids
    }
}

extension AgentChatListing {
    /// This chat with the state the Mac told live; its place in the list stays.
    public func applying(_ live: AgentChatLive) -> AgentChatListing {
        var chat = self
        chat.title = live.title
        chat.status = live.status
        chat.updatedAt = live.updatedAt ?? updatedAt
        chat.lastPrompt = live.lastPrompt
        chat.archived = live.archived
        return chat
    }
}

/// The Mac's agent chats on a phone: the Chats list (Search Agent Chats), opening one in a
/// tab or a new workspace (Open Agent Session in Tab / in New Workspace), Archive and
/// Unarchive, and Open Chat Folder in Terminal.
@MainActor
public protocol AgentChatsBackend: AnyObject {
    /// Whether the Mac's chats can be listed now (linked, acpmux ready).
    func canListAgentChats(on macID: String) -> Bool
    /// The Mac's chats as the phone already holds them on this connection, or nil when it holds
    /// no list that is current (not connected, a list read under way). The Chats list starts from
    /// these and never from rows older than them: what the phone has learned is what it shows.
    func heldAgentChats(on macID: String) -> AgentChatsHeld?
    /// A page of the Mac's chats, newest first (`cursor`: a previous page's `nextCursor`).
    func agentChats(on macID: String, cursor: String?) async throws -> AgentChatPage
    /// The chat as a tab of `workspace`: the tab already showing it there, else a new one in
    /// the workspace's active pane. Returns the tab once the Mac lists it.
    func openAgentChat(_ chat: AgentChatListing, in workspace: Workspace) async throws -> WorkspaceTab
    /// A new workspace whose only tab is the chat. Returns it once the Mac lists it.
    func openAgentChatInNewWorkspace(_ chat: AgentChatListing, on macID: String) async throws -> Workspace
    /// Archive (true) or Unarchive (false) on the Mac; returns the chat as the Mac has it now.
    func setAgentChatArchived(_ chat: AgentChatListing, archived: Bool, on macID: String) async throws -> AgentChatListing
    /// Open Chat Folder in Terminal: a new terminal tab beside the chat's tab, in the chat's
    /// folder. Returns it once the Mac lists it.
    func openChatFolderInTerminal(_ tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab
    /// Stop: the chat's running turn stops (`session/cancel`). acpmux refuses a chat the Mac
    /// started (only its owner stops it); that refusal is thrown.
    func stopAgentChat(_ chat: AgentChatListing, on macID: String) async throws
    /// Launch Claude Teams or Launch Codex Teams: a new terminal tab beside `tab` (else in the
    /// workspace's first pane), in `folder`, that runs the team's line. Returns it once the
    /// Mac lists it.
    func launchAgentTeams(_ teams: AgentTeamsLaunch, beside tab: WorkspaceTab?, folder: String?,
                          in workspace: Workspace) async throws -> WorkspaceTab
    /// Moves each time the Mac tells this phone a chat changed (no request). A view or a loop that
    /// reads it under observation hears every change; 0 from a backend told nothing live.
    func agentChatsRevision(on macID: String) -> Int
    /// The chats told changed after `revision` (a previous ``agentChatsRevision(on:)`` or
    /// ``AgentChatChanges/revision``).
    func agentChatChanges(on macID: String, since revision: Int) -> AgentChatChanges
    /// A chat's state as the Mac last told it; nil when this phone holds none.
    func liveAgentChat(_ id: String, on macID: String) -> AgentChatLive?
}

extension AgentChatsBackend {
    public func agentChatsRevision(on macID: String) -> Int { 0 }
    public func agentChatChanges(on macID: String, since revision: Int) -> AgentChatChanges {
        AgentChatChanges(revision: revision, ids: [])
    }
    public func liveAgentChat(_ id: String, on macID: String) -> AgentChatLive? { nil }
}

/// One of the Mac's acpmux chats as Toggle Terminal and Chat pairs it with a terminal: the harness
/// session it shows (`agentSessionId`) and whether it only watches it (`watching`, View Only).
public struct TerminalChatListing: Hashable, Sendable {
    public var sessionID: String
    public var harness: String
    public var agentSessionID: String?
    public var watching: Bool
    public var status: String

    public init(sessionID: String, harness: String, agentSessionID: String?, watching: Bool, status: String) {
        self.sessionID = sessionID
        self.harness = harness
        self.agentSessionID = agentSessionID
        self.watching = watching
        self.status = status
    }
}

/// What asking the Mac for a View Only chat of a terminal's session gave.
public enum TerminalChatOpen: Hashable, Sendable {
    /// The acpmux session that shows it now.
    case chat(String)
    /// The Mac's acpmux makes no such chat for a phone (`remote.adopt_refused`).
    case refused
}

/// Toggle Terminal and Chat: the chats of the Mac a terminal's session pairs with, and the
/// View Only chat the Mac's Toggle opens (acpmux adopt with `watch: true`).
@MainActor
public protocol TerminalChatBackend: TerminalChatKeeping {
    /// The Mac's own acpmux chats now (no request; empty when its acpmux is not connected).
    func terminalChatListings(on macID: String) -> [TerminalChatListing]
    /// `session/new` with `_meta.acpmux.adopt {harness, agentSessionId, watch: true}`, as the
    /// Mac's Toggle Terminal and Chat sends it, in the folder of terminal tab `terminalTabID`.
    func openTerminalChat(harness: String, session: String, terminalTabID: String, on macID: String) async throws -> TerminalChatOpen
    /// Every chat of the Mac is in `terminalChatListings` (its whole list was read on this
    /// connection): a kept chat missing from it is gone.
    func terminalChatListedWhole(on macID: String) -> Bool
}

extension TerminalChatBackend {
    public func terminalChatListedWhole(on macID: String) -> Bool { false }
}

/// What this phone keeps of Toggle Terminal and Chat on disk, per account and Mac, so a relaunch
/// with the Mac out of reach opens a terminal on its chat's kept turns and each tab on the face
/// the person left it on (sign-out deletes it). The live backend keeps it in `KeptTerminalChats`;
/// mock mode is given the same file.
@MainActor
public protocol TerminalChatKeeping: AnyObject {
    /// The chat this phone kept as terminal `harness` `session`'s on `macID`.
    func keptTerminalChat(harness: String, session: String, on macID: String) -> String?
    /// Keeps `chat` as the session's chat; nil forgets it.
    func keepTerminalChat(_ chat: String?, harness: String, session: String, on macID: String)
    /// The face the person last chose for tab `tabID` on `macID`: true chat, false terminal.
    func keptTerminalChatFace(tabID: String, on macID: String) -> Bool?
    /// Keeps the face the person chose for tab `tabID`.
    func keepTerminalChatFace(_ showsChat: Bool, tabID: String, on macID: String)
    /// The kept pairings were read from disk: until then `keptTerminalChat` answers nil for a
    /// pairing that is kept.
    var keptTerminalChatsLoaded: Bool { get }
    /// Returns once the kept pairings are read (the read runs off the main thread).
    func loadKeptTerminalChats() async
}

extension TerminalChatKeeping {
    public func keptTerminalChat(harness: String, session: String, on macID: String) -> String? { nil }
    public func keepTerminalChat(_ chat: String?, harness: String, session: String, on macID: String) {}
    public func keptTerminalChatFace(tabID: String, on macID: String) -> Bool? { nil }
    public func keepTerminalChatFace(_ showsChat: Bool, tabID: String, on macID: String) {}
    public var keptTerminalChatsLoaded: Bool { true }
    public func loadKeptTerminalChats() async {}
}

extension AgentChatsBackend {
    public func launchAgentTeams(_ teams: AgentTeamsLaunch, beside tab: WorkspaceTab?, folder: String?,
                                 in workspace: Workspace) async throws -> WorkspaceTab {
        throw WorkspaceCreationError(String(localized: "This Mac can't open a terminal from iPhone.", bundle: .module), isForPerson: true)
    }
}

/// The Mac's Launch Claude Teams and Launch Codex Teams (CmuxNextApp `AgentTeamsLaunch`): the
/// line each types into a new terminal. The variable is a prefix of the one command, so it
/// never stays in the shell.
public enum AgentTeamsLaunch: String, CaseIterable, Hashable, Sendable {
    case claude
    case codex

    public var title: String {
        switch self {
        case .claude: String(localized: "Launch Claude Teams", bundle: .module)
        case .codex: String(localized: "Launch Codex Teams", bundle: .module)
        }
    }

    public var systemImage: String {
        switch self {
        // The agent's own logo (`WorkspaceTab.agentMark`), as its tabs show.
        case .claude: "cmux.agent.claude"
        case .codex: "cmux.agent.codex"
        }
    }

    public var line: String {
        switch self {
        case .claude: "CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1 claude --teammate-mode in-process\n"
        case .codex: "codex -c features.multi_agent=true\n"
        }
    }
}

/// acpmux kept a chat running because it was started on the Mac (only its owner stops it,
/// `remote.session_cancel_ownership`); `message` is acpmux's.
public struct AgentChatOwnedByMac: Error, LocalizedError, Hashable, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// What Stop All Agents did: the chats it stopped, those acpmux kept running (started on the
/// Mac, which only the Mac stops) with its reason, and those it couldn't reach.
public struct AgentChatsStopResult: Hashable, Sendable {
    public var stopped: [AgentChatListing]
    public var refused: [AgentChatListing]
    public var reason: String?
    public var failed: [AgentChatListing] = []
    public var failure: String?

    public init(stopped: [AgentChatListing], refused: [AgentChatListing], reason: String?) {
        self.stopped = stopped
        self.refused = refused
        self.reason = reason
    }

    /// The toast's line, in the Mac's wording ("Stopped 2 agents").
    public var summary: String {
        var parts = [stopped.count == 1 ? "Stopped 1 agent." : "Stopped \(stopped.count) agents."]
        if !refused.isEmpty {
            parts.append(refused.count == 1 ? "1 started on the Mac keeps running: stop it on the Mac."
                                            : "\(refused.count) started on the Mac keep running: stop them on the Mac.")
        }
        if !failed.isEmpty { parts.append(failed.count == 1 ? "Couldn't stop 1." : "Couldn't stop \(failed.count).") }
        return parts.joined(separator: " ")
    }

    /// The alert's detail: why one was kept, or why one couldn't be stopped.
    public var detail: String? { reason ?? failure }
}

extension AgentChatsBackend {
    /// Stop All Agents (the Mac's `home.stopAllAgents`): every working chat of the list, one
    /// `session/cancel` each, in order. A refused one stays running and is counted.
    public func stopAll(_ chats: [AgentChatListing], on macID: String) async -> AgentChatsStopResult {
        var result = AgentChatsStopResult(stopped: [], refused: [], reason: nil)
        for chat in chats where chat.isActive && !chat.archived {
            do {
                try await stopAgentChat(chat, on: macID)
                result.stopped.append(chat)
            } catch let owned as AgentChatOwnedByMac {
                result.refused.append(chat)
                result.reason = result.reason ?? owned.message
            } catch {
                result.failed.append(chat)
                result.failure = result.failure ?? UserFacingError.message(error)
            }
        }
        return result
    }
}

extension AgentChatsBackend {
    public func heldAgentChats(on macID: String) -> AgentChatsHeld? { nil }
}

extension AgentChatsHeld {
    /// `rows` (what a Chats list shows or kept from an earlier open, newest first; empty: nothing
    /// yet) brought to what the phone holds. `keepsCursor`: the rows' next-page cursor still reads
    /// after them.
    ///
    /// The held chats take the head's place, as a first page read again does: the rows after the
    /// last held chat stay (the older pages the list had read), each with the state the phone
    /// holds for it (`live`), and one the phone does not hold goes when the phone holds every
    /// chat of the Mac (``complete``). Rows that do not reach the held head are replaced by it:
    /// what follows it is not known until the list's own read.
    public func laid(over rows: [AgentChatListing], live: (String) -> AgentChatLive?) -> (chats: [AgentChatListing], keepsCursor: Bool) {
        var ids = Set<String>()
        let head = chats.filter { ids.insert($0.id).inserted }
        guard let last = head.last else {
            // No listed chat held: every chat is gone when the phone holds them all, else nothing is said.
            return complete ? ([], false) : (rows, true)
        }
        guard let at = rows.firstIndex(where: { $0.id == last.id }) else { return (head, false) }
        let tail = rows[(at + 1)...].compactMap { row -> AgentChatListing? in
            guard !ids.contains(row.id) else { return nil }
            guard let state = live(row.id) else { return complete ? nil : row }
            // A state older than the row's never takes a row back.
            if let was = row.updatedAt, let told = state.updatedAt, told < was { return row }
            return row.applying(state)
        }
        return (head + tail, true)
    }
}
