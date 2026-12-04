import CmuxMobileAgentChat
import CmuxMobileModel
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
        try await agentChats(on: macID, cursor: cursor, query: "")
    }

    /// Every chat on the Mac, as the Mac's chat history lists them: acpmux's device-wide chat
    /// index (`_acpmux/chats`: Claude Code, Codex and every other harness's chats, also ones cmux
    /// never opened), paged, sorted and searched by acpmux. A Mac that does not serve it to this
    /// phone (an older Mac, Full access off) or has it off lists its acpmux sessions as before.
    /// The cursor says which list it pages: `i:` the index, `s:` (or none, a kept older page) the sessions.
    public func agentChats(on macID: String, cursor: String?, query: String) async throws -> AgentChatPage {
        let acpmux: AcpmuxHub
        do {
            acpmux = try await readyAcpmux(macID)
        } catch let error as WorkspaceCreationError where error.isForPerson {
            // The channel is coming back: the list says it is reconnecting and asks again.
            throw ConnectionInterrupted()
        }
        let index = ChatIndexState.shared
        if cursor == nil || cursor?.hasPrefix(Self.indexCursor) == true, index.serves(acpmux) != false {
            if let page = try await indexPage(acpmux, cursor: cursor.map { String($0.dropFirst(Self.indexCursor.count)) }, query: query) {
                return page
            }
        }
        var params: [String: JSONValue] = ["limit": .number(Double(Self.chatPageSize))]
        if let cursor = cursor.map(Self.sessionsCursor) { params["cursor"] = .string(cursor) }
        let reply: JSONValue
        do {
            reply = try await acpmux.request("_acpmux/sessions", .object(params), timeout: .seconds(20))
        } catch let error as AcpmuxConnection.RPCError {
            throw WorkspaceCreationError(error.message, isForPerson: true)
        } catch where AcpmuxHub.isChannelFailure(error) {
            throw ConnectionInterrupted()
        }
        var page = Self.chatPage(reply)
        page.nextCursor = page.nextCursor.map { Self.sessionCursor + $0 }
        return page
    }

    public func searchesAgentChats(on macID: String) -> Bool {
        guard canManage(on: macID), let acpmux else { return false }
        return ChatIndexState.shared.serves(acpmux) == true
    }

    /// A page cursor of the device chat index.
    nonisolated static let indexCursor = "i:"
    /// A page cursor of the sessions list.
    nonisolated static let sessionCursor = "s:"

    /// The sessions list's own cursor of a list cursor (an unmarked one is a kept older page's).
    nonisolated static func sessionsCursor(_ cursor: String) -> String {
        cursor.hasPrefix(sessionCursor) ? String(cursor.dropFirst(sessionCursor.count)) : cursor
    }

    /// One page of acpmux's device chat index, or nil when this Mac doesn't serve it to this phone
    /// (remembered for this channel) or has it off or not started yet.
    private func indexPage(_ acpmux: AcpmuxHub, cursor: String?, query: String) async throws -> AgentChatPage? {
        var params: [String: JSONValue] = ["limit": .number(Double(Self.chatPageSize))]
        if let cursor, !cursor.isEmpty { params["cursor"] = .string(cursor) }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { params["query"] = .string(String(trimmed.prefix(200))) }
        let reply: JSONValue
        do {
            reply = try await acpmux.request("_acpmux/chats", .object(params), timeout: .seconds(20))
        } catch let error as AcpmuxConnection.RPCError where error.code == -32601 {
            // "Method not found": served only to the Mac's own app and a phone with its rules.
            ChatIndexState.shared.note(acpmux, serves: false)
            return nil
        } catch let error as AcpmuxConnection.RPCError {
            throw WorkspaceCreationError(error.message, isForPerson: true)
        } catch where AcpmuxHub.isChannelFailure(error) {
            throw ConnectionInterrupted()
        }
        ChatIndexState.shared.note(acpmux, serves: true)
        guard reply["ready"] == .bool(true), reply["enabled"] != .bool(false) else { return nil }
        let running = Self.sessionsByChatKey(acpmux.sessions.values)
        // The rows are read off the main thread: a page is up to `chatPageSize` chats.
        var page = await Task.detached(priority: .userInitiated) { Self.indexChatPage(reply, running: running) }.value
        page.nextCursor = page.nextCursor.map { Self.indexCursor + $0 }
        return page
    }

    /// The acpmux harness id of a chat index harness (`claude-code` is acpmux's `claude`).
    nonisolated static func acpmuxHarness(indexHarness: String) -> String {
        indexHarness == "claude-code" ? "claude" : indexHarness
    }

    /// The chat index key of what an acpmux session runs (`harness:agentSessionId`), nil without one.
    nonisolated static func chatKey(of session: AcpmuxSession) -> String? {
        guard let agent = session.agentSessionID, !agent.isEmpty, session.peer == nil else { return nil }
        return (session.harness == "claude" ? "claude-code" : session.harness) + ":" + agent
    }

    /// This Mac's own sessions by the chat index key of what each runs (the newest for a key).
    nonisolated static func sessionsByChatKey(_ sessions: some Sequence<AcpmuxSession>) -> [String: AcpmuxSession] {
        var out: [String: AcpmuxSession] = [:]
        for session in sessions {
            guard let key = chatKey(of: session) else { continue }
            if let had = out[key], (had.updatedAt ?? .distantPast) > (session.updatedAt ?? .distantPast) { continue }
            out[key] = session
        }
        return out
    }

    /// A `_acpmux/chats` reply as the list's page; a chat a session runs takes its live state.
    nonisolated static func indexChatPage(_ reply: JSONValue, running: [String: AcpmuxSession]) -> AgentChatPage {
        let chats = (reply["chats"]?.arrayValue ?? []).compactMap { indexListing($0, running: running) }
        return AgentChatPage(chats: chats, nextCursor: reply["nextCursor"]?.stringValue)
    }

    /// One chat of the device index as a row; nil for a subagent's chat (it lists under its parent).
    nonisolated static func indexListing(_ value: JSONValue, running: [String: AcpmuxSession]) -> AgentChatListing? {
        guard let key = value["key"]?.stringValue, let colon = key.firstIndex(of: ":"), colon != key.startIndex else { return nil }
        if let parent = value["parent"], parent != .null { return nil }
        let harness = acpmuxHarness(indexHarness: String(key[..<colon]))
        let session = running[key]
        let resume = value["resume"]?["kind"]?.stringValue ?? "readOnly"
        let waiting = value["attention"].map { $0 != .null } ?? false
        var title = value["displayName"]?.stringValue ?? value["title"]?.stringValue
        if title?.isEmpty ?? true { title = session?.title }
        let updated = value["updatedMs"]?.numberValue.map { Date(timeIntervalSince1970: $0 / 1000) }
        return AgentChatListing(
            id: key, title: title.map { String($0.prefix(200)) }, harness: harness,
            cwd: value["cwd"]?.stringValue ?? session?.cwd ?? "",
            status: session?.status ?? (waiting ? "waiting" : "idle"),
            updatedAt: [updated, session?.updatedAt].compactMap { $0 }.max(),
            archived: value["archived"] == .bool(true) || session?.archived == true,
            lastPrompt: (session?.lastPrompt ?? value["preview"]?.stringValue).map { String($0.prefix(500)) },
            origin: .index(key: key, session: session?.id, resume: resume))
    }

    /// The Chats list while it is open (CHATS-LIVE): the hub's `listRevision`, which moves on each
    /// chat acpmux tells this phone about (`_acpmux/session_changed`, a follow, a page).
    public func agentChatsRevision(on macID: String) -> Int {
        guard canManage(on: macID), let acpmux else { return 0 }
        return acpmux.listRevision
    }

    public func agentChatChanges(on macID: String, since revision: Int) -> AgentChatChanges {
        guard canManage(on: macID), let acpmux else { return AgentChatChanges(revision: revision, ids: []) }
        var ids = acpmux.changedSessions(since: revision)
        // A chat of the device index is listed by its key: a change to the session that runs it
        // is told under the key too.
        if let changed = ids {
            for id in changed {
                if let session = acpmux.sessions[id], let key = Self.chatKey(of: session) { ids?.insert(key) }
            }
        }
        return AgentChatChanges(revision: acpmux.listRevision, ids: ids)
    }

    public func liveAgentChat(_ id: String, on macID: String) -> AgentChatLive? {
        guard canManage(on: macID), let acpmux else { return nil }
        if let session = acpmux.sessions[id] { return Self.live(session) }
        // A chat index row (`harness:agentSessionId`): the session that runs it, under the row's id.
        guard id.contains(":"),
              let session = ChatIndexState.shared.running(acpmux)[id] else { return nil }
        var live = Self.live(session)
        live.id = id
        return live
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
            archived: archived, lastPrompt: value["lastPrompt"]?.stringValue.map { String($0.prefix(500)) })
    }

    public func openAgentChat(_ chat: AgentChatListing, in workspace: Workspace) async throws -> WorkspaceTab {
        guard canManage(on: workspace.macID), let client = sync.daemon, let tree = sync.tree else {
            throw WorkspaceCreationError("Not connected")
        }
        let opened = try await resolveChat(chat, on: workspace.macID)
        guard let pane = tree.panes[workspace.id] else {
            throw WorkspaceCreationError("The Mac hasn't listed this workspace's panes")
        }
        switch opened {
        case .session(let harness, let session):
            // A tab of this workspace already shows it: that tab, never a second one.
            if let shown = workspace.tabs.first(where: { tree.agentTabs[$0.id]?.session == session }) { return shown }
            do {
                let reply = try await client.request("new-conversation-tab", params: [
                    "pane": pane, "agent_session": ["harness": harness, "session": session],
                ])
                return try await listedTab(surfaceIn: reply, workspace: workspace.id)
            } catch let error as DaemonReplyError {
                throw WorkspaceCreationError(error.message)
            }
        case .terminal(let line):
            // The Mac's Open for a chat whose harness resumes only in its own CLI: a terminal tab
            // running its resume line in the chat's folder.
            do {
                let reply = try await client.request("new-tab", params: ["pane": pane])
                guard let surface = (try WorkspaceSync.check(reply)["data"] as? [String: Any])?["surface"] as? Int else {
                    throw WorkspaceCreationError("The Mac didn't say which tab it opened")
                }
                try WorkspaceSync.check(await client.request("send", params: ["surface": surface, "text": line]))
                return try await listedTab(DaemonTree.tabID(surface: surface), workspace: workspace.id)
            } catch let error as DaemonReplyError {
                throw WorkspaceCreationError(error.message)
            }
        }
    }

    public func openAgentChatInNewWorkspace(_ chat: AgentChatListing, on macID: String) async throws -> Workspace {
        guard canManage(on: macID), let client = sync.daemon else { throw WorkspaceCreationError("Not connected") }
        guard case .session(let harness, let session) = try await resolveChat(chat, on: macID) else {
            throw WorkspaceCreationError(Self.terminalResumeHere, isForPerson: true)
        }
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
                    "workspace": id, "agent_session": ["harness": harness, "session": session],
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

    /// How a listed chat opens: an acpmux session (its own, the one that runs an indexed chat, or a
    /// new one acpmux adopts it into as the Mac does, `_acpmux/chat_open` then `session/new`), or a
    /// terminal line for a harness that resumes only in its own CLI.
    enum OpenedChat: Equatable {
        case session(harness: String, session: String)
        case terminal(line: String)
    }

    func resolveChat(_ chat: AgentChatListing, on macID: String) async throws -> OpenedChat {
        guard case .index(let key, let running, _) = chat.origin else {
            return .session(harness: chat.harness, session: chat.id)
        }
        let acpmux = try await readyAcpmux(macID)
        if let running = running ?? ChatIndexState.shared.running(acpmux)[key]?.id {
            return .session(harness: chat.harness, session: running)
        }
        let plan: JSONValue
        do {
            plan = try await acpmux.request("_acpmux/chat_open", .object(["key": .string(key)]), timeout: .seconds(20))
        } catch let error as AcpmuxConnection.RPCError {
            throw WorkspaceCreationError(error.message, isForPerson: true)
        }
        return try await Self.open(plan: plan, chat: chat) { params in
            try await acpmux.request("session/new", params, timeout: .seconds(90))
        }
    }

    /// The open plan acpmux gave (`chats/open.rs` `plan_open`), carried out: `adopt` starts its
    /// `sessionNew` as the Mac does; `terminal` is its resume line, typed into a new terminal in
    /// the chat's folder; `readOnly` and a missing folder are said to the person.
    nonisolated static func open(plan: JSONValue, chat: AgentChatListing,
                                 sessionNew: @Sendable (JSONValue) async throws -> JSONValue) async throws -> OpenedChat {
        if let reason = plan["needsFolder"]?["reason"]?.stringValue {
            throw WorkspaceCreationError("This chat can't open: \(reason)", isForPerson: true)
        }
        switch plan["kind"]?.stringValue {
        case "adopt":
            guard let params = plan["sessionNew"] else {
                throw WorkspaceCreationError("This chat recorded no folder on the Mac.", isForPerson: true)
            }
            let reply: JSONValue
            do {
                reply = try await sessionNew(params)
            } catch let error as AcpmuxConnection.RPCError {
                throw WorkspaceCreationError(error.message, isForPerson: true)
            }
            guard let session = reply["sessionId"]?.stringValue, !session.isEmpty else {
                throw WorkspaceCreationError("The Mac didn't open the chat")
            }
            let harness = plan["family"]?.stringValue ?? chat.harness
            return .session(harness: harness == "claude-code" ? "claude" : harness, session: session)
        case "terminal":
            let argv = plan["terminal"]?["argv"]?.arrayValue?.compactMap(\.stringValue) ?? []
            var env: [String: String] = [:]
            if case .object(let fields)? = plan["terminal"]?["env"] {
                for (name, value) in fields { if let text = value.stringValue { env[name] = text } }
            }
            guard let line = terminalLine(argv: argv, env: env, folder: plan["cwd"]?.stringValue ?? chat.cwd) else {
                throw WorkspaceCreationError(untypableFolder, isForPerson: true)
            }
            return .terminal(line: line)
        default:
            throw WorkspaceCreationError("This chat can't be resumed: its agent keeps no way to continue it.", isForPerson: true)
        }
    }

    /// `cd '<folder>' && '<argv0>' '<argv1>' …` for a new terminal; nil for no command or a folder or
    /// argument a shell line editor could act on (the same rule as Open Chat Folder in Terminal).
    nonisolated static func terminalLine(argv: [String], env: [String: String] = [:], folder: String) -> String? {
        guard !argv.isEmpty, argv.allSatisfy(WorkspaceFolderPath.isTypable),
              env.values.allSatisfy(WorkspaceFolderPath.isTypable) else { return nil }
        // An env name is a shell identifier, or the line is not typed.
        func identifier(_ name: String) -> Bool {
            guard let first = name.unicodeScalars.first, first == "_" || (first.isASCII && first.properties.isAlphabetic) else { return false }
            return name.unicodeScalars.allSatisfy { $0 == "_" || ($0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0))) }
        }
        guard env.keys.allSatisfy(identifier) else { return nil }
        func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let assignments = env.keys.sorted().map { "\($0)=\(quoted(env[$0] ?? ""))" }
        let command = (assignments + argv.map(quoted)).joined(separator: " ")
        guard folder.hasPrefix("/"), let cd = changeDirectoryLine(folder) else { return command + "\n" }
        return cd.replacingOccurrences(of: " && clear\n", with: " && ") + command + "\n"
    }

    nonisolated static let terminalResumeHere = "This chat resumes in a terminal. Open it in this workspace instead."

    public func setAgentChatArchived(_ chat: AgentChatListing, archived: Bool, on macID: String) async throws -> AgentChatListing {
        let acpmux = try await readyAcpmux(macID)
        guard let session = chat.sessionID else {
            throw WorkspaceCreationError("Open this chat first: cmux archives the chats it runs.", isForPerson: true)
        }
        let reply: JSONValue
        do {
            reply = try await acpmux.request("_acpmux/archive", .object(["sessionId": .string(session), "archived": .bool(archived)]),
                                             timeout: .seconds(20))
        } catch let error as AcpmuxConnection.RPCError {
            throw WorkspaceCreationError(error.message, isForPerson: true)
        }
        // acpmux answers with the session's summary, tags included; an indexed row keeps its key.
        if case .session = chat.origin, let now = Self.listing(reply) { return now }
        var now = chat
        now.archived = archived
        return now
    }

    /// Stop: `session/cancel` as a request, so acpmux's refusal (a chat the Mac started,
    /// `remote.session_cancel_ownership`) comes back instead of being dropped.
    public func stopAgentChat(_ chat: AgentChatListing, on macID: String) async throws {
        let acpmux = try await readyAcpmux(macID)
        guard let session = chat.sessionID else { return }
        do {
            _ = try await acpmux.request("session/cancel", .object(["sessionId": .string(session)]), timeout: .seconds(20))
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
    func readyAcpmux(_ macID: String) async throws -> AcpmuxHub {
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

/// Per acpmux channel: whether it serves the device chat index to this phone (nil: not asked
/// yet), and its sessions by the chat each runs, read again when its list moves.
@MainActor
final class ChatIndexState {
    static let shared = ChatIndexState()

    private var serving: [ObjectIdentifier: Bool] = [:]
    private var runningCache: [ObjectIdentifier: (revision: Int, sessions: [String: AcpmuxSession])] = [:]

    func serves(_ hub: AcpmuxHub) -> Bool? { serving[ObjectIdentifier(hub)] }

    func note(_ hub: AcpmuxHub, serves: Bool) {
        serving[ObjectIdentifier(hub)] = serves
    }

    func running(_ hub: AcpmuxHub) -> [String: AcpmuxSession] {
        let id = ObjectIdentifier(hub)
        if let kept = runningCache[id], kept.revision == hub.listRevision { return kept.sessions }
        let sessions = LiveWorkspaceCreationBackend.sessionsByChatKey(hub.sessions.values)
        runningCache[id] = (hub.listRevision, sessions)
        return sessions
    }
}
