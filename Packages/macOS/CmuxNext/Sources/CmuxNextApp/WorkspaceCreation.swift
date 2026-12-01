import CmuxNextAgentPane
import CmuxNextDaemon
import CmuxNextTabs
import CmuxNextWorkspaceRepair
import Foundation

/// Creates a workspace and its first terminal: one request (`create-terminal-workspace-v1`), or two on an older daemon
/// (create-workspace, then create-terminal). It never leaves a half-created workspace: when a step fails (a timed-out
/// create may still commit later, cx-tzlqb; not a refused one), the key is closed.
enum WorkspaceCreation {
    /// Closes a workspace whose first terminal failed; when the close fails too, the repair keeps it
    /// (``EmptyWorkspaceRepair/withTerminal(_:createWorkspace:createTerminal:closeWorkspace:)``: it stays,
    /// empty, with the terminal error). Only while it is empty: a first tab the daemon made after its
    /// reply's deadline is the person's workspace, never closed with it.
    @MainActor private static func closeHalfCreated(_ key: WorkspaceKey, on connection: DaemonConnection) async throws {
        try await WorkspaceClose.close(key, terminals: [], on: connection, reason: .sessionEnd, ifEmpty: true)
    }

    /// Creates workspace `key` (named `name`) with its first terminal
    /// (`terminal`) on `connection`, owned by `repair` while it runs: a
    /// failure closes the workspace (its terminals with it) and the repair
    /// never fills it.
    @MainActor static func create<T>(
        _ key: WorkspaceKey,
        name: String?,
        on connection: DaemonConnection,
        repair: EmptyWorkspaceRepair, terminalFirst: Bool = true, // false: `terminal` needs the workspace before its terminal
        terminal: (WorkspaceKey) async throws -> T
    ) async throws -> T {
        // A workspace with a terminal is a new terminal (Cmd-N, R3): its create waits through late replies under its mutation id, so only the daemon's answer or the
        // connection's end can take it back, never a clock. The first terminal is the caller's (`createTerminalWaitingForStart`); a later step of `terminal` is the caller's own work.
        let one = terminalFirst ? await connection.makesWorkspace(with: NewTerminalWorkspace(key: key, name: name)) : false
        let sends = Self.sendsCreateWorkspace(terminalFirst: terminalFirst, makesWorkspaceWithTerminal: one)
        return try await repair.populating(key) {
            try await repair.withTerminal(
                key, createWorkspace: { if sends { _ = try await connection.createWorkspaceWaitingForReply(name: name, key: key) } },
                createTerminal: terminal,
                closeWorkspace: { try await closeHalfCreated($0, on: connection) }
            )
        }
    }

    /// The first terminal of new workspace `key` (Cmd-N's way for every caller of ``create(_:name:on:repair:terminal:)``):
    /// keyed and waited for through a late start, so a busy daemon never makes the workspace the person sees close
    /// (P0 2026-10-30, R3).
    static func firstTerminal(in key: WorkspaceKey, cwd: String?, on connection: DaemonConnection) async throws -> CreateTerminalResult {
        try await connection.createTerminalWaitingForStart(in: key, cwd: cwd)
    }

    /// Creates workspace `key` and its first tab from `firstTab`, which gets
    /// the created workspace (its handle, for commands that take one), owned
    /// by `repair` like ``create(_:name:on:repair:terminal:)``: a failure
    /// closes the workspace. A late create reply asks again until `giveUp`
    /// (``DaemonConnection/retryingLateReplies(_:until:_:)``).
    @MainActor static func createWithFirstTab<T>(
        _ key: WorkspaceKey,
        name: String?, nameSource: WorkspaceNameSource? = nil,
        on connection: DaemonConnection,
        repair: EmptyWorkspaceRepair,
        giveUp: ContinuousClock.Instant? = nil,
        firstTab: (WorkspaceMutationResult) async throws -> T
    ) async throws -> T {
        try await repair.populating(key) {
            var created: WorkspaceMutationResult?
            return try await repair.withTerminal(
                key, createWorkspace: { created = try await connection.createWorkspaceRetryingLateReplies(name: name, nameSource: nameSource, key: key, until: giveUp) },
                createTerminal: { _ in
                    guard let created else { throw DaemonError.notConnected }
                    return try await firstTab(created)
                },
                closeWorkspace: { try await closeHalfCreated($0, on: connection) }
            )
        }
    }

    /// Whether `spawn` opens on the New Tab page (or a first chat), not a terminal.
    static func opensPage(_ spawn: WorkspaceSpawn, on daemon: DaemonService, tabs: AgentTabStore) -> Bool {
        (spawn.opensNewTabPage || spawn.firstChat != nil || spawn.firstSession != nil) && spawn.command == nil
            && tabs.opensFirstPage(on: daemon, chat: spawn.firstChat != nil || spawn.firstSession != nil)
    }

    /// A person's new workspace on the New Tab page (`opensNewTabPage`),
    /// starting in `cwd`; nil when `spawn` gets a terminal instead (it runs a
    /// command, or `daemon` cannot host the page).
    @MainActor static func newTabPage(_ spawn: WorkspaceSpawn, _ key: WorkspaceKey, cwd: String?, on daemon: DaemonService,
                           repair: EmptyWorkspaceRepair, tabs: AgentTabStore) async throws -> String? {
        guard opensPage(spawn, on: daemon, tabs: tabs), let connection = daemon.connection else { return nil }
        return try await createWithFirstTab(key, name: spawn.name, on: connection, repair: repair) { created in
            if let session = spawn.firstSession {
                _ = try await sessionTab(session, in: created, on: daemon, tabs: tabs)
            } else {
                if let token = spawn.inputToken, spawn.firstChat == nil { tabs.firstPageTokens[created.workspace] = token }
                _ = try await tabs.openFirstPage(workspace: created.workspace, cwd: cwd, on: daemon, chat: spawn.firstChat)
            }
            return created.key.rawValue
        }
    }

    /// The refusal ``sessionTab(_:in:host:linked:mutationID:until:on:tabs:)`` would give, known before any workspace is made,
    /// asked of Rust (`workspace_creation_session_tab_refusal`): a daemon that holds no tabs, another machine's daemon
    /// (never another machine's workspace, cx-k21v), else the host's refusal on this Mac.
    @MainActor static func sessionTabRefusal(host: String?, on daemon: DaemonService, tabs: AgentTabStore) -> String? {
        let facts = SessionTabFacts(host: host, daemon: daemon, tabs: tabs)
        guard let reply = WorkspaceCreationFFI.call("session_tab_refusal", facts, as: RefusalReply.self) else {
            return tabs.holdsTabs(daemon) ? nil : RefusalStrings.agentTabsUnsupported // no answer: the plain refusal
        }
        return reply.refusal?.text
    }

    /// `session`'s chat as the first tab of `created` (the New Tab page's first chat, and
    /// `agent.openSessionWorkspace`'s only tab: no terminal beside it, Leo 2026-10-28). The record
    /// is on `host` (this Mac's acpmux, or a Chief home's `chief:<id>`); `linked` binds the tab
    /// like a `cmux://session/<id>` link (its page refuses a session the daemon does not have).
    /// Returns the tab's key.
    @MainActor static func sessionTab(_ session: String, in created: WorkspaceMutationResult, host: String? = nil, linked: Bool = false,
                           mutationID: String? = nil, until giveUp: ContinuousClock.Instant? = nil, on daemon: DaemonService,
                           tabs: AgentTabStore) async throws -> String {
        // Rust's `workspace_creation_session_tab_start`: a connection and this Mac's host, then no refusal; the record's host and origin.
        let start = WorkspaceCreationFFI.call("session_tab_start", SessionTabStartRequest(
            connected: daemon.connection != nil, facts: SessionTabFacts(host: host, daemon: daemon, tabs: tabs)), as: SessionTabStart.self)
        guard let connection = daemon.connection, let start, start.kind != "notConnected" else { throw DaemonError.notConnected }
        if start.kind == "refused" { throw AgentTabRefusal(message: start.refusal?.text ?? RefusalStrings.agentTabCreateFailed) }
        guard start.kind == "send", let recordHost = start.host, let origin = start.origin else { throw DaemonError.notConnected }
        // A chat of that acpmux: its tab shows it as soon as the tree lists it.
        let record = AgentSessionRef(host: recordHost, hostName: tabs.localHostName, session: session)
        let request = NewConversationTabRequest(agentSession: record, workspace: created.workspace,
                                                origin: origin, mutationID: mutationID ?? UUID().uuidString)
        // One mutation id for every send: a tab the daemon made after the deadline replays.
        let response = try await DaemonConnection.retryingLateReplies(NewConversationTabRequest.command, until: giveUp) {
            try await connection.request(request)
        }
        let key = Self.tabKey(tabResourceID: response.tabResourceID?.rawValue, surface: "\(response.surface.rawValue)")
        if linked {
            let scoped = AgentTabKey(machine: daemon.machineID, key: key)
            tabs.sessions[scoped] = session
            tabs.linkedSessions.insert(AgentTabKey(machine: daemon.machineID, key: key))
            tabs.track(key, in: daemon.store, machine: daemon.machineID)
        }
        return key
    }

    /// Whether ``create(_:name:on:repair:terminalFirst:terminal:)`` sends `create-workspace` first (Rust's
    /// `workspace_creation_create_plan`): not when the first terminal's request makes the workspace.
    private static func sendsCreateWorkspace(terminalFirst: Bool, makesWorkspaceWithTerminal one: Bool) -> Bool {
        WorkspaceCreationFFI.call("create_plan", CreatePlanRequest(terminalFirst: terminalFirst, makesWorkspaceWithTerminal: one),
                                  as: CreatePlan.self)?.sendsCreateWorkspace ?? !one
    }

    /// A new chat tab's key (Rust's `workspace_creation_tab_key`): its resource id, else `surface:<handle>`.
    private static func tabKey(tabResourceID: String?, surface: String) -> String {
        WorkspaceCreationFFI.call("tab_key", TabKeyRequest(tabResourceId: tabResourceID, surface: surface), as: TabKeyReply.self)?.key
            ?? tabResourceID ?? "surface:\(surface)"
    }
}

// The requests and replies of the `workspace_creation_*` ops `WorkspaceCreation` asks (camelCase, as the ops take them).
private nonisolated struct CreatePlanRequest: Encodable { var terminalFirst: Bool; var makesWorkspaceWithTerminal: Bool }
private nonisolated struct CreatePlan: Decodable { var oneRequest: Bool; var sendsCreateWorkspace: Bool }
private nonisolated struct TabKeyRequest: Encodable { var tabResourceId: String?; var surface: String }
private nonisolated struct TabKeyReply: Decodable { var key: String }

/// What a first chat tab's refusal reads of the daemon and the agent tab store.
private nonisolated struct SessionTabFacts: Encodable {
    var host: String?
    var holdsTabs: Bool
    var daemonIsLocal: Bool
    var localHost: String?
    var chiefHost: String?

    @MainActor init(host: String?, daemon: DaemonService, tabs: AgentTabStore) {
        self.host = host
        holdsTabs = tabs.holdsTabs(daemon)
        daemonIsLocal = daemon.isLocal
        localHost = tabs.localHost
        chiefHost = tabs.chiefHost
    }
}

private nonisolated struct SessionTabStartRequest: Encodable { var connected: Bool; var facts: SessionTabFacts }

/// Why a chat tab cannot open; its text is the app's localized one for the kind.
private nonisolated struct SessionTabRefusal: Decodable {
    var kind: String
    var host: String?

    @MainActor var text: String {
        switch kind {
        case "agentTabsUnsupported": RefusalStrings.agentTabsUnsupported
        case "machineMismatch": RefusalStrings.agentTabMachineMismatch
        default: RefusalStrings.agentTabRunsOnHost(host ?? "")
        }
    }
}

private nonisolated struct RefusalReply: Decodable { var refusal: SessionTabRefusal? }

private nonisolated struct SessionTabStart: Decodable {
    var kind: String
    var refusal: SessionTabRefusal?
    var host: String?
    var origin: String?
}
