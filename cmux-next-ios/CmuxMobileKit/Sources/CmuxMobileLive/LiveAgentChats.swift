import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileTransport
import Foundation

/// The Mac's agent chats from a phone, with lines the phone already sends (no host or
/// acpmux guard change):
/// - the list: acpmux `_acpmux/sessions {limit, cursor}` (a read acpmux's remote guard
///   serves a Web connection), keeping the chats this Mac's acpmux runs that a chat list
///   shows: no peer's session (another machine's), no side chat, no subagent session;
/// - Open in Tab: daemon `new-conversation-tab {pane, agent_session}` (the Mac's
///   `agent.openSessionTab`), or the tab that already shows the chat in that workspace;
/// - Open in New Workspace: `create-workspace {name}`, then `new-conversation-tab
///   {workspace, agent_session}` (the Mac's `agent.openSessionWorkspace`);
/// - Archive / Unarchive: acpmux `_acpmux/archive {sessionId, archived}`, as the Mac's chat menu;
/// - Open Chat Folder in Terminal: `new-tab {pane}` in the chat's pane, then
///   `cd '<folder>' && clear` typed into it (`changeDirectoryLine`, which refuses a folder
///   that could edit the shell line), as Duplicate Workspace and Open Folder do.
extension LiveWorkspaceCreationBackend: AgentChatsBackend {
    /// The page size of the Chats list.
    nonisolated static let chatPageSize = 100

    public func canListAgentChats(on macID: String) -> Bool {
        canManage(on: macID) && acpmux?.isReady == true
    }

    public func agentChats(on macID: String, cursor: String?) async throws -> AgentChatPage {
        let acpmux: AcpmuxHub
        do {
            acpmux = try await readyAcpmux(macID)
        } catch let error as WorkspaceCreationError where error.isForPerson {
            // The channel is coming back: the list says it is reconnecting and asks again.
            throw ConnectionInterrupted()
        }
        var params: [String: JSONValue] = ["limit": .number(Double(Self.chatPageSize))]
        if let cursor { params["cursor"] = .string(cursor) }
        let reply: JSONValue
        do {
            reply = try await acpmux.request("_acpmux/sessions", .object(params), timeout: .seconds(20))
        } catch let error as AcpmuxConnection.RPCError {
            throw WorkspaceCreationError(error.message, isForPerson: true)
        } catch where AcpmuxHub.isChannelFailure(error) {
            throw ConnectionInterrupted()
        }
        return Self.chatPage(reply)
    }

    /// The Chats list while it is open (CHATS-LIVE): the hub's `listRevision`, which moves on each
    /// chat acpmux tells this phone about (`_acpmux/session_changed`, a follow, a page).
    public func agentChatsRevision(on macID: String) -> Int {
        guard canManage(on: macID), let acpmux else { return 0 }
        return acpmux.listRevision
    }

    public func agentChatChanges(on macID: String, since revision: Int) -> AgentChatChanges {
        guard canManage(on: macID), let acpmux else { return AgentChatChanges(revision: revision, ids: []) }
        return AgentChatChanges(revision: acpmux.listRevision, ids: acpmux.changedSessions(since: revision))
    }

    public func liveAgentChat(_ id: String, on macID: String) -> AgentChatLive? {
        guard canManage(on: macID), let session = acpmux?.sessions[id] else { return nil }
        return Self.live(session)
    }

    /// The hub's row of a chat as the list's live state, read as ``listing(_:)`` reads a page's row.
    nonisolated static func live(_ session: AcpmuxSession) -> AgentChatLive {
        AgentChatLive(id: session.id, title: (session.title ?? session.lastPrompt).map { String($0.prefix(200)) },
                      status: session.status, updatedAt: session.updatedAt,
                      lastPrompt: session.lastPrompt.map { String($0.prefix(500)) },
                      archived: session.archived, local: session.peer == nil)
    }

    /// A `_acpmux/sessions` reply as the list's page.
    nonisolated static func chatPage(_ reply: JSONValue) -> AgentChatPage {
        let chats = (reply["sessions"]?.arrayValue ?? []).compactMap(listing)
        return AgentChatPage(chats: chats, nextCursor: reply["nextCursor"]?.stringValue)
    }

    /// One acpmux `SessionSummary` as a listed chat; nil for one a chat list leaves out: a
    /// peer's session (it runs on another machine, which this Mac's tab cannot show), a side
    /// chat (`side` tag) and a session another chat's agent started (`spawnedBy`, or a
    /// sub-session's `startedBy`, which stays set after its parent closes: it lists under its parent).
    nonisolated static func listing(_ value: JSONValue) -> AgentChatListing? {
        // A chat with no harness names no agent a tab of it could run.
        guard let id = value["sessionId"]?.stringValue, !id.isEmpty,
              let harness = value["harness"]?.stringValue, !harness.isEmpty else { return nil }
        if let peer = value["peer"]?.stringValue, !peer.isEmpty { return nil }
        let tags = value["tags"]
        if tags?["side"] != nil { return nil }
        for parent in ["spawnedBy", "startedBy"] where value[parent]?.stringValue?.isEmpty == false { return nil }
        let archived = tags?["archived"] != nil || value["archived"] == .bool(true)
        let title = value["title"]?.stringValue ?? value["lastPrompt"]?.stringValue
        return AgentChatListing(
            id: id, title: title.map { String($0.prefix(200)) }, harness: harness,
            cwd: value["cwd"]?.stringValue ?? "", status: value["status"]?.stringValue ?? "idle",
            updatedAt: value["updatedAt"]?.numberValue.map { Date(timeIntervalSince1970: $0 / 1000) },
            archived: archived, lastPrompt: value["lastPrompt"]?.stringValue.map { String($0.prefix(500)) },
            movedTo: movedToHost(value), moveEpoch: moveEpoch(value))
    }

    /// acpmux `movedTo.host`: the machine a moved chat runs on now (nil: this Mac).
    nonisolated static func movedToHost(_ value: JSONValue) -> String? {
        value["movedTo"]?["host"]?.stringValue.flatMap { $0.isEmpty ? nil : String($0.prefix(120)) }
    }

    /// acpmux `moveEpoch` (0 for a chat never moved, or an older acpmux).
    nonisolated static func moveEpoch(_ value: JSONValue) -> UInt64 {
        guard let epoch = value["moveEpoch"]?.numberValue, epoch.isFinite, epoch > 0 else { return 0 }
        return UInt64(min(epoch, 9_007_199_254_740_991))
    }

    // MARK: Move to Cloud / Bring Back Local

    /// The hostd capability that says the Mac serves `chat-move`.
    nonisolated static let chatMoveCapability = "chat-move-v1"

    /// Whether the Mac's hostd moves chats for a phone: it said `chat-move-v1` (an older Mac, or
    /// one that has not answered `version` yet, offers no Move item).
    nonisolated static func movesChats(_ capabilities: Set<String>?) -> Bool {
        capabilities?.contains(chatMoveCapability) == true
    }

    public func canMoveAgentChats(on macID: String) -> Bool {
        canListAgentChats(on: macID) && Self.movesChats(capabilities(macID))
    }

    /// hostd `chat-move {session, to}`: one `{"state":"started"}` frame then eof once the Mac
    /// started the move; a refusal closes the channel with its code and the Mac's reason.
    public func moveAgentChat(_ chat: AgentChatListing, toCloud: Bool, on macID: String) async throws {
        guard canManage(on: macID), let macLink = acpmux?.macLink else { throw WorkspaceCreationError("Not connected") }
        let channel: any LinkChannel
        do {
            channel = try await macLink.openChannel(service: "chat-move", args: Self.chatMoveArgs(chat, toCloud: toCloud))
        } catch let error as LinkError {
            throw Self.chatMoveRefusal(error)
        }
        try await Self.readChatMoveStart(channel)
    }

    nonisolated static func chatMoveArgs(_ chat: AgentChatListing, toCloud: Bool) -> [String: String] {
        ["session": chat.id, "to": toCloud ? "cloud" : "local"]
    }

    /// The Mac's refusal in the person's words: an older Mac's hostd has no `chat-move`.
    nonisolated static func chatMoveRefusal(_ error: LinkError) -> any Error {
        if error.code == "unknown_service" { return WorkspaceCreationError(AgentChatMove.olderMac, isForPerson: true) }
        if ["refused", "forbidden", "unavailable"].contains(error.code) {
            let reason = error.message.trimmingCharacters(in: .whitespacesAndNewlines)
            // hostd's own reasons start lower case ("this Mac's cmux app does not run this host").
            if let first = reason.first { return WorkspaceCreationError(first.uppercased() + reason.dropFirst(), isForPerson: true) }
        }
        return error
    }

    /// Reads the start answer (bounded: 30 s): returns once the Mac says `started`, throws its
    /// refusal, or a plain failure when it closed without either.
    nonisolated static func readChatMoveStart(_ channel: any LinkChannel, timeout: Duration = .seconds(30)) async throws {
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    var bytes = Data()
                    while let chunk = try await channel.receive() {
                        bytes.append(chunk)
                        if Self.chatMoveStarted(bytes) {
                            await channel.close(code: "eof", reason: "move started")
                            return
                        }
                        guard bytes.count <= 64 * 1024 else { break }
                    }
                    if let closed = channel.closedBy, closed.code != "eof" { throw Self.chatMoveRefusal(closed) }
                    if Self.chatMoveStarted(bytes) { return }
                    throw WorkspaceCreationError("The Mac didn't start the move.", isForPerson: true)
                }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    await channel.close(code: "timeout", reason: "move start timed out")
                    throw LinkError(code: "timeout", message: "chat-move start timed out")
                }
                defer { group.cancelAll() }
                try await group.next()
            }
        } onCancel: {
            Task { await channel.close(code: "cancelled", reason: "move cancelled") }
        }
    }

    /// The bytes hold the `{"state":"started"}` frame.
    nonisolated static func chatMoveStarted(_ bytes: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return false }
        return object["state"] as? String == "started"
    }

    /// The chat an agent tab shows, as acpmux last summarized it (nil: not started, or not listed).
    public func agentChatListing(for tab: WorkspaceTab, in workspace: Workspace) -> AgentChatListing? {
        guard canManage(on: workspace.macID), let session = sync.tree?.agentTabs[tab.id]?.session,
              let summary = acpmux?.sessions[session], summary.peer == nil else { return nil }
        return AgentChatListing(id: summary.id, title: summary.title, harness: summary.harness, cwd: summary.cwd,
                                status: summary.status, updatedAt: summary.updatedAt, archived: false,
                                lastPrompt: summary.lastPrompt, movedTo: summary.movedTo, moveEpoch: summary.moveEpoch)
    }

    public func openAgentChat(_ chat: AgentChatListing, in workspace: Workspace) async throws -> WorkspaceTab {
        guard canManage(on: workspace.macID), let client = sync.daemon, let tree = sync.tree else {
            throw WorkspaceCreationError("Not connected")
        }
        // A tab of this workspace already shows it: that tab, never a second one.
        if let shown = workspace.tabs.first(where: { tree.agentTabs[$0.id]?.session == chat.id }) { return shown }
        guard let pane = tree.panes[workspace.id] else {
            throw WorkspaceCreationError("The Mac hasn't listed this workspace's panes")
        }
        do {
            let reply = try await client.request("new-conversation-tab", params: [
                "pane": pane, "agent_session": ["harness": chat.harness, "session": chat.id],
            ])
            return try await listedTab(surfaceIn: reply, workspace: workspace.id)
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }

    public func openAgentChatInNewWorkspace(_ chat: AgentChatListing, on macID: String) async throws -> Workspace {
        guard canManage(on: macID), let client = sync.daemon else { throw WorkspaceCreationError("Not connected") }
        do {
            let created = try WorkspaceSync.check(await client.request("create-workspace", params: ["name": String(chat.displayTitle.prefix(80))]))
            let data = created["data"] as? [String: Any] ?? created
            guard let id = data["workspace"] as? Int, let key = data["key"] as? String else {
                // Never an empty workspace left behind.
                if let key = data["key"] as? String { _ = try? await client.request("close-workspace", params: ["key": key]) }
                throw WorkspaceCreationError("The Mac didn't say which workspace it created")
            }
            do {
                try WorkspaceSync.check(await client.request("new-conversation-tab", params: [
                    "workspace": id, "agent_session": ["harness": chat.harness, "session": chat.id],
                ]))
            } catch {
                // An empty workspace is never left behind.
                _ = try? await client.request("close-workspace", params: ["key": key])
                throw error
            }
            let tree = try await sync.listNow()
            guard let workspace = tree.workspaces.first(where: { $0.id == key }) else {
                throw WorkspaceCreationError("The new workspace didn't appear on the Mac")
            }
            return workspace
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }

    public func setAgentChatArchived(_ chat: AgentChatListing, archived: Bool, on macID: String) async throws -> AgentChatListing {
        let acpmux = try await readyAcpmux(macID)
        let reply: JSONValue
        do {
            reply = try await acpmux.request("_acpmux/archive", .object(["sessionId": .string(chat.id), "archived": .bool(archived)]),
                                             timeout: .seconds(20))
        } catch let error as AcpmuxConnection.RPCError {
            throw WorkspaceCreationError(error.message, isForPerson: true)
        }
        // acpmux answers with the session's summary, tags included.
        if let now = Self.listing(reply) { return now }
        var now = chat
        now.archived = archived
        return now
    }

    /// Stop: `session/cancel` as a request, so acpmux's refusal (a chat the Mac started,
    /// `remote.session_cancel_ownership`) comes back instead of being dropped.
    public func stopAgentChat(_ chat: AgentChatListing, on macID: String) async throws {
        let acpmux = try await readyAcpmux(macID)
        do {
            _ = try await acpmux.request("session/cancel", .object(["sessionId": .string(chat.id)]), timeout: .seconds(20))
        } catch let error as AcpmuxConnection.RPCError where error.reason == "remote.session_cancel_ownership" {
            throw AgentChatOwnedByMac(error.message)
        } catch let error as AcpmuxConnection.RPCError {
            throw WorkspaceCreationError(error.message, isForPerson: true)
        }
    }

    public func openChatFolderInTerminal(_ tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab {
        guard canManage(on: workspace.macID), let client = sync.daemon, let tree = sync.tree else {
            throw WorkspaceCreationError("Not connected")
        }
        guard let session = tree.agentTabs[tab.id]?.session else {
            throw WorkspaceCreationError("This chat hasn't started.", isForPerson: true)
        }
        guard let place = tree.tabPlaces[tab.id] ?? tree.panes[workspace.id].map({ DaemonTree.TabPlace(pane: $0, index: 0) }) else {
            throw WorkspaceCreationError("The Mac doesn't list this tab")
        }
        let folder = try await chatFolder(session: session, macID: workspace.macID)
        guard let line = Self.changeDirectoryLine(folder) else {
            throw WorkspaceCreationError(Self.untypableFolder, isForPerson: true)
        }
        do {
            let reply = try await client.request("new-tab", params: ["pane": place.pane])
            guard let surface = (try WorkspaceSync.check(reply)["data"] as? [String: Any])?["surface"] as? Int else {
                throw WorkspaceCreationError("The Mac didn't say which tab it opened")
            }
            try WorkspaceSync.check(await client.request("send", params: ["surface": surface, "text": line]))
            return try await listedTab(DaemonTree.tabID(surface: surface), workspace: workspace.id)
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }

    public func launchAgentTeams(_ teams: AgentTeamsLaunch, beside tab: WorkspaceTab?, folder: String?,
                                 in workspace: Workspace) async throws -> WorkspaceTab {
        guard canManage(on: workspace.macID), let client = sync.daemon, let tree = sync.tree else {
            throw WorkspaceCreationError("Not connected")
        }
        guard let place = tab.flatMap({ tree.tabPlaces[$0.id] }) ?? tree.panes[workspace.id].map({ DaemonTree.TabPlace(pane: $0, index: 0) }) else {
            throw WorkspaceCreationError("The Mac doesn't list this workspace's panes")
        }
        // The Mac opens the tab in the focused tab's folder; a new tab here starts in the
        // pane's, so it changes to that folder first when it can be typed safely.
        let line = (folder.flatMap(Self.changeDirectoryLine) ?? "") + teams.line
        do {
            let reply = try await client.request("new-tab", params: ["pane": place.pane])
            guard let surface = (try WorkspaceSync.check(reply)["data"] as? [String: Any])?["surface"] as? Int else {
                throw WorkspaceCreationError("The Mac didn't say which tab it opened")
            }
            try WorkspaceSync.check(await client.request("send", params: ["surface": surface, "text": line]))
            return try await listedTab(DaemonTree.tabID(surface: surface), workspace: workspace.id)
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }

    nonisolated static let remoteChatFolder = WorkspaceCreationError(
        "This chat runs on another computer, so its folder isn't on this Mac.", isForPerson: true)

    nonisolated static let untypableFolder = "This chat's folder has characters that can't be typed safely into a terminal. Open a terminal and change to it yourself."

    /// The chat's folder on this Mac: the watched session's, else `_acpmux/info`'s. A chat that
    /// runs on another machine (an acpmux peer's) has its folder there, never typed here.
    private func chatFolder(session: String, macID: String) async throws -> String {
        let acpmux = try await readyAcpmux(macID)
        // `_acpmux/watch` lists peers' sessions too: a cached one is checked as `_acpmux/info`'s.
        if let watched = acpmux.sessions[session] {
            if watched.peer != nil { throw Self.remoteChatFolder }
            if !watched.cwd.isEmpty { return watched.cwd }
        }
        let info: JSONValue
        do {
            info = try await acpmux.request("_acpmux/info", .object(["sessionId": .string(session)]), timeout: .seconds(15))
        } catch let error as AcpmuxConnection.RPCError {
            throw WorkspaceCreationError(error.message, isForPerson: true)
        }
        if let peer = info["peer"]?.stringValue, !peer.isEmpty { throw Self.remoteChatFolder }
        guard let cwd = info["cwd"]?.stringValue, !cwd.isEmpty else {
            throw WorkspaceCreationError("The Mac didn't say which folder this chat is in.", isForPerson: true)
        }
        return cwd
    }

    /// This Mac's acpmux once it is ready: a channel coming back (a reconnect) is waited for,
    /// bounded, rather than refused at once.
    private func readyAcpmux(_ macID: String) async throws -> AcpmuxHub {
        guard canManage(on: macID) else { throw WorkspaceCreationError("Not connected") }
        guard let acpmux else {
            throw WorkspaceCreationError("Agents on this Mac aren't connected. Try again in a moment.", isForPerson: true)
        }
        if !acpmux.isReady, !(await acpmux.waitUntilReady(timeout: acpmux.readyGrace, clock: ContinuousClock())) {
            throw WorkspaceCreationError("Agents on this Mac aren't connected. Try again in a moment.", isForPerson: true)
        }
        return acpmux
    }

    /// The tab a daemon reply names (`data.surface`), once the Mac lists it.
    private func listedTab(surfaceIn reply: Data, workspace: String) async throws -> WorkspaceTab {
        guard let surface = (try WorkspaceSync.check(reply)["data"] as? [String: Any])?["surface"] as? Int else {
            throw WorkspaceCreationError("The Mac didn't say which tab it opened")
        }
        return try await listedTab(DaemonTree.tabID(surface: surface), workspace: workspace)
    }

    private func listedTab(_ id: String, workspace: String) async throws -> WorkspaceTab {
        let tree = try await sync.listNow()
        guard let tab = tree.workspaces.first(where: { $0.id == workspace })?.tabs.first(where: { $0.id == id })
            ?? tree.workspaces.flatMap(\.tabs).first(where: { $0.id == id }) else {
            throw WorkspaceCreationError("The new tab didn't appear on the Mac")
        }
        return tab
    }
}

/// Toggle Terminal and Chat from the phone: the Mac's chats a terminal's session pairs with
/// (read from the chats acpmux already sent, no request), and the View Only chat the Mac's
/// Toggle opens, asked for with the same `session/new` adopt the Mac sends
/// (`TerminalChatHandler`, `AgentPaneAdopt(watch: true)`).
extension LiveWorkspaceCreationBackend: TerminalChatBackend {
    public func terminalChatListings(on macID: String) -> [TerminalChatListing] {
        guard canManage(on: macID), let acpmux else { return [] }
        return acpmux.sessions.values.compactMap(Self.terminalChatListing)
    }

    public func terminalChatListedWhole(on macID: String) -> Bool {
        guard canManage(on: macID), let acpmux else { return false }
        return acpmux.isReady && acpmux.listWhole
    }

    /// One acpmux session as a pairing candidate; nil for a peer's (another machine's) chat.
    nonisolated static func terminalChatListing(_ session: AcpmuxSession) -> TerminalChatListing? {
        guard session.peer == nil else { return nil }
        return TerminalChatListing(sessionID: session.id, harness: session.harness, agentSessionID: session.agentSessionID,
                                   watching: session.watching, status: session.status)
    }

    public func openTerminalChat(harness: String, session: String, terminalTabID: String,
                                 on macID: String) async throws -> TerminalChatOpen {
        let acpmux = try await readyAcpmux(macID)
        let reply: JSONValue
        do {
            reply = try await acpmux.request("session/new", Self.terminalChatParams(
                harness: harness, session: session, cwd: sync.tree?.directories[terminalTabID]), timeout: .seconds(30))
        } catch let error as AcpmuxConnection.RPCError where error.reason == "remote.adopt_refused" {
            return .refused
        } catch let error as AcpmuxConnection.RPCError {
            throw WorkspaceCreationError(error.message, isForPerson: true)
        }
        guard let chat = reply["sessionId"]?.stringValue, !chat.isEmpty else {
            throw WorkspaceCreationError("The Mac didn't open the chat")
        }
        return .chat(chat)
    }

    /// The Mac's adopt (`AgentPaneAdopt.reply` with `watch`), in the terminal's folder when known
    /// (acpmux otherwise reads it from the harness's own record), under the asking policy every
    /// chat a phone starts has.
    nonisolated static func terminalChatParams(harness: String, session: String, cwd: String?) -> JSONValue {
        var params: [String: JSONValue] = [
            "mcpServers": .array([]),
            "_meta": .object(["acpmux": .object([
                "policy": .string("ask"),
                "adopt": .object(["harness": .string(harness), "agentSessionId": .string(session), "watch": .bool(true)]),
            ])]),
        ]
        if let cwd, cwd.hasPrefix("/") { params["cwd"] = .string(cwd) }
        return .object(params)
    }
}
