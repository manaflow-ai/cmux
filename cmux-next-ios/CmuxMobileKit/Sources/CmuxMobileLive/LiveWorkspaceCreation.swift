import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileTerminal
import CmuxMobileTransport
import Foundation
import OSLog

let creationLog = Logger(subsystem: "dev.cmux.mobile", category: "creation")

/// Creates workspaces and tabs on the linked Mac's cmux-tui daemon. The
/// phone's `daemon` lane (cmux-mobile-host policy) allows `new-workspace {name}`,
/// `new-tab`, `new-browser-tab`, `close-surface` and an agent
/// `new-conversation-tab`, but never a working directory (`cwd`), so the
/// long-press menu offers no recent directories and no git clone.
@MainActor
public final class LiveWorkspaceCreationBackend: WorkspaceCreationBackend, FolderTrustRecording {
    let sync: WorkspaceSync
    let link: LinkController
    /// Starts the agent session behind a new agent tab (nil: no agent tabs).
    weak var acpmux: AcpmuxHub?

    /// The capabilities each Mac's `version` service reported (nil: not known yet).
    public var capabilities: @MainActor (String) -> Set<String>? = { _ in nil }
    /// How long one `workspace.agent_start.get` may take (``macStartFolder(of:)``); tests shorten it.
    var startFolderDeadline: Duration = .seconds(10)
    /// How long one keyed create's step waits for its answer (LiveKeyedCreation.swift `send`); tests
    /// shorten it. Nil: the client's own (``DaemonClient/defaultDeadline``).
    var creationReplyDeadline: Duration?
    /// Reads the person made, sent until the Mac answers (LiveWorkspaceArrangement.swift).
    var reads = StickyRead()
    /// New Task's chats by the workspace `create` made, until `sendTask` sends the task.
    var taskSessions: [String: (session: String, cwd: String)] = [:]
    /// Each workspace's newest Mark as Read / Unread: an older read stops once a newer one is made.
    var readMarks: [String: Int] = [:]
    /// What a new agent tab the phone opened unbound starts with on its first send (the picks
    /// of a started chat's agent picker, the folder New Agent Chat chose), by tab id; taken by
    /// ``startAppTab(tabID:macID:cwd:homeConfirmed:)``.
    var pendingTabStarts: [String: (start: AgentChatStart, cwd: String?, warm: PrewarmHandle?)] = [:]
    /// Every whole catalog this Mac answered (``agentCatalog(on:)``: New Task, a chat's agent picker,
    /// a new chat's picker): the coordinator keeps the last one, so a new chat's picker shows it at once.
    var catalogRead: (@MainActor (_ macID: String, _ catalog: AgentCatalog) -> Void)?
    /// Every catalog the Mac answers, models or not: its New Agent Chat trio (`NewChatTrios`).
    var trioRead: (@MainActor (_ macID: String, _ catalog: AgentCatalog) -> Void)?
    /// Each Mac's newest catalog this connection read (``agentCatalog(on:models:)``), which carries what
    /// its New Tab picked last (acpmux `lastPicks`): New Agent Chat's plain tap opens in its last started
    /// folder (``options(on:)``) and a start fills what nobody picked from it (``macsLastCatalog(_:)``).
    var lastCatalogs: [String: AgentCatalog] = [:]
    /// The catalog this phone kept for a Mac (``AgentCatalogCache``): read until this connection reads one,
    /// so the first New Agent Chat after a relaunch opens where the Mac's last did.
    var keptCatalog: (@MainActor (_ macID: String) -> AgentCatalog?)?

    /// The Mac's newest catalog: this connection's read, else the one this phone kept.
    func macsLastCatalog(_ macID: String) -> AgentCatalog? {
        lastCatalogs[macID] ?? keptCatalog?(macID)
    }
    /// Creates whose answers were lost with the link, by creation key: the workspace key the Mac
    /// may hold with no tab (LiveKeyedCreation.swift `settleLater`). A Retry claims its entry.
    var unsettledCreations: [String: String] = [:]
    /// A creation whose first workspace closed before its Retry: the key the Retry made instead.
    var creationKeys: [String: String] = [:]
    /// The chat a keyed create started before its workspace (a Mac without the app tab start), by
    /// creation key, until its tab is made: a Retry names the same chat.
    var startedChats: [String: (harness: String, session: String)] = [:]

    /// Whether a Mac streams browser tabs: it said `browser-stream-v1`. A Mac that
    /// has not answered yet keeps the option (an older Mac's refusal then reads plainly).
    nonisolated static func streamsBrowser(_ capabilities: Set<String>?) -> Bool {
        capabilities.map { $0.contains("browser-stream-v1") || !$0.contains("removal-v1") } ?? true
    }

    public init(sync: WorkspaceSync, link: LinkController, acpmux: AcpmuxHub? = nil) {
        self.sync = sync
        self.link = link
        self.acpmux = acpmux
    }

    /// The Mac's acpmux client, once it exists (a Mac session makes both).
    func attach(acpmux: AcpmuxHub) {
        self.acpmux = acpmux
    }

    public func canCreate(on macID: String) -> Bool {
        link.target?.macID == macID && link.phase.isConnected && sync.isBound && sync.macID == macID
    }

    /// Whether this Mac can start an agent chat: its acpmux hub is attached. A hub that is not
    /// ready (the link just came up, or its channel failed or closed and is being reopened) never
    /// takes agents away: a start waits for it (``readyAgents()``), and a Mac that starts a tab's
    /// chat itself (``supportsAppTabStart(on:)``) needs no channel to open the tab (I62).
    private var canStartAgents: Bool { acpmux != nil }

    /// How long a start waits for this Mac's agents channel to come back before it says why (I62):
    /// the coordinator reopens a channel that failed or closed (``AcpmuxHub/onDown``), and a Mac app
    /// that just restarted its agents answers again within seconds.
    nonisolated static let agentsWait: Duration = .seconds(30)

    /// This Mac's acpmux once ready, waiting for it, bounded, instead of refusing at once; nil when
    /// it did not come back. A hub left down with nothing reopening it is asked to (``AcpmuxHub/onDown``).
    func readyAgents() async -> AcpmuxHub? {
        guard let acpmux else { return nil }
        if acpmux.isReady { return acpmux }
        if acpmux.connection == nil { acpmux.onDown?() }
        return await acpmux.waitUntilReady(timeout: Self.agentsWait, clock: ContinuousClock()) ? acpmux : nil
    }

    /// The outcome of a start whose Mac's agents stayed away for ``agentsWait``
    /// (``WorkspaceCreationError/agentsAwayText``).
    nonisolated static let agentsAway = WorkspaceCreationError.agentsAwayText

    /// Recent Directories are the folders of this Mac's workspaces (and the ones used here):
    /// the new workspace's terminal changes to it with `cd`, as the person would type, since
    /// the phone never sends a working directory (`cwd`) to the daemon.
    public func options(on macID: String) -> WorkspaceCreationOptions {
        // A plain tap opens at the Mac's default folder, as its New Workspace does. The
        // agent entry ("", the Mac's default agent) is New Agent Chat in a folder.
        WorkspaceCreationOptions(directories: true, agents: canStartAgents ? [""] : [], browser: true,
                                 cloneFromGit: false, tapUsesLastDirectory: false,
                                 agentsInAnyFolder: canStartAgents && supportsAppTabStart(on: macID),
                                 lastChatFolder: macsLastCatalog(macID)?.lastPicks?.startedFolder)
    }

    /// The Mac's New Agent Chat over Home: a new workspace whose only tab is the
    /// chat, in `request.directory` (any folder on the Mac, as the Mac's own: the phone
    /// refuses none, T45). The chat starts first, so a folder that
    /// is not trusted yet leaves no empty workspace behind; then `create-workspace`
    /// (an empty workspace) and `new-conversation-tab {workspace}`, which makes its
    /// first pane. Nothing new on the daemon lane.
    func createChatWorkspace(_ request: NewWorkspaceRequest, start: AgentChatStart, placeholder: Workspace,
                             client: DaemonClient, deadline: ContinuousClock.Instant) async throws -> Workspace {
        let folders = Set((sync.tree?.directories ?? [:]).values)
        // A plain New Agent Chat on a Mac that starts a tab's chat from its first message: any
        // folder, as on the Mac. The phone refuses none; the Mac's daemon judges the folder at the
        // first send (`agent-session-start`): a folder it can open starts there, the home folder
        // after the Mac's own "Start in your home folder?", and no folder is the workspace's own.
        if request.task == nil, supportsAppTabStart(on: request.macID) {
            let cwd = Self.macFolder(request.directory, known: folders)
            if request.directory?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false, cwd == nil {
                throw WorkspaceCreationError(Self.unknownFolder, isForPerson: true)
            }
            return try await createUnboundChatWorkspace(start, cwd: cwd, request: request, placeholder: placeholder,
                                                        client: client, deadline: deadline)
        }
        // Any folder on the Mac, not only one it has a workspace open in, and the home folder too:
        // the Mac's acpmux decides and its refusal shows as it comes (T45, Aziz:
        // "Everything should be allowed by default").
        guard let cwd = Self.macFolder(request.directory, known: folders) else {
            throw WorkspaceCreationError(Self.unknownFolder, isForPerson: true)
        }
        // A Retry of a create whose answer was lost reuses the chat its first try started, so the
        // keyed tab it sends again names the same chat (the Mac replays it) and no second chat runs.
        let (harness, session): (String, String)
        if let started = startedChats[request.creationKey] {
            (harness, session) = started
        } else {
            (harness, session) = try await startAgentSession(start, cwd: cwd, macID: request.macID)
            startedChats[request.creationKey] = (harness, session)
        }
        do {
            // Keyed: a create sent again over a link that came back makes no second workspace.
            let (key, _) = try await createKeyedChatWorkspace(name: placeholder.title, creationKey: request.creationKey,
                                                              agentSession: ["harness": harness, "session": session],
                                                              macID: request.macID, client: sync.daemon ?? client, deadline: deadline)
            if request.task != nil { taskSessions[key] = (session, cwd) }
            // `create-workspace` answered with the key, so the Mac has it: a fresh list that
            // leaves it out twice is a broken state, and a task start that the phone reports as
            // failed (its draft comes back) closes it, so no unprompted chat is left to start
            // again. A list that fails (the link, a channel that ended: WorkspaceSync's "Not
            // connected") proves nothing: the workspace stays, with no prompt sent, so nothing can
            // run twice, and Retry (the same keys) finishes it.
            let listed: Workspace?
            do {
                listed = try await listedWorkspace(key, macID: request.macID, deadline: deadline)
            } catch {
                taskSessions[key] = nil
                throw error
            }
            if let listed {
                finishCreation(request.creationKey)
                return listed
            }
            taskSessions[key] = nil
            if request.task != nil { _ = try? await client.request("close-workspace", params: ["key": key]) }
            throw WorkspaceCreationError("The new workspace didn't appear on the Mac")
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }

    /// New Task's prompt and images as the first message of the chat `create` made in
    /// `workspace`: acpmux `session/prompt`, once per `promptId`, as the chat's own Send does
    /// it, in its own task: acpmux answers only when the agent's turn ends, which nobody waits
    /// for. A failure is reported through `failed`, said by what the phone knows of it.
    public func sendTask(_ task: AgentTask, in workspace: Workspace,
                         failed: @escaping @MainActor (TaskDeliveryFailure) -> Void) throws {
        guard let (session, cwd) = taskSessions.removeValue(forKey: workspace.id) else {
            throw WorkspaceCreationError("The chat for this task isn't on the Mac.", isForPerson: true)
        }
        guard let acpmux else { throw WorkspaceCreationError(Self.agentsAway, isForPerson: true) }
        acpmux.beginFirstPrompt(session)
        // The chat's own prompt builder (photos inline, files uploaded to the session's folder and
        // linked), with no chat source: the chat's own is made when its page opens.
        let macName = link.target?.name ?? "the Mac"
        Task {
            // The agents channel may be coming back (I62): the task waits for it, bounded, as a
            // start does, instead of being refused at once.
            guard await self.readyAgents() != nil else {
                acpmux.endFirstPrompt(session)
                failed(.notSent(Self.agentsAway))
                return
            }
            let blocks: [JSONValue]
            do {
                blocks = try await AcpmuxSessionSource.promptBlocks(text: task.prompt, attachments: Self.taskAttachments(task),
                                                                    link: acpmux.macLink, cwd: cwd, macName: macName)
            } catch {
                // A file that couldn't be uploaded: nothing was sent, the task waits in the chat.
                acpmux.endFirstPrompt(session)
                failed(.notSent(AcpmuxSessionSource.message(error)))
                return
            }
            do {
                // On success the mark stays until the chat shows the task: a fast agent's reply can
                // come before the chat's records do (live run 16). The hub's cap ends stale marks.
                _ = try await acpmux.request("session/prompt", .object([
                    "sessionId": .string(session), "prompt": .array(blocks),
                    "_meta": .object(["acpmux": .object([
                        "promptId": .string(UUID().uuidString), "steer": .bool(false), "resend": .bool(false),
                    ])]),
                ]))
            } catch {
                // Not sent (or unknown): the chat stops saying it is starting. On success the
                // mark stays until the chat shows the task (its records can come after this reply).
                acpmux.endFirstPrompt(session)
                failed(Self.deliveryFailure(error))
            }
        }
    }

    /// What a failed first send means for the person: never sent (no connection: it can go again
    /// from the chat's composer), refused by the agent (its own answer, acpmux's RPC error), else
    /// unknown (a dropped link, a failed write, a cancel: the Mac may have it).
    static func deliveryFailure(_ error: any Error) -> TaskDeliveryFailure {
        let reason = AcpmuxSessionSource.message(error)
        if let link = error as? LinkError, link.code == "offline" { return .notSent(reason) }
        if error is AcpmuxConnection.RPCError { return .refused(reason) }
        return .uncertain(reason)
    }

    /// A task's photos and files as the chat's attachments (its prompt builder sends them).
    nonisolated static func taskAttachments(_ task: AgentTask) -> [AgentAttachment] {
        task.images.map { AgentAttachment(id: $0.id, kind: .image, name: "Photo", data: $0.data) }
            + task.files.map { AgentAttachment(id: $0.id, kind: .file, name: $0.name, data: $0.data) }
    }

    /// A terminal launch: uploads the task's photos and files to `cwd` (the workspace's folder),
    /// then types the agent's command into the new terminal (`send`, as the folder's `cd` line).
    /// Throws, closing nothing, when the agent has no CLI here or an upload fails; the caller
    /// closes the workspace it made.
    func launchInTerminal(_ task: AgentTask, surface: Int, cwd: String, client: DaemonClient) async throws {
        guard task.terminalLine() != nil else {
            throw WorkspaceCreationError("This agent can't open in a terminal from here. Open it as a chat.", isForPerson: true)
        }
        var paths: [String] = []
        let attachments = Self.taskAttachments(task)
        if !attachments.isEmpty {
            guard let macLink = acpmux?.macLink else {
                throw WorkspaceCreationError("Connect to the Mac to send the task's attachments.", isForPerson: true)
            }
            let macName = link.target?.name ?? "the Mac"
            for attachment in attachments {
                guard let data = attachment.data else { continue }
                let name = attachment.kind == .image ? "photo-\(attachment.id.prefix(8)).jpg" : attachment.name
                do {
                    paths.append(try await AcpmuxSessionSource.upload(.data(data), name: name, cwd: cwd, link: macLink, macName: macName))
                } catch {
                    // The phone's own words ("Couldn't send <file>…"), not the Mac's.
                    throw WorkspaceCreationError(AcpmuxSessionSource.message(error), isForPerson: true)
                }
            }
        }
        // One line: `cd` to the folder, then the agent only if that worked (never in another folder).
        guard let line = task.terminalLine(folder: cwd, attachmentPaths: paths) else { return }
        do {
            try WorkspaceSync.check(await client.request("send", params: ["surface": surface, "text": line]))
        } catch let error as DaemonReplyError {
            // The Mac answered no: nothing was typed. The caller closes the workspace.
            throw WorkspaceCreationError(error.message)
        } catch {
            // The reply was lost: the line may have run. The workspace stays (never a second agent).
            // Said inside "The task may have started on the Mac: …": the fragment.
            throw TerminalLaunchUncertain(message: AcpmuxSessionSource.reason(error))
        }
    }

    /// A terminal launch whose command may have reached the shell (its reply was lost).
    struct TerminalLaunchUncertain: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// A folder the phone can't name as a path on the Mac (`~/…` before the Mac said where its
    /// home is, or a relative path): never a rule of the Mac's, only a path to pick again.
    nonisolated static let unknownFolder = "cmux couldn't tell which folder on the Mac that is. Pick it again with Browse Folders."

    /// The absolute folder for a chat workspace: `directory` as one of the Mac's
    /// workspace folders (`known`, absolute), matched as given or as the phone
    /// shows it (`~/…`). Nil for any other folder.
    nonisolated static func chatFolder(_ directory: String?, known: Set<String>) -> String? {
        guard let directory = directory?.trimmingCharacters(in: .whitespacesAndNewlines), !directory.isEmpty else { return nil }
        if known.contains(directory) { return directory }
        return known.sorted().first { DaemonTree.abbreviated($0) == directory }
    }

    /// `directory` as an absolute folder on the Mac, for a chat the Mac's daemon judges: one of its
    /// workspace folders (``chatFolder(_:known:)``), an absolute folder (``absoluteFolder(_:)``), or
    /// `~` / `~/…` under the Mac's home folder, read from its workspace folders (`/Users/<name>/…`).
    /// Nil when it is none of these, or names no folder at all.
    nonisolated static func macFolder(_ directory: String?, known: Set<String>) -> String? {
        if let folder = chatFolder(directory, known: known) ?? absoluteFolder(directory) { return folder }
        guard let directory = directory?.trimmingCharacters(in: .whitespacesAndNewlines),
              directory == "~" || directory.hasPrefix("~/"),
              !directory.split(separator: "/").contains(".."),
              let home = macHomeFolder(of: known) else { return nil }
        let rest = directory.dropFirst(1).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return rest.isEmpty ? home : "\(home)/\(rest)"
    }

    /// The Mac's home folder, from its workspace folders: the home most of them sit in (ties by name).
    nonisolated static func macHomeFolder(of known: Set<String>) -> String? {
        let counts = Dictionary(known.compactMap(macHome).map { ($0, 1) }, uniquingKeysWith: +)
        return counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.first?.key
    }

    /// The home folder `path` sits in (`/Users/<name>` or `/home/<name>`), else nil.
    nonisolated static func macHome(of path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 3, parts[0].isEmpty, parts[1] == "Users" || parts[1] == "home", !parts[2].isEmpty,
              parts[2] != "Shared" else { return nil }
        return "/\(parts[1])/\(parts[2])"
    }

    /// `directory` when it is an absolute folder (`/…`, no `..` part), else nil.
    nonisolated static func absoluteFolder(_ directory: String?) -> String? {
        guard let directory = directory?.trimmingCharacters(in: .whitespacesAndNewlines), directory.hasPrefix("/"),
              !directory.split(separator: "/").contains("..") else { return nil }
        return directory
    }

    /// The line the new terminal runs for `directory` ("~/x" or "/x"): `cd` to it, then a
    /// clear screen, as a new workspace in that folder starts on the Mac. Nil for home.
    nonisolated static func changeDirectoryLine(_ directory: String) -> String? {
        let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "~", trimmed != "~/" else { return nil }
        // The line is typed into a real shell: a character its line editor acts on (control
        // and format characters, DEL), a backslash (fish quotes) or `!` (csh history) could
        // edit the line or leave the quotes, so such a folder is never typed.
        guard WorkspaceFolderPath.isTypable(trimmed) else { return nil }
        func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        if trimmed.hasPrefix("~/") { return "cd ~/\(quoted(String(trimmed.dropFirst(2)))) && clear\n" }
        guard trimmed.hasPrefix("/") else { return nil }
        return "cd \(quoted(trimmed)) && clear\n"
    }

    public func create(_ request: NewWorkspaceRequest, placeholder: Workspace) async throws -> Workspace {
        try await create(request, placeholder: placeholder, deadline: .now + Self.creationWait)
    }

    /// ``create(_:placeholder:)`` waiting for the Mac until `deadline` (tests shorten it).
    func create(_ request: NewWorkspaceRequest, placeholder: Workspace, deadline: ContinuousClock.Instant) async throws -> Workspace {
        // A link that is just coming up (or back) is waited for, not refused at once.
        guard let client = await boundClient(on: request.macID, until: deadline) else {
            throw WorkspaceCreationError("This iPhone isn't connected to the Mac right now.", isForPerson: true,
                                         kind: .notConnected, retrySafe: true)
        }
        if case .agent(let harness) = request.start {
            do {
                return try await createChatWorkspace(request, start: AgentChatStart(harness: harness.isEmpty ? nil : harness,
                                                                                    model: request.task?.model,
                                                                                    effort: request.task?.effort,
                                                                                    mode: request.task?.mode,
                                                                                    options: request.task?.options ?? [:]),
                                                     placeholder: placeholder, client: client, deadline: deadline)
            } catch {
                // No Retry finishes a creation the Mac refused or that can't be sent again: none
                // of its keys or its started chat is kept for one.
                if (error as? WorkspaceCreationError)?.retrySafe != true { finishCreation(request.creationKey) }
                throw error
            }
        }
        do {
            // One screen, one pane, one terminal at the daemon's default
            // directory; the new workspace becomes the active one.
            let reply = try WorkspaceSync.check(await client.request("new-workspace", params: ["name": placeholder.title]))
            guard let surface = (reply["data"] as? [String: Any])?["surface"] as? Int else {
                throw WorkspaceCreationError("The Mac didn't say which workspace it created")
            }
            var opening = DaemonTree.tabID(surface: surface)
            if request.task?.launch != .terminal, let directory = request.directory, let line = Self.changeDirectoryLine(directory) {
                _ = try? await client.request("send", params: ["surface": surface, "text": line])
            }
            if let task = request.task, task.launch == .terminal {
                // New Task in a terminal: the agent's CLI, in the folder the `cd` line went to.
                let folders = Set((sync.tree?.directories ?? [:]).values)
                let cwd = Self.chatFolder(request.directory, known: folders) ?? request.directory ?? "~"
                do {
                    try await launchInTerminal(task, surface: surface, cwd: cwd, client: client)
                } catch let uncertain as TerminalLaunchUncertain {
                    // Maybe running: the workspace stands; the person checks it (no draft comes back).
                    let tree = try? await sync.listNow()
                    if let made = tree?.workspaces.first(where: { $0.tabStubs.contains { $0.id == opening } }) { return made }
                    throw WorkspaceCreationError("The task may have started on the Mac: \(uncertain.message). Check its workspaces before starting it again.",
                                                 isForPerson: true, mayHaveStarted: true)
                } catch {
                    // The phone reports this start as failed (its draft comes back): the
                    // workspace goes too, with nothing running in it.
                    if let made = try? await sync.listNow().workspaces.first(where: { $0.tabStubs.contains { $0.id == opening } }) {
                        _ = try? await client.request("close-workspace", params: ["key": made.id])
                    }
                    throw error
                }
                // Typed: the agent runs from here, so no failure below hands the task back.
                do {
                    let tree = try await sync.listNow()
                    if let made = tree.workspaces.first(where: { $0.tabStubs.contains { $0.id == opening } }) { return made }
                    throw WorkspaceCreationError("The new workspace didn't appear on the Mac")
                } catch {
                    throw WorkspaceCreationError("The task started on the Mac, but its workspace didn't show here: \(AcpmuxSessionSource.reason(error)). Check its workspaces before starting it again.",
                                                 isForPerson: true, mayHaveStarted: true)
                }
            }
            if request.start == .browser {
                // No pane: the active pane, which is the new workspace's. If
                // the Mac has no browser runtime the workspace still stands,
                // and opens on its terminal.
                if let browser = try? WorkspaceSync.check(await client.request("new-browser-tab", params: ["url": "about:blank"])),
                   let id = (browser["data"] as? [String: Any])?["surface"] as? Int {
                    opening = DaemonTree.tabID(surface: id)
                }
            }
            let tree = try await sync.listNow()
            guard let created = tree.workspaces.first(where: { $0.tabStubs.contains { $0.id == opening } })
                ?? tree.workspaces.first(where: { $0.tabStubs.contains { $0.id == DaemonTree.tabID(surface: surface) } }) else {
                throw WorkspaceCreationError("The new workspace didn't appear on the Mac")
            }
            return created
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        } catch let error as LinkError {
            // Not keyed (`new-workspace`): the Mac may have made it, so no Retry.
            throw WorkspaceCreationError(UserFacingError.message(error), isForPerson: true, kind: .lostConnection)
        }
    }

    /// The Mac's Duplicate Workspace (`workspace.duplicate`) and Duplicate Workspace Without
    /// Browser Tabs (`workspace.duplicateTerminalsOnly`): its layout, tabs, color and icon,
    /// from lines a phone already sends (LiveWorkspaceDuplicate.swift).
    public func duplicate(_ workspace: Workspace, browsers: Bool) async throws -> Workspace {
        guard canManage(on: workspace.macID), let client = sync.daemon, let tree = sync.tree else {
            throw WorkspaceCreationError("Not connected")
        }
        guard !workspace.isHome else { throw WorkspaceCreationError("Home has no duplicate.", isForPerson: true) }
        // The Mac's own copy of the workspace now (its layout is the tree's, not a stale row's).
        let current = (tree.workspaces.first { $0.id == workspace.id }) ?? workspace
        // Pages only where the Mac can open them, so no pane keeps a placeholder shell for one.
        let pages = browsers && Self.streamsBrowser(capabilities(workspace.macID))
        let blueprint = Self.duplicateBlueprint(current, directories: tree.directories, browsers: pages)
        do {
            return try await buildDuplicate(blueprint, name: current.title, color: current.colorHex, icon: current.icon, on: client)
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }

    /// The daemon lane allows `rename-workspace` and `close-workspace` on
    /// the linked Mac.
    public func canManage(on macID: String) -> Bool { canCreate(on: macID) }

    public func rename(_ workspace: Workspace, to title: String) async throws {
        try await send("rename-workspace", workspace, name: title)
    }

    public func close(_ workspace: Workspace) async throws {
        try await send("close-workspace", workspace, name: nil)
    }

    // MARK: Tabs

    /// Terminal and browser tabs need only the daemon lane; an agent tab also
    /// needs acpmux ready to start its session. One model-agnostic agent entry,
    /// as the Mac's New Agent Chat: the Mac's default agent, or one chosen from
    /// its catalog (`agentCatalog`).
    public func tabKinds(on macID: String) -> [NewTabKind] {
        guard canManage(on: macID) else { return [] }
        // Never taken away while the agents channel comes back (I62): opening the tab waits for it,
        // or needs none on a Mac that starts a tab's chat itself.
        let agents: [NewTabKind] = canStartAgents ? [.agentChat] : []
        return agents + [.terminal] + (Self.streamsBrowser(capabilities(macID)) ? [.browser] : [])
    }

    /// What the phone shows but can't open yet, with why: an older Mac that does not stream
    /// browser tabs. Never agents (I62, Aziz: no "Agents on <Mac> aren't connected" toast): a new
    /// chat opens and starts once the Mac's agents channel is back.
    public func unavailableTabKinds(on macID: String) -> [(kind: NewTabKind, reason: String)] {
        guard canManage(on: macID) else { return [] }
        var out: [(kind: NewTabKind, reason: String)] = []
        if !Self.streamsBrowser(capabilities(macID)) {
            out.append((.browser, Self.browserUpdateReason))
        }
        return out
    }

    /// Why no tab opens on `macID` now, from the link and the Mac's list alone (nil: it opens).
    /// Physical only: nothing here is a phone-side rule (T45).
    public func newTabBlock(on macID: String) -> NewTabBlock? {
        if canCreate(on: macID) { return nil }
        return Self.newTabBlock(linkedHere: link.target?.macID == macID, phase: link.phase)
    }

    /// `newTabBlock` for a link to `macID` (`linkedHere`: the link targets it) in `phase`.
    nonisolated static func newTabBlock(linkedHere: Bool, phase: LinkMachine.Phase) -> NewTabBlock {
        guard linkedHere else { return .notConnected }
        switch phase {
        case .connected: return .loading
        case .signedOut: return .signedOut
        case .macOffline: return .offline
        case .connecting, .waiting: return phase.isRedialing ? .reconnecting : .offline
        case .idle: return .notConnected
        }
    }

    /// An older Mac (its hostd does not say `browser-stream-v1`).
    public static let browserUpdateReason = "Update cmux on your Mac to open browser tabs from your phone."

    /// The Mac's agents now: `_acpmux/harnesses`, and `_acpmux/models` when it answers.
    public func agentCatalog(on macID: String) async throws -> AgentCatalog {
        try await agentCatalog(on: macID, models: true)
    }

    /// `models: false` for a start that names no model: the harness list alone decides it.
    func agentCatalog(on macID: String, models withModels: Bool) async throws -> AgentCatalog {
        guard canManage(on: macID) else { throw WorkspaceCreationError("Not connected") }
        guard let acpmux = await readyAgents() else { throw WorkspaceCreationError(Self.agentsAway, isForPerson: true) }
        // Both asked at once: one round trip over a relayed link, not two.
        async let modelsReply: JSONValue? = withModels
            ? (try? await acpmux.request("_acpmux/models", .object([:]), timeout: .seconds(10))) : nil
        let harnesses: JSONValue
        do {
            harnesses = try await acpmux.request("_acpmux/harnesses", .object([:]), timeout: .seconds(15))
        } catch {
            _ = await modelsReply
            // Not for the person as is: a refusal shows as "<Mac> said: …", a link failure not at all.
            throw agentChatsRefusal(error) ?? WorkspaceCreationError(AcpmuxSessionSource.reason(error))
        }
        let models = await modelsReply
        let catalog = AgentCatalog(harnesses: harnesses, models: models)
        lastCatalogs[macID] = catalog
        if models != nil { catalogRead?(macID, catalog) }
        // Every answer carries the New Agent Chat trio, with or without models.
        trioRead?(macID, catalog)
        return catalog
    }

    /// The Mac refused this iPhone's agent chats (the person removed it from the Mac, or the
    /// Mac's cmux is older than this iPhone's lane): the phone's own sentence naming this Mac,
    /// written for the person (``AgentStartCopy/refusal(_:mac:)``); nil for any other error.
    func agentChatsRefusal(_ error: any Error) -> WorkspaceCreationError? {
        guard let refused = AgentStartCopy.refusal((error as? AcpmuxConnection.RPCError)?.reason, mac: link.target?.name) else {
            return nil
        }
        return WorkspaceCreationError(refused, isForPerson: true)
    }

    /// Opens the tab on the Mac in the workspace's active pane, then waits
    /// until the Mac lists it, so the phone shows only what the Mac has:
    /// - terminal: `new-tab` (the Mac's default shell; no program, folder or env from the phone);
    /// - browser: `new-browser-tab about:blank`;
    /// - agent: acpmux `session/new` in the workspace's folder (asking
    ///   policy, no MCP servers; acpmux's remote guard checks the folder),
    ///   then `new-conversation-tab` showing that session (cmux-mobile-host records
    ///   it as this Mac's own chat).
    public func createTab(_ kind: NewTabKind, in workspace: Workspace) async throws -> WorkspaceTab {
        guard canManage(on: workspace.macID), let client = sync.daemon else {
            throw WorkspaceCreationError("Not connected")
        }
        guard let pane = sync.tree?.panes[workspace.id] else {
            throw WorkspaceCreationError("The Mac hasn't listed this workspace's panes")
        }
        do {
            let reply: Data
            switch kind {
            case .terminal:
                reply = try await client.request("new-tab", params: ["pane": pane])
            case .browser:
                reply = try await client.request("new-browser-tab", params: ["url": "about:blank", "pane": pane])
            case .agent(let start) where supportsAppTabStart(on: workspace.macID):
                // The tab opens at once, unbound, as the Mac's New Tab does; its first message
                // starts the chat (``startAppTab``) with these picks.
                var agent: [String: Any] = [:]
                if let harness = start.harness, !harness.isEmpty { agent["harness"] = harness }
                let cwd = workspace.tabs.lazy.compactMap { self.sync.tree?.directories[$0.id] }.first
                // Its agent starts warming now, beside the tab's create: by the first Send it is up.
                let warm = prewarmAgent(start, cwd: cwd, macID: workspace.macID)
                do {
                    reply = try await client.request("new-conversation-tab", params: ["pane": pane, "agent_session": agent])
                } catch {
                    releasePrewarm(warm)
                    throw error
                }
                if let surface = ((try? WorkspaceSync.check(reply))?["data"] as? [String: Any])?["surface"] as? Int {
                    pendingTabStarts[DaemonTree.tabID(surface: surface)] = (start, cwd, warm)
                } else {
                    // No tab to start the chat in: nothing will take the warm agent.
                    releasePrewarm(warm)
                }
            case .agent(let start):
                let (harness, session) = try await startAgentSession(start, in: workspace)
                reply = try await client.request("new-conversation-tab", params: [
                    "pane": pane,
                    "agent_session": ["harness": harness, "session": session],
                ])
            }
            guard let surface = (try WorkspaceSync.check(reply)["data"] as? [String: Any])?["surface"] as? Int else {
                throw WorkspaceCreationError("The Mac didn't say which tab it opened")
            }
            let id = DaemonTree.tabID(surface: surface)
            TabLaunchTrace.shared.markLatest(kind: Self.traceKind(kind), "mac_created")
            // The Mac's change event usually lands before its reply: a tree that already lists the
            // tab binds it now, without a whole list-workspaces round trip after the create.
            if let tree = sync.tree, let tab = Self.listed(id, in: workspace.id, tree: tree) {
                return tab
            }
            let tree = try await sync.listNow()
            guard let tab = Self.listed(id, in: workspace.id, tree: tree) else {
                throw WorkspaceCreationError("The new tab didn't appear on the Mac")
            }
            return tab
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }

    /// A tab the Mac's list has: in its workspace first, else anywhere (a move raced the create).
    static func listed(_ id: String, in workspaceID: String, tree: DaemonTree) -> WorkspaceTab? {
        tree.workspaces.first(where: { $0.id == workspaceID })?.tabs.first(where: { $0.id == id })
            ?? tree.workspaces.tab(id: id)
    }

    /// A new chat's agent starts warming at the New Tab pick, as the Mac's New Tab page warms one
    /// while the person types (webviews `newChatPrewarm.ts`): acpmux's session pool starts an agent
    /// of exactly this harness, model and folder (`_acpmux/prewarm`, `immediate`), and the first
    /// message's start (``startAppTab``, the daemon's `session/new`) takes it, waiting for it when
    /// it is still starting. Without it, that start spawned the agent host, the harness and its
    /// tool servers only after Send: 2-4 s the person watched. The pool bounds the cost (one
    /// hinted agent per harness, idle exit). Never awaited; a Mac that declines (an older acpmux,
    /// Full access off, the pool off, a folder it may not warm in) starts the chat cold as before.
    ///
    /// The agent warmed is the one the first message will start: what nobody picked is filled from
    /// the Mac's last picks as ``startAppTab`` fills it (``AgentChatStart/fillingMacsLastPicks``),
    /// since the pool's key includes harness and model. Returns the hint, which
    /// ``releasePrewarm(_:)`` takes back after it was sent.
    @discardableResult
    func prewarmAgent(_ start: AgentChatStart, cwd: String?, macID: String) -> PrewarmHandle? {
        guard let cwd = Self.absoluteFolder(cwd), let acpmux else { return nil }
        let warm = start.fillingMacsLastPicks(catalog: macsLastCatalog(macID), folder: cwd, tabHarness: start.harness).start
        return Task { @MainActor in
            // The folder as the start will name it: the daemon's start replaces it with
            // `acp.trust.get`'s `cwd` (links resolved), and the pool matches folders exactly, so a
            // folder reached through a link (`/tmp`, a linked project) warmed under its shell path
            // would never be taken.
            let params = Self.prewarmParams(warm, cwd: await acpmux.resolvedFolder(cwd) ?? cwd)
            let answer: String
            do {
                let reply = try await acpmux.request("_acpmux/prewarm", .object(params), timeout: .seconds(10))
                answer = (try? JSONEncoder().encode(reply)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            } catch {
                answer = "declined: \(UserFacingError.message(error))"
            }
            TabLaunchTrace.shared.markLatest(kind: "agent", "prewarm", detail: answer)
            return params
        }
    }

    /// Takes ``prewarmAgent(_:cwd:macID:)``'s hint back (the chat closed unsent), as the Mac's New Tab
    /// page does (`NewChatPrewarm.abandon`): the warm agent ends unless another chat wants it.
    /// It waits for that hint to be sent first, so a create that fails at once never sends the
    /// release ahead of the hint (which would leave the agent warm), and names exactly what was warmed.
    func releasePrewarm(_ warm: PrewarmHandle?) {
        guard let warm, let acpmux else { return }
        Task { @MainActor in
            guard var params = await warm.value else { return }
            params["immediate"] = nil
            params["release"] = .bool(true)
            _ = try? await acpmux.request("_acpmux/prewarm", .object(params), timeout: .seconds(10))
        }
    }

    /// A sent ``prewarmAgent(_:cwd:macID:)`` hint: its request once sent.
    typealias PrewarmHandle = Task<[String: JSONValue]?, Never>

    /// ``prewarmAgent(_:cwd:macID:)``'s request: what the daemon's start will name, so the warm agent's
    /// pool key is the start's (harness, model, folder); no harness is acpmux's default agent.
    nonisolated static func prewarmParams(_ start: AgentChatStart, cwd: String) -> [String: JSONValue] {
        var params: [String: JSONValue] = ["cwd": .string(cwd), "immediate": .bool(true)]
        if let harness = start.harness, !harness.isEmpty { params["harness"] = .string(harness) }
        if let model = start.model, !model.isEmpty { params["model"] = .string(model) }
        return params
    }

    /// The kind a ``TabLaunchTrace`` launch of `kind` names.
    static func traceKind(_ kind: NewTabKind) -> String {
        switch kind {
        case .terminal: "terminal"
        case .browser: "browser"
        case .agent: "agent"
        }
    }

    /// The new chat's acpmux session, in the folder the Mac gives the workspace's new chats
    /// (``macStartFolder(of:)``): the harness the start names, else the Mac's default agent (or
    /// the first one a phone may start); then its model, when one was chosen, with
    /// `session/set_model` as the Mac's New Tab page does. A Mac whose daemon predates that
    /// answer: a terminal tab's folder, as before; with none, the person is told to update cmux
    /// on the Mac (never to open a terminal tab first).
    private func startAgentSession(_ start: AgentChatStart, in workspace: Workspace) async throws -> (harness: String, session: String) {
        guard await readyAgents() != nil else { throw WorkspaceCreationError(Self.agentsAway, isForPerson: true) }
        if let cwd = await macStartFolder(of: workspace) {
            return try await startAgentSession(start, cwd: cwd, macID: workspace.macID)
        }
        let directories = sync.tree?.directories ?? [:]
        guard let cwd = workspace.tabs.lazy.compactMap({ directories[$0.id] }).first else {
            throw WorkspaceCreationError(Self.startFolderUpdate, isForPerson: true)
        }
        return try await startAgentSession(start, cwd: cwd, macID: workspace.macID)
    }

    /// Where a new chat of `workspace` starts, by the Mac's own answer (`workspace.agent_start.get`,
    /// cmux-tui-core `state/agent_start.rs`), the one its New Agent Chat reads: the workspace's
    /// chosen folder, else a terminal tab's project folder, else the workspace's own private
    /// folder, which acpmux makes for the chat (I17). The phone never decides it. Nil when the
    /// Mac gives no answer (an older daemon or phone link).
    ///
    /// Only the Mac's own refusal (an older lane says the operation is not for a phone) means an
    /// older Mac. A question the link lost or that went unanswered in time is asked once more
    /// (I17: a slow Mac's timeout read as an old one, and the new chat was refused).
    func macStartFolder(of workspace: Workspace) async -> String? {
        guard let resource = workspace.resourceID else { return nil }
        for attempt in 1...Self.startFolderAttempts {
            guard let client = sync.daemon else { return nil }
            do {
                let line = try await client.resourceRequest("workspace.agent_start.get", params: ["workspace": resource],
                                                            deadline: startFolderDeadline)
                return Self.startFolder(answer: try WorkspaceSync.checkResource(line))
            } catch let refusal as DaemonReplyError {
                creationLog.error("workspace.agent_start.get refused: \(String(describing: refusal), privacy: .public)")
                return nil
            } catch {
                creationLog.error("workspace.agent_start.get try \(attempt): \(String(describing: error), privacy: .public)")
                if Task.isCancelled { return nil }
            }
        }
        return nil
    }

    /// How many times the folder question is asked when the link loses it or it goes unanswered.
    nonisolated static let startFolderAttempts = 2

    /// An older Mac gives no folder to a workspace without one (its daemon or phone link predates
    /// `workspace.agent_start.get` on the phone's lane).
    nonisolated static let startFolderUpdate = "Update cmux on this Mac to start chats in this workspace from your iPhone."

    /// The folder of a `workspace.agent_start.get` response (`result.cwd`, absolute), else nil.
    nonisolated static func startFolder(answer response: [String: Any]) -> String? {
        guard let cwd = (response["result"] as? [String: Any])?["cwd"] as? String, cwd.hasPrefix("/") else { return nil }
        return cwd
    }

    /// The new chat's acpmux session in `cwd` (an absolute folder on the Mac).
    func startAgentSession(_ start: AgentChatStart, cwd: String, macID: String) async throws -> (harness: String, session: String) {
        guard let acpmux = await readyAgents() else { throw WorkspaceCreationError(Self.agentsAway, isForPerson: true) }
        let catalog = try await agentCatalog(on: macID, models: start.model != nil)
        // The mode nobody picked: the Mac's last for the agent, set quietly (``startsInMode``).
        let filledMode = catalog.resolve(start, folder: cwd).flatMap { resolved in
            AgentChatStart(harness: resolved.harness.id, model: resolved.model, mode: start.mode)
                .fillingMacsLastPicks(catalog: catalog, folder: cwd).mode
        }
        guard let (choice, model) = catalog.resolve(start, folder: cwd) else {
            if let id = start.harness, let reason = catalog.harness(id)?.unavailableReason {
                throw WorkspaceCreationError(reason, isForPerson: true)
            }
            throw WorkspaceCreationError(catalog.unavailableReason ?? "No agent on this Mac can start a chat right now.", isForPerson: true)
        }
        let reply: JSONValue
        do {
            reply = try await acpmux.request("session/new", Self.sessionNewParams(cwd: cwd, harness: choice.id), timeout: .seconds(90))
        } catch let error as AcpmuxConnection.RPCError where error.reason == "trust.pending" || error.reason == "trust.untrusted" {
            // The refused start made nothing on the Mac, so Retry is safe and asks again. The folder
            // is the one acpmux judged (`data.cwd`, links followed): a link to `/` or to the home
            // folder is that folder, for the question and the Trust Folder it records (T45 review
            // of #75803 at fe8c383a).
            let folder = Self.refusedFolder(error.cwd, asked: cwd)
            let place = Self.trustPlace(of: folder)
            // `/` and the folders above the home folders are never asked about, and no Retry: no
            // answer on the Mac starts a chat there (its pane, its daemon and acpmux's home rule).
            guard place != .aboveHome else {
                throw WorkspaceCreationError(AgentStartCopy.aboveHome(folder), isForPerson: true)
            }
            // No trip to the Mac (T45): the start carries the Mac's trust question, which the phone
            // asks as the Mac's pane does (``WorkspaceCreator/askingTrust(_:)``): for a user's home
            // folder after "Start in this home folder?", and for a folder it can't place too, which
            // acpmux's own home rule then judges. `trust.untrusted` is also the agent's own level
            // (Codex's `trust_level`), so "You marked … Don't Trust" only for the person's own
            // decision on the Mac (`acp.trust.get`), as an app tab's start reads it.
            var marked = false
            if error.reason == "trust.untrusted" { marked = (try? await acpmux.isMarkedUntrusted(folder)) == true }
            let ask = FolderTrustAsk(macID: macID, folder: folder, agent: choice.name, marked: marked, home: place == .home,
                                     notRecorded: AgentStartCopy.trustNotRecorded(link.target?.name ?? AgentStartCopy.macFallbackName))
            // These words show only after Not Now.
            throw WorkspaceCreationError(ask.marked ? Self.markedUntrusted(folder: ask.folderName)
                                                    : Self.notTrustedYet(folder: ask.folderName, agent: choice.name),
                                         isForPerson: true, retrySafe: true, trustAsk: ask)
        } catch let error as AcpmuxConnection.RPCError where error.reason == "route.unavailable" {
            throw WorkspaceCreationError(Self.routeUnavailable(error.message), isForPerson: true)
        } catch {
            // Not for the person as is: a refusal shows as "<Mac> said: …", a link failure not at all.
            throw agentChatsRefusal(error) ?? WorkspaceCreationError(AcpmuxSessionSource.reason(error))
        }
        guard let session = reply["sessionId"]?.stringValue, !session.isEmpty else {
            throw WorkspaceCreationError("The Mac didn't start the chat")
        }
        // The chat stands on the harness's default model if the Mac refuses this one, and on the
        // agent's own value for any other pick it refuses; the chat says why when it opens.
        var refused: [String] = []
        if let model {
            do {
                _ = try await acpmux.request("session/set_model", .object(["sessionId": .string(session), "modelId": .string(model)]),
                                             timeout: .seconds(20))
            } catch {
                let said = AcpmuxSessionSource.message(error)
                creationLog.error("set_model \(model, privacy: .public) refused: \(said, privacy: .public)")
                refused.append(said)
            }
        }
        let settingsRefused = await Self.applyStartSettings(start, to: session, choice: choice, catalog: catalog) { method, params in
            _ = try await acpmux.request(method, params, timeout: .seconds(20))
        }
        refused += settingsRefused
        if let filledMode { await Self.startsInMode(filledMode, session: session, acpmux: acpmux) }
        acpmux.noteStartedHere(session)
        acpmux.noteRefusedPicks(refused, session: session)
        return (choice.id, session)
    }

    /// The new chat's `session/new`, as the Mac's own (webviews `newSessionParams`): its folder and
    /// agent, and no policy, so the Mac's start level (the person's default permission mode)
    /// decides. The phone forces no asking policy of its own (T45, Aziz: "Everything
    /// should be allowed by default"); the mode the person picked follows (``applyStartSettings``).
    /// `openedForPerson`: the person's chat, as the Mac pane's, so it takes the warm agent the Mac
    /// keeps for its next chat (the phone's link proves no person to acpmux; without it the chat
    /// was a script's and always started cold).
    nonisolated static func sessionNewParams(cwd: String, harness: String) -> JSONValue {
        .object([
            "cwd": .string(cwd), "mcpServers": .array([]),
            "_meta": .object(["acpmux": .object(["harness": .string(harness), "openedForPerson": .bool(true)])]),
        ])
    }

    /// The effort, mode and options the phone picked, set on the new chat before its first prompt,
    /// each only when the Mac offers it (as the Mac's composer applies its held picks). A refusal
    /// leaves the agent's own value: the chat stands, as with a refused model. Returns the Mac's
    /// words for each refusal, and a note for each pick the Mac's agent no longer lists, for the
    /// chat to show (T45: none is dropped without a word), each pick named as the catalog names it
    /// (`catalog`: the Mac's other agents, for a pick this one no longer lists).
    @discardableResult
    static func applyStartSettings(_ start: AgentChatStart, to session: String, choice: AgentHarnessChoice,
                                   catalog: AgentCatalog? = nil,
                                   send: @Sendable (String, JSONValue) async throws -> Void) async -> [String] {
        var requests: [(String, JSONValue)] = []
        var notListed: [String] = []
        let names = PickNames(choice, catalog: catalog)
        if let effort = start.effort {
            if choice.efforts(model: start.model).contains(where: { $0.id == effort }) {
                // acpmux finds the agent's own effort option for `effort` (`model_options.rs`).
                requests.append(("session/set_config_option", .object([
                    "sessionId": .string(session), "configId": .string(choice.effortOption?.id ?? "effort"), "value": .string(effort),
                ])))
            } else {
                notListed.append(names.effort(effort))
            }
        }
        // The chat starts in the person's own start mode, as on the Mac, and moves to any mode its
        // harness reports that the person picked, Bypass permissions too (T45). The Mac decides it.
        if let mode = start.mode {
            if choice.reportedModes.contains(where: { $0.id == mode }) {
                requests.append(("session/set_mode", .object(["sessionId": .string(session), "modeId": .string(mode)])))
            } else {
                notListed.append(names.mode(mode))
            }
        }
        for (id, value) in start.options.sorted(by: { $0.key < $1.key }) {
            guard choice.configOptions.first(where: { $0.id == id })?.choices.contains(where: { $0.id == value }) == true else {
                notListed.append(names.option(id, value))
                continue
            }
            requests.append(("session/set_config_option", .object([
                "sessionId": .string(session), "configId": .string(id), "value": .string(value),
            ])))
        }
        var refused = notListed.map { Self.pickNotListed($0, agent: choice.name) }
        for (method, params) in requests {
            do {
                try await send(method, params)
            } catch {
                let said = AcpmuxSessionSource.message(error)
                creationLog.error("\(method, privacy: .public) refused: \(said, privacy: .public)")
                refused.append(said)
            }
        }
        return refused
    }

    /// A pick the Mac's agent no longer lists (its catalog changed after the picker showed it):
    /// the chat starts on the agent's own value and says which pick it couldn't apply.
    nonisolated static func pickNotListed(_ pick: String, agent: String) -> String {
        AgentStartCopy.pickNotOffered(pick, agent: agent)
    }

    /// Picks a new tab's chat couldn't apply because the Mac's agent list didn't answer, or didn't
    /// name the chat's agent: the chat starts on the agent's own values and says so.
    nonisolated static func picksNotRead(_ picks: [String]) -> String {
        AgentStartCopy.picksNotRead(picks)
    }

    /// The effort, mode and options `start` picked, as ``pickNotListed(_:agent:)`` names them.
    nonisolated static func pickNames(_ start: AgentChatStart, names: PickNames = PickNames(nil)) -> [String] {
        var picks: [String] = []
        if let effort = start.effort { picks.append(names.effort(effort)) }
        if let mode = start.mode { picks.append(names.mode(mode)) }
        picks += start.options.sorted(by: { $0.key < $1.key }).map { names.option($0.key, $0.value) }
        return picks
    }

    /// acpmux could not reach the model service the agent's route needs (`route.unavailable`):
    /// the cmux model service on the Mac (its local router) is not running or not signed in.
    /// Said plainly, without the Mac's command line.
    nonisolated static func routeUnavailable(_ detail: String) -> String {
        if detail.contains("not connected") {
            return "cmux's model service isn't signed in on the Mac. Open cmux on the Mac, then try again, or choose another agent."
        }
        return "cmux's model service isn't running on the Mac. Quit and reopen cmux on the Mac, then try again, or choose another agent."
    }

    /// A start acpmux holds for a folder nobody answered the trust question for, after the person
    /// chose Not Now (or nothing could ask): the start asks it again on the next try.
    nonisolated static func notTrustedYet(folder: String, agent: String = "Claude") -> String {
        AgentStartCopy.notTrustedYet(agent, folder: folder)
    }

    /// A start acpmux refused for a folder the person marked Don't Trust, after Not Now.
    nonisolated static func markedUntrusted(folder: String) -> String {
        AgentStartCopy.markedUntrusted(folder)
    }

    /// `close-surface` on the Mac, then `close-terminal` for the tab's own
    /// terminal, then a fresh list. `close-surface` only detaches a terminal
    /// (the daemon reaps a tab-less one after its grace period, so the Mac
    /// listed it running 50 s after the close, V5-5); the phone has no undo
    /// and its close question says the program stops, so the terminal ends
    /// at once (T-TABS-08), unless another tab still shows it. A refused
    /// `close-terminal` leaves the reap to the daemon: the tab is closed.
    public func closeTab(_ tab: WorkspaceTab, in workspace: Workspace) async throws {
        guard canManage(on: workspace.macID), let client = sync.daemon else {
            throw WorkspaceCreationError("Not connected")
        }
        guard let surface = sync.tree?.surfaces[tab.id] else {
            throw WorkspaceCreationError("The Mac doesn't list this tab")
        }
        let terminals = await terminalsEnded(byClosing: [tab.id], on: client)
        do {
            try WorkspaceSync.check(await client.request("close-surface", params: ["surface": surface]))
            // A chat closed before its first message: the agent warmed for it goes back now.
            if let unstarted = pendingTabStarts.removeValue(forKey: tab.id) { releasePrewarm(unstarted.warm) }
            await end(terminals, on: client)
            _ = try? await sync.listNow()
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }

    /// The terminals to end when `tabs` close together: those the list names
    /// (`DaemonTree.terminalsEndedByClosing`), and for a tab whose row names none (the second slim
    /// row, `list-workspaces-slim-v2`) the one the Mac says it shows, asked by the tab before it
    /// closes (`resolve-terminal {tab}`, `terminal-by-tab-v1`). A daemon without that capability, a
    /// refusal or no answer ends none: the daemon reaps a terminal no tab shows after its grace.
    func terminalsEnded(byClosing tabs: [String], on client: DaemonClient) async -> [DaemonTree.TerminalRef] {
        guard let tree = sync.tree else { return [] }
        var ended = tree.terminalsEndedByClosing(tabs)
        guard sync.daemonCapabilities?.contains(WorkspaceSync.terminalByTabCapability) == true else { return ended }
        let closing = Set(tabs.compactMap { tree.terminalTabs[$0] })
        for resource in tabs.compactMap({ tree.terminalTabs[$0] }) {
            guard let reply = try? await client.request("resolve-terminal", params: ["tab": resource]),
                  let terminal = DaemonTree.terminalEnded(byClosing: closing, resolved: reply),
                  !ended.contains(where: { $0.id == terminal.id }) else { continue }
            ended.append(terminal)
        }
        return ended
    }

    /// `close-terminal` for each terminal a phone close ended (`terminalsEndedByClosing`),
    /// after its tabs closed. A refusal leaves the reap to the daemon: the tabs are closed.
    func end(_ terminals: [DaemonTree.TerminalRef], on client: DaemonClient) async {
        for terminal in terminals {
            do {
                try WorkspaceSync.check(await client.request("close-terminal", params: Self.closeParams(terminal)))
            } catch {
                creationLog.error("close-terminal \(terminal.id, privacy: .public) after the tab closed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    nonisolated static func closeParams(_ terminal: DaemonTree.TerminalRef) -> sending [String: Any] {
        var params: [String: Any] = ["terminal_id": terminal.id]
        if let incarnation = terminal.incarnation { params["terminal_incarnation"] = incarnation }
        return params
    }

    /// The foreground programs in `tabs`' terminals (`process-info`, one bounded read per
    /// terminal, concurrent, 1 s each as on the Mac). No link, an unlisted tab, a refusal or
    /// a late reply count as idle: the close never waits on a quiet Mac.
    public func runningPrograms(of tabs: [WorkspaceTab], in workspace: Workspace) async -> [String] {
        guard canManage(on: workspace.macID), let client = sync.daemon else { return [] }
        let surfaces = tabs.filter { $0.kind == .terminal }.compactMap { sync.tree?.surfaces[$0.id] }
        guard !surfaces.isEmpty else { return [] }
        let replies = await withTaskGroup(of: (Int, Result<Data, any Error>).self) { group in
            for surface in surfaces {
                group.addTask {
                    // One return of a local: swiftlang/swift#92698 drops a tuple's first
                    // element at -O when an awaiting do and its catch each return one.
                    let reply: Result<Data, any Error>
                    do {
                        reply = .success(try await client.request("process-info", params: ["surface": surface],
                                                                  deadline: Self.processInfoDeadline))
                    } catch {
                        reply = .failure(error)
                    }
                    return (surface, reply)
                }
            }
            var replies: [(Int, Result<Data, any Error>)] = []
            for await reply in group { replies.append(reply) }
            return replies
        }
        var programs: [String] = []
        for (surface, reply) in replies {
            do {
                if let program = TerminalProcessInfo(reply: try WorkspaceSync.check(try reply.get())).runningProgram {
                    programs.append(program)
                }
            } catch {
                creationLog.error("process-info \(surface) before a close: \(String(describing: error), privacy: .public)")
            }
        }
        return Set(programs).sorted()
    }

    /// How long a close waits for one terminal's `process-info` (the Mac's 1 s).
    nonisolated static let processInfoDeadline: Duration = .seconds(1)

    // MARK: Tab edits

    public func canEditTabs(on macID: String) -> Bool { canManage(on: macID) }

    /// `rename-surface {surface, name}` (the Mac's Rename Tab…), then a fresh list.
    public func renameTab(_ tab: WorkspaceTab, in workspace: Workspace, to title: String) async throws {
        let (client, surface) = try target(tab, in: workspace)
        try await run(client, "rename-surface", ["surface": surface, "name": title])
    }

    /// The Mac's Clear Tab Name: `rename-surface {surface, name: ""}` (the daemon reads an
    /// empty name as none), then a fresh list.
    public func clearTabName(_ tab: WorkspaceTab, in workspace: Workspace) async throws {
        let (client, surface) = try target(tab, in: workspace)
        try await run(client, "rename-surface", ["surface": surface, "name": ""])
    }

    /// The Mac's New Tab rows (`newTabOfPaneKind`): a tab of the pane's kind, `new-tab {pane}`
    /// for a terminal, `new-browser-tab {url: about:blank, pane}` for a page and a new chat of
    /// the same agent (`new-conversation-tab {pane, agent_session}`), then `move-tab {surface,
    /// pane, index}` to the position. Nothing new on the daemon lane.
    public func newTab(besides tab: WorkspaceTab, at position: NewTabPosition, in workspace: Workspace) async throws -> WorkspaceTab {
        let (client, _) = try target(tab, in: workspace)
        guard let place = sync.tree?.tabPlaces[tab.id] else { throw WorkspaceCreationError("The Mac doesn't list this tab") }
        do {
            let reply: Data
            switch tab.kind {
            case .terminal:
                reply = try await client.request("new-tab", params: ["pane": place.pane])
            case .browser:
                reply = try await client.request("new-browser-tab", params: ["url": "about:blank", "pane": place.pane])
            case .agent:
                let (harness, session) = try await startAgentSession(AgentChatStart(harness: sync.tree?.agentTabs[tab.id]?.harness), in: workspace)
                reply = try await client.request("new-conversation-tab", params: [
                    "pane": place.pane, "agent_session": ["harness": harness, "session": session],
                ])
            case .simulator:
                throw WorkspaceCreationError("Open phone tabs on your Mac.", isForPerson: true)
            }
            guard let surface = (try WorkspaceSync.check(reply)["data"] as? [String: Any])?["surface"] as? Int else {
                throw WorkspaceCreationError("The Mac didn't say which tab it opened")
            }
            let id = DaemonTree.tabID(surface: surface)
            var tree = try await sync.listNow()
            if let created = tree.tabPlaces[id], created.pane == place.pane, let anchor = tree.tabPlaces[tab.id],
               let slots = tree.paneSlots[place.pane],
               let index = position.moveIndex(from: created.index, anchor: anchor.index, pinned: slots.map(\.pinned),
                                              groups: slots.map(\.group)) {
                // The tab stays where the Mac put it when the move is refused: it was made.
                if (try? WorkspaceSync.check(await client.request("move-tab", params: ["surface": surface, "pane": place.pane, "index": index]))) != nil {
                    tree = try await sync.listNow()
                }
            }
            guard let created = tree.workspaces.tab(id: id) else {
                throw WorkspaceCreationError("The new tab didn't appear on the Mac")
            }
            return created
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }

    /// The Mac's Duplicate Tab: a terminal is a new terminal in the tab's pane (the Mac
    /// picks the folder, as for any new terminal from a phone); a browser tab is the same
    /// web page in a new browser tab there; an agent chat is a second tab of the same chat.
    public func duplicateTab(_ tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab {
        let (client, _) = try target(tab, in: workspace)
        guard let place = sync.tree?.tabPlaces[tab.id] else {
            throw WorkspaceCreationError("The Mac doesn't list this tab")
        }
        let reply: Data
        do {
            switch tab.kind {
            case .terminal:
                reply = try await client.request("new-tab", params: ["pane": place.pane])
            case .browser:
                // The same page, whatever its scheme (a file or view-source: page too), as the
                // Mac's own Duplicate Tab; the Mac decides (T45).
                reply = try await client.request("new-browser-tab", params: ["url": tab.url?.absoluteString ?? "about:blank", "pane": place.pane])
            case .simulator:
                throw WorkspaceCreationError("Duplicate phone tabs on your Mac.", isForPerson: true)
            case .agent:
                // The Mac's Duplicate Tab on a chat opens a second tab of the same chat
                // (`PaneController.duplicateAgentTab`), never a copy of the conversation.
                guard let binding = sync.tree?.agentTabs[tab.id], let session = binding.session else {
                    throw WorkspaceCreationError("This chat hasn't started.", isForPerson: true)
                }
                reply = try await client.request("new-conversation-tab", params: [
                    "pane": place.pane,
                    "agent_session": ["harness": binding.harness ?? "claude", "session": session],
                ])
            }
            guard let surface = (try WorkspaceSync.check(reply)["data"] as? [String: Any])?["surface"] as? Int else {
                throw WorkspaceCreationError("The Mac didn't say which tab it opened")
            }
            let id = DaemonTree.tabID(surface: surface)
            let tree = try await sync.listNow()
            guard let copy = tree.workspaces.tab(id: id) else {
                throw WorkspaceCreationError("The new tab didn't appear on the Mac")
            }
            return copy
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }

    /// A page's new tab or window (`rb.open_tab`): `new-browser-tab {url, pane}` in the pane of
    /// the page that asked, as the Mac's own viewer opens it beside that page. Any address (View
    /// Page Source's `view-source:` too): the Mac decides, and its refusal shows as it comes (T45,
    /// Aziz: "Everything should be allowed by default.").
    public func openBrowserTab(_ url: URL, besides tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab {
        try await newBrowserTab(url, besides: tab, in: workspace)
    }

    /// A link tapped in a terminal (the Mac's Cmd-click, `TerminalHostDelegate.openWeb`):
    /// `new-browser-tab {url, pane}` in the terminal's own pane, so the page opens beside it in
    /// the same workspace. Any scheme: the Mac decides (T45).
    /// A `~/…` path an agent printed (`TerminalSelectionLink.homeURL`) opens under the Mac's home
    /// folder (``macFileURL(_:known:)``).
    public func openLink(_ url: URL, besides tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab {
        let directories = sync.tree?.directories ?? [:]
        guard let resolved = Self.macFileURL(url, terminalFolder: directories[tab.id], known: Set(directories.values)) else {
            throw WorkspaceCreationError(Self.unknownHome, isForPerson: true)
        }
        return try await newBrowserTab(resolved, besides: tab, in: workspace)
    }

    /// `url` as the Mac opens it: a `~/…` path under the home folder of the terminal that
    /// printed it (its working folder, `terminalFolder`, when that is under a home folder), else
    /// the home most of the Mac's workspace folders sit in (``macFolder(_:known:)``); any other
    /// link as it is. Nil for a `~/…` path when no folder says where the home is.
    nonisolated static func macFileURL(_ url: URL, terminalFolder: String? = nil, known: Set<String>) -> URL? {
        guard let path = TerminalSelectionLink.homePath(url) else { return url }
        let own = terminalFolder.flatMap { macHome(of: $0) }.map { Set([$0]) }
        return macFolder(path, known: own ?? known).map { URL(fileURLWithPath: $0) }
    }

    /// A `~/…` path the phone can't place on the Mac (no workspace folder of the Mac's names its home).
    nonisolated static let unknownHome = "cmux couldn't tell which folder on the Mac ~ stands for."

    /// `new-browser-tab {url, pane}` in `tab`'s pane, returned once the Mac lists the new tab.
    private func newBrowserTab(_ url: URL, besides tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab {
        let (client, _) = try target(tab, in: workspace)
        guard let place = sync.tree?.tabPlaces[tab.id] else {
            throw WorkspaceCreationError("The Mac doesn't list this tab")
        }
        do {
            let reply = try await client.request("new-browser-tab", params: ["url": url.absoluteString, "pane": place.pane])
            guard let surface = (try WorkspaceSync.check(reply)["data"] as? [String: Any])?["surface"] as? Int else {
                throw WorkspaceCreationError("The Mac didn't say which tab it opened")
            }
            let id = DaemonTree.tabID(surface: surface)
            let tree = try await sync.listNow()
            guard let opened = tree.workspaces.tab(id: id) else {
                throw WorkspaceCreationError("The new tab didn't appear on the Mac")
            }
            return opened
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }

    /// `move-tab {surface, pane, index}`: to the target's pane and place.
    /// Within the tab's own pane only: a drag onto a tab of another pane would move it into
    /// that pane (and could close a split), a layout change, not a reorder.
    public func moveTab(_ tab: WorkspaceTab, to target: WorkspaceTab, in workspace: Workspace) async throws {
        let (client, surface) = try self.target(tab, in: workspace)
        guard let from = sync.tree?.tabPlaces[tab.id], let to = sync.tree?.tabPlaces[target.id] else {
            throw WorkspaceCreationError("The Mac doesn't list this tab")
        }
        guard let index = Self.moveIndex(from: from, to: to) else {
            throw WorkspaceCreationError("These tabs are in different panes on the Mac. Move tabs between panes there.",
                                         isForPerson: true)
        }
        try await run(client, "move-tab", ["surface": surface, "pane": to.pane, "index": index])
    }

    /// `move-tab`'s `index` is an insertion point in the pane's current list (the daemon uses
    /// `index - 1` past the tab's own place), so a forward move to the target's place sends
    /// one more. Nil across panes.
    nonisolated static func moveIndex(from: DaemonTree.TabPlace, to: DaemonTree.TabPlace) -> Int? {
        guard from.pane == to.pane else { return nil }
        return to.index > from.index ? to.index + 1 : to.index
    }

    // MARK: Move to another workspace, pins, groups

    /// The Mac's Move Tab to Workspace… (`move-tab-to-workspace {surface, workspace}`: the
    /// destination's active pane) and Move Tab to New Workspace (`move-tab-to-new-workspace`,
    /// named as the Mac names it). Nothing restarts: the tab keeps its terminal, page or chat.
    public func moveTab(_ tab: WorkspaceTab, from workspace: Workspace, toWorkspace destination: Workspace?) async throws -> Workspace? {
        let (client, surface) = try target(tab, in: workspace)
        var number: Int?
        var name: String?
        if let destination {
            guard destination.macID == workspace.macID else {
                throw WorkspaceCreationError("Workspaces on different Macs can't share tabs.", isForPerson: true)
            }
            guard destination.id != workspace.id else { return workspace }
            guard let id = sync.tree?.workspaceNumbers[destination.id] else {
                throw WorkspaceCreationError("The Mac doesn't list that workspace")
            }
            number = id
        } else {
            name = Self.newWorkspaceName(for: tab, in: workspace)
        }
        let command = number == nil ? "move-tab-to-new-workspace" : "move-tab-to-workspace"
        do {
            do {
                try WorkspaceSync.check(await client.request(command, params: Self.moveParams(surface: surface, workspace: number, name: name)))
            } catch let error as DaemonReplyError where name != nil && error.message.lowercased().contains("name") {
                // A daemon without `tab-workspace-name-v1`: its default name, as the Mac's older path.
                try WorkspaceSync.check(await client.request(command, params: Self.moveParams(surface: surface, workspace: number, name: nil)))
            }
            let tree = try await sync.listNow()
            return tree.workspaces.first { $0.tabStubs.contains { $0.id == tab.id } }
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }

    nonisolated static func moveParams(surface: Int, workspace: Int?, name: String?) -> sending [String: Any] {
        var params: [String: Any] = ["surface": surface]
        if let workspace { params["workspace"] = workspace }
        if let name { params["name"] = name }
        return params
    }

    /// The Mac's rule for a workspace made from a tab (`NewWorkspaceName`): the last tab of a
    /// workspace keeps the workspace's own name; else the tab's name, a browser's page title or
    /// host, a terminal's title unless it is a bare shell, then its folder. Nil: the Mac's default.
    nonisolated static func newWorkspaceName(for tab: WorkspaceTab, in workspace: Workspace) -> String? {
        func clean(_ raw: String?) -> String? {
            let line = (raw ?? "").split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            return line.isEmpty ? nil : String(line.prefix(80))
        }
        if workspace.tabs.count == 1, let title = clean(workspace.title), !isDefaultWorkspaceName(title) { return title }
        switch tab.kind {
        case .browser:
            if let title = clean(tab.title), title != tab.url?.absoluteString, title != "Browser" { return title }
            return clean(tab.url?.host().map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 })
        case .terminal:
            let shells: Set<String> = ["zsh", "bash", "fish", "sh", "nu", "dash", "ksh", "tcsh", "pwsh", "login", "Terminal"]
            if let title = clean(tab.title), !shells.contains(title.hasPrefix("-") ? String(title.dropFirst()) : title) { return title }
            let folder = tab.subtitle.map { ($0 as NSString).lastPathComponent }
            return clean(folder == "/" || folder == "~" ? nil : folder)
        case .agent, .simulator:
            return clean(tab.title)
        }
    }

    /// `workspace-N`, the daemon's default name.
    nonisolated static func isDefaultWorkspaceName(_ name: String) -> Bool {
        guard name.hasPrefix("workspace-") else { return false }
        let number = name.dropFirst("workspace-".count)
        return !number.isEmpty && number.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Pin Tab / Unpin Tab (`set-tab-pinned`): pinned tabs sort first in their pane.
    /// The Mac's Restart Shell Here (`tab.restart`): the tab names only its surface; the
    /// Mac starts the tab's own shell again under the same terminal id.
    public func restartShell(_ tab: WorkspaceTab, in workspace: Workspace) async throws {
        let (client, surface) = try target(tab, in: workspace)
        try await run(client, "restart-tab", ["surface": surface])
    }

    public func setTabPinned(_ tab: WorkspaceTab, in workspace: Workspace, pinned: Bool) async throws {
        let (client, surface) = try target(tab, in: workspace)
        try await run(client, "set-tab-pinned", ["surface": surface, "pinned": pinned])
    }

    /// The Mac's tab group actions (`TabGroupHandlers`), on the tab's own group.
    public func editTabGroup(_ edit: TabGroupEdit, tab: WorkspaceTab, in workspace: Workspace) async throws {
        let (client, surface) = try target(tab, in: workspace)
        switch edit {
        case .create:
            guard !tab.isPinned else { throw WorkspaceCreationError(Self.pinnedCannotGroup, isForPerson: true) }
            let pane = sync.tree?.tabPlaces[tab.id]?.pane
            let used = Set(workspace.tabs.filter { pane != nil && sync.tree?.tabPlaces[$0.id]?.pane == pane }.compactMap { $0.group?.color })
            try await run(client, "create-tab-group", ["surfaces": [surface], "color": WorkspaceTab.TabGroupRef.nextColor(used: used)])
        case .add(let group):
            guard !tab.isPinned else { throw WorkspaceCreationError(Self.pinnedCannotGroup, isForPerson: true) }
            try await run(client, "add-tabs-to-tab-group", ["group": group, "surfaces": [surface]])
        case .remove:
            try await run(client, "remove-tabs-from-tab-group", ["surfaces": [surface]])
        case .rename(let name):
            try await run(client, "update-tab-group", ["group": try group(of: tab), "name": name])
        case .ungroup:
            try await run(client, "ungroup-tab-group", ["group": try group(of: tab)])
        case .close:
            // The phone has no undo: each member's terminal ends, as a tab close ends it (A2).
            let id = try group(of: tab)
            let members = workspace.tabs.filter { $0.group?.id == id }.map(\.id)
            let terminals = await terminalsEnded(byClosing: members, on: client)
            do {
                try WorkspaceSync.check(await client.request("close-tab-group", params: ["group": id]))
                await end(terminals, on: client)
                _ = try? await sync.listNow()
            } catch let error as DaemonReplyError {
                throw WorkspaceCreationError(error.message)
            }
        case .save:
            try await run(client, "save-tab-group", ["group": try group(of: tab)])
        case .unsave:
            try await run(client, "unsave-tab-group", ["group": try group(of: tab)])
        case .setColor(let color):
            try await run(client, "update-tab-group", ["group": try group(of: tab), "color": color])
        case .setIcon(let icon):
            // `null` removes the icon (`tab-group-icon-v1`), as the Mac's Remove Tab Group Icon.
            try await run(client, "update-tab-group", ["group": try group(of: tab), "icon": icon.map { $0 as Any } ?? NSNull()])
        case .setCollapsed(let collapsed):
            try await run(client, "update-tab-group", ["group": try group(of: tab), "collapsed": collapsed])
        case .moveLeft, .moveRight:
            let id = try group(of: tab)
            let pane = try groupPane(id)
            guard let index = DaemonTree.tabGroupMoveIndex(of: id, forward: edit == .moveRight, in: sync.tree?.paneSlots[pane] ?? []) else {
                throw WorkspaceCreationError(Self.groupAtEdge, isForPerson: true)
            }
            try await run(client, "move-tab-group", ["group": id, "pane": pane, "index": index])
        case .moveToSplit(let edge):
            let id = try group(of: tab)
            let pane = try groupPane(id)
            // The chat dock never splits (the Mac's ChatDockRules), from any entry point.
            guard sync.tree?.chatDockPanes.contains(pane) != true else { throw WorkspaceCreationError(Self.chatDockCannotSplit, isForPerson: true) }
            try await run(client, "move-tab-group-to-split", ["group": id, "pane": pane, "edge": edge.wire])
        case .moveToColumn:
            let id = try group(of: tab)
            try await run(client, "move-tab-group-to-column", ["group": id, "pane": try groupPane(id)])
        case .moveToNewWorkspace:
            try await run(client, "move-tab-group-to-new-workspace", ["group": try group(of: tab)])
        case .moveToWorkspace(let destination):
            // The Mac's tabGroup.moveToWorkspace: the destination's first screen's default pane
            // (never its chat dock: then that screen's first other pane), at the end of its tabs.
            let id = try group(of: tab)
            guard let target = sync.tree?.workspaces.first(where: { $0.id == destination }) else {
                throw WorkspaceCreationError("That workspace is no longer on this Mac.", isForPerson: true)
            }
            let screen = target.screens.first
            let docks = sync.tree?.chatDockPanes ?? []
            let preferred = screen?.activePane.flatMap { docks.contains($0) ? nil : $0 }
            guard let pane = preferred ?? screen?.panes.first(where: { !docks.contains($0) }) else {
                throw WorkspaceCreationError("\(target.title) has no pane to move the group into.", isForPerson: true)
            }
            try await run(client, "move-tab-group", ["group": id, "pane": pane, "index": sync.tree?.paneSlots[pane]?.count ?? 0])
        }
    }

    /// Whether Move Tab Group Left / Right can move `tab`'s group (`TabGroupReorder`).
    public func canMoveTabGroup(of tab: WorkspaceTab, forward: Bool, in workspace: Workspace) -> Bool {
        guard canManage(on: workspace.macID), let id = tab.group?.id, let pane = sync.tree?.groupPanes[id],
              let slots = sync.tree?.paneSlots[pane] else { return false }
        return DaemonTree.tabGroupMoveIndex(of: id, forward: forward, in: slots) != nil
    }

    /// The Mac's `tabGroup.newTab`: a terminal in the group's pane (hostd picks the pane's
    /// folder; the phone sends none), then into the group.
    public func newTabInGroup(of tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab {
        let (client, _) = try target(tab, in: workspace)
        let id = try group(of: tab)
        let pane = try groupPane(id)
        do {
            let reply = try await client.request("new-tab", params: ["pane": pane])
            guard let surface = (try WorkspaceSync.check(reply)["data"] as? [String: Any])?["surface"] as? Int else {
                throw WorkspaceCreationError("The Mac didn't say which tab it opened")
            }
            try WorkspaceSync.check(await client.request("add-tabs-to-tab-group", params: Self.addParams(group: id, surface: surface)))
            return try await listedTab(surface)
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }

    nonisolated static func addParams(group: String, surface: Int) -> sending [String: Any] {
        ["group": group, "surfaces": [surface]]
    }

    /// The tab of `surface` once the Mac lists it.
    private func listedTab(_ surface: Int) async throws -> WorkspaceTab {
        let id = DaemonTree.tabID(surface: surface)
        let tree = try await sync.listNow()
        guard let tab = tree.workspaces.tab(id: id) else {
            throw WorkspaceCreationError("The new tab didn't appear on the Mac")
        }
        return tab
    }

    private func groupPane(_ group: String) throws -> Int {
        guard let pane = sync.tree?.groupPanes[group] else { throw WorkspaceCreationError("The Mac doesn't list this tab group") }
        return pane
    }

    /// The Mac's refusals (`RefusalStrings.groupAtEdge`, `chatDockCannotSplit`), as sentences.
    nonisolated static let groupAtEdge = "The group is already at the edge."
    nonisolated static let chatDockCannotSplit = "The agent chat can't be split."

    // MARK: Screens (the Mac's ScreenActionCatalog)

    /// Select Screen: the screen becomes the workspace's active screen on the Mac. The daemon's
    /// `select-screen` picks among the screens of whichever workspace the daemon has active (it
    /// names no workspace), so the phone focuses the screen's own active pane instead
    /// (`focus-pane`: "that pane, its screen and workspace active"), one request naming this
    /// workspace's screen exactly. Like any focus change it also makes this workspace the
    /// daemon's active one (what a terminal frontend following the session shows); the Mac's
    /// windows keep their own shown workspace and screen.
    public func selectScreen(_ screen: MacScreen, in workspace: Workspace) async throws {
        guard canManage(on: workspace.macID), let client = sync.daemon else { throw WorkspaceCreationError("Not connected") }
        guard let pane = screen.activePane ?? screen.panes.first else {
            throw WorkspaceCreationError("The Mac doesn't list this screen's panes")
        }
        try await run(client, "focus-pane", ["pane": pane])
    }

    /// New Screen: the Mac's `new-screen` in this workspace (a new terminal in it, the Mac's
    /// login shell; the phone names no program or folder).
    public func newScreen(in workspace: Workspace) async throws -> WorkspaceTab {
        guard canManage(on: workspace.macID), let client = sync.daemon else { throw WorkspaceCreationError("Not connected") }
        guard let number = sync.tree?.workspaceNumbers[workspace.id] else { throw WorkspaceCreationError("The Mac doesn't list this workspace") }
        do {
            let reply = try await client.request("new-screen", params: ["workspace": number])
            guard let surface = (try WorkspaceSync.check(reply)["data"] as? [String: Any])?["surface"] as? Int else {
                throw WorkspaceCreationError("The Mac didn't say which tab it opened")
            }
            return try await listedTab(surface)
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }

    /// Duplicate Screen, as the Mac's `ScreenCommands.duplicate`: a new screen (`new-screen`) with
    /// the same name (`rename-screen`), its terminal in the folder of the screen's shown tab
    /// (`cd '<folder>' && clear` typed, as New Workspace in a folder; the phone sends no `cwd`).
    /// The Mac also gives the copy the screen's color, icon and place right after it (`new-screen`
    /// `color`, `icon`, `index`); the phone's tree does not carry a screen's color and icon yet,
    /// so the copy goes at the end with the Mac's default look.
    public func duplicateScreen(_ screen: MacScreen, in workspace: Workspace) async throws -> WorkspaceTab {
        guard canManage(on: workspace.macID), let client = sync.daemon, let tree = sync.tree else { throw WorkspaceCreationError("Not connected") }
        guard let number = tree.workspaceNumbers[workspace.id] else { throw WorkspaceCreationError("The Mac doesn't list this workspace") }
        let folder = Self.duplicateFolder(of: screen, in: workspace, directories: tree.directories)
        do {
            let reply = try await client.request("new-screen", params: ["workspace": number])
            guard let surface = (try WorkspaceSync.check(reply)["data"] as? [String: Any])?["surface"] as? Int else {
                throw WorkspaceCreationError("The Mac didn't say which tab it opened")
            }
            if let folder, let line = Self.changeDirectoryLine(folder) {
                _ = try? await client.request("send", params: ["surface": surface, "text": line])
            }
            let tab = try await listedTab(surface)
            let name = screen.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, let copy = sync.tree?.workspaces.first(where: { $0.id == workspace.id })?.screen(ofTab: tab.id)?.screen {
                // The copy stands either way: a refused name leaves the Mac's default.
                try? await run(client, "rename-screen", ["screen": copy.id, "name": name])
            }
            return tab
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }

    /// The folder Duplicate Screen opens its terminal in: the shown tab of the screen's active
    /// pane (else its first tab), as the Mac reads the default pane's tab.
    nonisolated static func duplicateFolder(of screen: MacScreen, in workspace: Workspace, directories: [String: String]) -> String? {
        let pane = screen.activePane ?? screen.panes.first
        let shown = pane.flatMap { pane in workspace.layout?.pane(pane)?.activeTabID } ?? screen.tabIDs.first
        return shown.flatMap { directories[$0] }
    }

    public func renameScreen(_ screen: MacScreen, in workspace: Workspace, to name: String) async throws {
        guard canManage(on: workspace.macID), let client = sync.daemon else { throw WorkspaceCreationError("Not connected") }
        try await run(client, "rename-screen", ["screen": screen.id, "name": name])
    }

    /// Close Screen: the phone has no Reopen Closed Screen, so the screen's terminals end with it
    /// (`end_terminals`), as a phone tab close ends its terminal.
    public func closeScreen(_ screen: MacScreen, in workspace: Workspace) async throws {
        guard canManage(on: workspace.macID), let client = sync.daemon else { throw WorkspaceCreationError("Not connected") }
        guard workspace.screens.count > 1 else { throw WorkspaceCreationError("This is the workspace's only screen.", isForPerson: true) }
        try await run(client, "close-screen", ["screen": screen.id, "end_terminals": true])
    }

    // MARK: Saved tab groups (Reopen / Delete Saved Tab Group…)

    /// The Mac's saved groups (`list-saved-tab-groups`), each marked open when one of its live
    /// groups (`list-tab-groups`) links to it, as the Mac's `openGroup`.
    public func savedTabGroups(on macID: String) async throws -> [SavedTabGroup] {
        guard canManage(on: macID), let client = sync.daemon else { throw WorkspaceCreationError("Not connected") }
        do {
            let saved = try WorkspaceSync.check(await client.request("list-saved-tab-groups"))
            let open = try WorkspaceSync.check(await client.request("list-tab-groups"))
            return Self.savedTabGroups(saved: saved, open: open)
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }

    /// Parses `list-saved-tab-groups` and `list-tab-groups` replies (`{"ok":true,"data":{...}}`
    /// or the bare data object).
    nonisolated static func savedTabGroups(saved: [String: Any], open: [String: Any]) -> [SavedTabGroup] {
        func data(_ reply: [String: Any]) -> [String: Any] { reply["data"] as? [String: Any] ?? reply }
        let linked = Set((data(open)["groups"] as? [Any] ?? []).compactMap { ($0 as? [String: Any])?["saved_id"] as? String })
        return (data(saved)["saved_groups"] as? [Any] ?? []).compactMap { value -> SavedTabGroup? in
            guard let record = value as? [String: Any], let id = record["id"] as? String, !id.isEmpty else { return nil }
            let kinds = (record["members"] as? [Any] ?? []).compactMap { ($0 as? [String: Any])?["kind"] as? String }
            return SavedTabGroup(id: id, name: record["name"] as? String ?? "", color: record["color"] as? String ?? "grey",
                                 terminals: kinds.filter { $0 == "terminal" }.count,
                                 browsers: kinds.filter { $0 == "browser" }.count, isOpen: linked.contains(id))
        }
    }

    /// The Mac's `tabGroup.reopenSaved`: the saved id and the pane only. The Mac reopens each
    /// terminal from its own record (a new login shell in the saved folder, or the same
    /// terminal while it still runs); the phone names no program, folder or environment.
    public func reopenSavedTabGroup(_ saved: SavedTabGroup, besides tab: WorkspaceTab, in workspace: Workspace) async throws {
        let (client, _) = try target(tab, in: workspace)
        guard !saved.isOpen else { throw WorkspaceCreationError(SavedTabGroupAction.alreadyOpen, isForPerson: true) }
        guard let pane = sync.tree?.tabPlaces[tab.id]?.pane ?? sync.tree?.panes[workspace.id] else {
            throw WorkspaceCreationError("The Mac doesn't list this tab")
        }
        try await run(client, "reopen-saved-tab-group", ["saved": saved.id, "pane": pane])
    }

    /// The Mac's `tabGroup.deleteSaved`: the record goes; an open group stays, unpinned.
    public func deleteSavedTabGroup(_ saved: SavedTabGroup, on macID: String) async throws {
        guard canManage(on: macID), let client = sync.daemon else { throw WorkspaceCreationError("Not connected") }
        try await run(client, "delete-saved-tab-group", ["saved": saved.id])
    }

    /// The Mac's refusal (`RefusalStrings.pinnedCannotGroup`), as a sentence.
    nonisolated static let pinnedCannotGroup = "Pinned tabs cannot be grouped."


    private func group(of tab: WorkspaceTab) throws -> String {
        guard let group = tab.group?.id else { throw WorkspaceCreationError("This tab isn't in a group.", isForPerson: true) }
        return group
    }

    // MARK: Agent chat menu (Fork, Archive)

    /// The chat menu's Fork: acpmux `session/fork` (the whole chat), then a tab of the copy in
    /// the chat's pane, as the Mac opens a fork in a tab of its own. acpmux refuses a fork of a
    /// Claude chat the Mac started (D13); its reason is shown as the Mac words it.
    public func forkAgentChat(_ tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab {
        try await forkChat(tab, through: nil, in: workspace)
    }

    /// Edit and Resend of an earlier prompt: acpmux `acp.session.fork {sessionId, throughSeq}`
    /// (the copy holds the chat through that turn; the Mac's pane sends the same), then a tab of
    /// the copy in the chat's pane, as Fork does.
    public func forkAgentChat(_ tab: WorkspaceTab, through seq: Int, in workspace: Workspace) async throws -> WorkspaceTab {
        try await forkChat(tab, through: seq, in: workspace)
    }

    private func forkChat(_ tab: WorkspaceTab, through seq: Int?, in workspace: Workspace) async throws -> WorkspaceTab {
        let (client, _) = try target(tab, in: workspace)
        guard let acpmux = await readyAgents() else { throw WorkspaceCreationError(Self.agentsAway, isForPerson: true) }
        guard let binding = sync.tree?.agentTabs[tab.id], let session = binding.session,
              let place = sync.tree?.tabPlaces[tab.id] else {
            throw WorkspaceCreationError("This chat hasn't started.", isForPerson: true)
        }
        // Another device moved the tab since: the message was not written to this chat.
        guard source == nil || source == session else { throw WorkspaceCreationError("The tab shows another chat now") }
        let forked: String
        do {
            var params: [String: JSONValue] = ["sessionId": .string(session)]
            if let seq { params["throughSeq"] = .number(Double(seq)) }
            let reply = try await acpmux.request(seq == nil ? "session/fork" : "acp.session.fork", .object(params), timeout: .seconds(60))
            guard let id = reply["sessionId"]?.stringValue, !id.isEmpty else { throw WorkspaceCreationError("The Mac didn't fork the chat") }
            forked = id
        } catch let error as AcpmuxConnection.RPCError {
            throw WorkspaceCreationError(error.shownMessage(mac: link.target?.name), isForPerson: true)
        }
        do {
            let reply = try await client.request("new-conversation-tab", params: [
                "pane": place.pane, "agent_session": ["harness": binding.harness ?? "claude", "session": forked],
            ])
            guard let surface = (try WorkspaceSync.check(reply)["data"] as? [String: Any])?["surface"] as? Int else {
                throw WorkspaceCreationError("The Mac didn't say which tab it opened")
            }
            let id = DaemonTree.tabID(surface: surface)
            let tree = try await sync.listNow()
            // A chat of the Mac's Home forks there too (its tabs are listed apart).
            guard let copy = (tree.workspaces + tree.homeWorkspaces).tab(id: id) else {
                throw WorkspaceCreationError("The new tab didn't appear on the Mac")
            }
            return copy
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }

    /// The Mac composer's held pick, sent (`forkHold.ts`, `chat.switchModel`): acpmux
    /// `acp.session.fork {live, harness, model}` copies the chat as it is now onto the picked agent,
    /// then `bind-conversation-tab-session` moves this tab from the old session to the copy, a
    /// compare-and-swap, so a tab that changed meanwhile keeps its chat. A copy no tab took is
    /// removed, as the Mac takes back a fork it could not open.
    public func switchAgentChat(_ tab: WorkspaceTab, from source: String?, to start: AgentChatStart, request: String, in workspace: Workspace) async throws -> String {
        let (client, surface) = try target(tab, in: workspace)
        guard let acpmux = await readyAgents() else { throw WorkspaceCreationError(Self.agentsAway, isForPerson: true) }
        guard let binding = sync.tree?.agentTabs[tab.id], let session = binding.session else {
            throw WorkspaceCreationError("This chat hasn't started.", isForPerson: true)
        }
        // Another device moved the tab since: the message was not written to this chat.
        guard source == nil || source == session else { throw WorkspaceCreationError("The tab shows another chat now") }
        let forked: String
        do {
            var params: [String: JSONValue] = ["sessionId": .string(session), "live": .bool(true)]
            if let harness = start.harness { params["harness"] = .string(harness) }
            if let model = start.model { params["model"] = .string(model) }
            // The Mac answers a repeat with the fork it made. One that doesn't list it refuses the key.
            if acpmux.features.contains("forkRequestId") { params["requestId"] = .string(request) }
            let reply = try await acpmux.request("acp.session.fork", .object(params), timeout: .seconds(60))
            guard let id = reply["sessionId"]?.stringValue, !id.isEmpty, id != session else {
                throw WorkspaceCreationError("The Mac didn't switch the chat")
            }
            forked = id
        } catch let error as AcpmuxConnection.RPCError {
            throw WorkspaceCreationError(error.shownMessage(mac: link.target?.name), isForPerson: true)
        }
        // Before the first message, as the Mac sets it. A refused level leaves the model's own, and
        // the chat says why (`noteRefusedPicks`).
        var refused: [String] = []
        if let effort = start.effort {
            do {
                // acpmux finds the agent's own effort option for `effort` (`model_options.rs`).
                _ = try await acpmux.request("session/set_config_option", .object([
                    "sessionId": .string(forked), "configId": .string("effort"), "value": .string(effort),
                ]), timeout: .seconds(20))
            } catch {
                let said = AcpmuxSessionSource.message(error)
                creationLog.error("switched chat's effort refused: \(said, privacy: .public)")
                refused.append(said)
            }
        }
        var params: [String: Any] = ["surface": surface, "session": forked, "expected_session": session]
        if let harness = (start.harness ?? binding.harness).flatMap(Self.recordedHarness) { params["harness"] = harness }
        // A lost answer throws here: the tab may have moved, so the copy stays.
        let bound = try await client.request("bind-conversation-tab-session", params: params)
        do {
            try WorkspaceSync.check(bound)
        } catch let refusal as DaemonReplyError {
            // The Mac answered no: no tab shows the copy.
            _ = try? await acpmux.request("_acpmux/kill", .object([
                "sessionId": .string(forked), "purge": .bool(true), "cancelFork": .bool(true),
            ]), timeout: .seconds(20))
            throw WorkspaceCreationError(refusal.message)
        }
        acpmux.noteStartedHere(forked)
        acpmux.noteRefusedPicks(refused, session: forked)
        let tree: DaemonTree
        do { tree = try await sync.listNow() } catch let error as DaemonReplyError { throw WorkspaceCreationError(error.message) }
        guard tree.agentTabs[tab.id]?.session == forked else {
            throw WorkspaceCreationError("The Mac didn't switch the chat")
        }
        return forked
    }

    /// The form of an agent's id a tab records, as the Mac's app sends it (`AcpmuxPaneSessions.recordable`):
    /// a profile (`providers/deepseek`) by its last part. nil for one the Mac would refuse the tab over.
    nonisolated static func recordedHarness(_ id: String) -> String? {
        let last = id.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        let valid = last.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: "-"): true
            default: false
            }
        }
        return valid && (1...64).contains(last.utf8.count) ? last : nil
    }

    /// The chat menu's Archive: acpmux `_acpmux/archive {archived: true}`, then the tab closes,
    /// as the Mac's pane asks its app to close it.
    public func archiveAgentChat(_ tab: WorkspaceTab, in workspace: Workspace) async throws {
        let (client, surface) = try target(tab, in: workspace)
        guard let acpmux = await readyAgents() else { throw WorkspaceCreationError(Self.agentsAway, isForPerson: true) }
        guard let session = sync.tree?.agentTabs[tab.id]?.session else {
            throw WorkspaceCreationError("This chat hasn't started.", isForPerson: true)
        }
        do {
            _ = try await acpmux.request("_acpmux/archive", .object(["sessionId": .string(session), "archived": .bool(true)]),
                                         timeout: .seconds(20))
        } catch let error as AcpmuxConnection.RPCError {
            throw WorkspaceCreationError(error.shownMessage(mac: link.target?.name), isForPerson: true)
        }
        try await run(client, "close-surface", ["surface": surface])
    }

    func target(_ tab: WorkspaceTab, in workspace: Workspace) throws -> (DaemonClient, Int) {
        guard canManage(on: workspace.macID), let client = sync.daemon else {
            throw WorkspaceCreationError("Not connected")
        }
        guard let surface = sync.tree?.surfaces[tab.id] else {
            throw WorkspaceCreationError("The Mac doesn't list this tab")
        }
        return (client, surface)
    }

    private func run(_ client: DaemonClient, _ command: String, _ params: sending [String: Any]) async throws {
        do {
            try WorkspaceSync.check(await client.request(command, params: params))
            _ = try? await sync.listNow()
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }

    /// Workspaces are addressed by key; a tree without keys gave "w<id>".
    private func send(_ cmd: String, _ workspace: Workspace, name: String?) async throws {
        guard canManage(on: workspace.macID), let client = sync.daemon else {
            throw WorkspaceCreationError("Not connected")
        }
        var params: [String: Any] = [:]
        if let name { params["name"] = name }
        if workspace.id.hasPrefix("w"), let id = Int(workspace.id.dropFirst()) {
            params["workspace"] = id
        } else {
            params["key"] = workspace.id
        }
        do {
            try WorkspaceSync.check(await client.request(cmd, params: params))
            _ = try? await sync.listNow()
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }
}

// MARK: An agent tab's chat started from the phone

/// What `agent-session-start` on an unbound agent tab came to.
public enum AppTabStartResult: Equatable, Sendable {
    /// The Mac started the chat and bound it to the tab (or another client already had).
    case bound(session: String)
    /// The folder waits for the person's trust answer before an agent may start there.
    case untrusted(cwd: String)
    /// The folder is the home folder itself: the Mac's own question ("Start in your home
    /// folder?") comes first; a yes starts again with `home_confirmed`.
    case homeUnconfirmed(cwd: String)
    /// The Mac's cmux is older: it starts a tab's chat only from its own first message, or its
    /// daemon is older than this iPhone's lane to its agents and refuses the start until it
    /// updates (`daemon.outdated`).
    case unsupported
    /// The Mac is not reachable now: the start waits for it.
    case offline
}

extension LiveWorkspaceCreationBackend {
    /// The Mac's daemon's capability for `agent-session-start` on its own (`install:`) agent tabs,
    /// from any client (cmux-mobile-host fills in the tab host). A daemon capability: its
    /// `identify` lists it (``WorkspaceSync/daemonCapabilities``), the host's `version` never does.
    nonisolated static let appTabStartCapability = "agent-session-start-app-tab-v1"
    /// The daemon starts agent sessions at all (`agent-session-start`), served with the app-tab
    /// start since #73978 whenever the Mac's acpmux runs.
    nonisolated static let sessionStartCapability = "agent-session-start-v1"

    /// What the daemon behind this Mac's line said it serves (`identify`); nil until it answered,
    /// or for another Mac's id.
    private func daemonCapabilities(_ macID: String) -> Set<String>? {
        sync.macID == macID ? sync.daemonCapabilities : nil
    }

    /// Whether the daemon is older than the phone's start of a tab's chat: it starts agent sessions
    /// but not an app tab's. A daemon that lists neither has no acpmux right now (not an older
    /// cmux), and one not heard from yet is not known to be older: the start asks it either way.
    nonisolated static func predatesAppTabStart(_ capabilities: Set<String>?) -> Bool {
        guard let capabilities else { return false }
        return capabilities.contains(sessionStartCapability) && !capabilities.contains(appTabStartCapability)
    }

    /// Whether this Mac starts an unbound agent tab's chat from the phone's first message: its
    /// daemon said so.
    public func supportsAppTabStart(on macID: String) -> Bool {
        daemonCapabilities(macID)?.contains(Self.appTabStartCapability) == true
    }

    /// Whether this Mac may start a tab's chat from the phone: anything but a daemon known to be
    /// older (the start then finds out; a Mac that can't answers so, and only a really older one
    /// reads as "Update cmux").
    public func mayStartAppTab(on macID: String) -> Bool {
        !Self.predatesAppTabStart(daemonCapabilities(macID))
    }

    /// The first message of an agent tab no one has sent in yet: the Mac's daemon starts the
    /// chat in the tab's folder with its agent and binds it to the tab, all at once
    /// (`agent-session-start`). The composer's picks before that message (`picks`, on `choice`, the
    /// harness the picker showed) come first, then the tab's own picks (``pendingTabStarts``),
    /// then the agent the Mac's tab names; with none the daemon starts the Mac's default agent, as
    /// the Mac's own first send does. `cwd` is what the phone knows of the tab's folder otherwise.
    public func startAppTab(tabID: String, macID: String, cwd: String?, homeConfirmed: Bool = false,
                            picks: AgentChatStart = AgentChatStart(), choice: AgentHarnessChoice? = nil,
                            chosenFolder: String? = nil) async throws -> AppTabStartResult {
        guard canManage(on: macID), let client = sync.daemon, let surface = sync.tree?.surfaces[tabID] else { return .offline }
        if Self.predatesAppTabStart(daemonCapabilities(macID)) { return .unsupported }
        let pending = pendingTabStarts[tabID]
        // A folder the person chose in the chat's folder chip first, then the tab's own.
        // `~/…` (as the phone shows a folder) resolves under the Mac's home, as New Agent Chat's does.
        let chosen = Self.macFolder(chosenFolder, known: Set((sync.tree?.directories ?? [:]).values))
        let folder = chosen ?? pending?.cwd ?? Self.absoluteFolder(cwd) ?? sync.tree?.directories[tabID]
        // The Mac's own record of the tab's agent, never the phone's stand-in name for a tab with
        // none ("agent", DaemonTree), which no harness is called.
        let tabHarness = sync.tree?.agentTabs[tabID]?.harness
        // What nobody picked (the composer, the New Tab) comes from the Mac's last New Tab picks, as the
        // picker showed them; the mode filled so is set quietly (``startsInMode``).
        var start = Self.merged(picks, over: pending?.start)
        var filledMode: String?
        if macsLastCatalog(macID)?.lastPicks != nil {
            let filled = (start ?? AgentChatStart()).fillingMacsLastPicks(catalog: macsLastCatalog(macID), folder: folder,
                                                                          tabHarness: tabHarness)
            if filled.start != AgentChatStart() { start = filled.start }
            filledMode = filled.mode
        }
        let harness = start?.harness ?? tabHarness
        let model = start?.model
        TabLaunchTrace.shared.mark(tabID, "start_asked")
        let reply: Data
        do {
            // Each try sends params of its own (a request takes the dictionary it is sent).
            reply = try await Self.askedWhilePending(pauses: Self.pendingPauses, sleep: { try await Task.sleep(for: $0) }) {
                let params = Self.appTabStartParams(surface: surface, harness: harness, model: model, cwd: folder,
                                                    homeConfirmed: homeConfirmed)
                return try await client.request("agent-session-start", params: params)
            }
        } catch {
            // The link dropped under the request: the start waits for the Mac and asks again
            // (the daemon binds a tab once, so a start that did land answers `bound`).
            return .offline
        }
        let result = try Self.appTabStartResult(reply, cwd: folder, bound: sync.tree?.agentTabs[tabID]?.session,
                                                mac: link.target?.name)
        if TabLaunchTrace.shared.follows(tabID) {
            if case .bound(let session) = result { TabLaunchTrace.shared.alias(session, to: tabID) }
            TabLaunchTrace.shared.mark(tabID, "start_reply", detail: Self.startTimings(reply))
        }
        if case .bound(let session) = result {
            pendingTabStarts[tabID] = nil
            // Before the first message goes: the effort, mode and options picked (the model went
            // with the start). The picker's harness is known; a New Tab pick reads the catalog.
            if let start, start.effort != nil || start.mode != nil || !start.options.isEmpty, let acpmux {
                var resolved = choice.flatMap { $0.id == start.harness ? $0 : nil }
                var catalog: AgentCatalog?
                if resolved == nil {
                    catalog = try? await agentCatalog(on: macID, models: false)
                    resolved = catalog?.resolve(start, folder: folder ?? "")?.harness
                }
                // A catalog read that failed, or one that doesn't name the chat's agent: the chat
                // starts on the agent's own values and says which picks it couldn't apply (T45).
                let refused: [String]
                if let resolved {
                    refused = await Self.applyStartSettings(start, to: session, choice: resolved, catalog: catalog) { method, params in
                        _ = try await acpmux.request(method, params, timeout: .seconds(20))
                    }
                } else {
                    refused = [Self.picksNotRead(Self.pickNames(start, names: PickNames(choice, catalog: catalog)))]
                }
                acpmux.noteRefusedPicks(refused, session: session)
            }
            if let filledMode, let acpmux { await Self.startsInMode(filledMode, session: session, acpmux: acpmux) }
            acpmux?.noteStartedHere(session)
        }
        return result
    }

    /// Moves a new chat to `mode`, the Mac's last pick for its agent that nobody picked here, before its
    /// first prompt. A refusal (a phone whose Full access is off may not set every mode) leaves the
    /// Mac's own start mode and says nothing on the chat: the person asked for nothing.
    static func startsInMode(_ mode: String, session: String, acpmux: AcpmuxHub) async {
        _ = try? await acpmux.request("session/set_mode", .object(["sessionId": .string(session), "modeId": .string(mode)]),
                                      timeout: .seconds(20))
    }

    /// The daemon's `timings_ms` of an `agent-session-start` answer, as one JSON line (nil: none).
    static func startTimings(_ reply: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
              let timings = (object["data"] as? [String: Any])?["timings_ms"],
              let data = try? JSONSerialization.data(withJSONObject: timings, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// The pauses before the start is asked again while the Mac has not issued this iPhone its
    /// pairing record yet (``AgentStartCopy/pendingReason``, the seconds after pairing), or its
    /// cmux is finishing an update (``AgentStartCopy/updatingReasons``).
    static let pendingPauses: [Duration] = [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4)]

    /// The Mac's refusals of a start that pass in a moment, so the start is asked again quietly
    /// (``askedWhilePending(pauses:sleep:_:)``): no pairing record for this iPhone yet, or its
    /// cmux finishing an update.
    static let passingReasons: Set<String> = AgentStartCopy.updatingReasons.union([AgentStartCopy.pendingReason])

    /// `request` again, quietly, while the Mac answers that it has not issued this iPhone its
    /// pairing record yet or that its cmux is finishing an update (``passingReasons``), pausing as
    /// `pauses` say: its last answer, which past the last pause is that refusal.
    static func askedWhilePending(pauses: [Duration], sleep: (Duration) async throws -> Void,
                                  _ request: () async throws -> Data) async throws -> Data {
        var reply = try await request()
        for pause in pauses {
            let object = (try? JSONSerialization.jsonObject(with: reply) as? [String: Any]) ?? [:]
            let reason = (object["data"] as? [String: Any])?["reason"] as? String
            guard object["ok"] as? Bool != true, let reason, passingReasons.contains(reason) else { break }
            try await sleep(pause)
            reply = try await request()
        }
        return reply
    }

    /// The daemon records an app tab's folder trust where its start reads it (`agent-session-trust`
    /// with the `app_host` hostd fills in): its own acpmux, which the phone's acpmux channel need
    /// not reach (another app endpoint, or a workspace on another machine).
    nonisolated static let appTabTrustCapability = "agent-session-trust-app-tab-v1"

    /// Where an app tab's folder trust is recorded and read.
    private enum AppTabTrustRoute {
        /// The daemon behind this Mac's line records an app tab's trust: its client and the tab's surface.
        case daemon(DaemonClient, Int)
        /// A daemon without it: the acpmux channel, as before.
        case acpmux
    }

    /// The route for `tabID`'s folder trust; nil while it can't be known. Which one the daemon's
    /// start reads is in its setup answer (its capabilities): until that answer is in and read (the
    /// line is coming back, or its setup answer couldn't be read), and for a tab the daemon's tree
    /// doesn't hold, nothing is guessed, never the acpmux channel, which can be another acpmux
    /// (T45 reviews of #75803 at fe8c383a and dd4592bd).
    private func appTabTrustRoute(tabID: String, macID: String) -> AppTabTrustRoute? {
        guard sync.macID == macID, sync.isBound, let capabilities = daemonCapabilities(macID) else { return nil }
        guard capabilities.contains(Self.appTabTrustCapability) else { return .acpmux }
        guard let client = sync.daemon, let surface = sync.tree?.surfaces[tabID] else { return nil }
        return .daemon(client, surface)
    }

    /// The line to the Mac is down or coming back: the start waits for it.
    nonisolated static func appTabTrustOffline() -> LinkError { LinkError(code: "offline", message: "Not connected to the Mac") }

    /// Trust Folder for the folder an app tab's start (``startAppTab(tabID:macID:cwd:homeConfirmed:picks:choice:)``)
    /// was refused in, recorded where that start reads it (T45 review of #75803: recorded on the
    /// acpmux channel, the retried start could be refused again): through the same daemon, for the
    /// tab the start used (`agent-session-trust {surface, cwd, level: trusted, home_confirmed?}`;
    /// hostd names the app tab), else on the Mac's acpmux (`acp.trust.set`). `homeConfirmed` once
    /// the person said yes to starting in the home folder itself (the Mac trusts it only then).
    public func trustAppTabFolder(_ cwd: String, tabID: String, macID: String, homeConfirmed: Bool = false) async throws {
        switch appTabTrustRoute(tabID: tabID, macID: macID) {
        case .daemon(let client, let surface)?:
            var params: [String: Any] = ["surface": surface, "cwd": cwd, "level": "trusted"]
            if homeConfirmed { params["home_confirmed"] = true }
            do {
                try WorkspaceSync.check(await client.request("agent-session-trust", params: params))
            } catch let error as DaemonReplyError {
                // In the person's words, as the acpmux channel's refusal (its own words name internal parts).
                creationLog.error("agent-session-trust refused: \(error.code ?? "", privacy: .public) \(error.message, privacy: .public)")
                throw WorkspaceCreationError(trustRefused(error.code, folder: cwd), isForPerson: true)
            }
        case .acpmux?:
            guard let acpmux else { throw Self.appTabTrustOffline() }
            try await recordTrust(cwd, on: acpmux, homeConfirmed: homeConfirmed)
        case nil:
            throw Self.appTabTrustOffline()
        }
    }

    /// Whether the person marked the folder an app tab's start was refused in Don't Trust (the
    /// Mac's own decision, `untrusted`), read where that start reads it, as Trust Folder records
    /// it (`agent-session-trust {surface, cwd}`, else acpmux `acp.trust.get`). A read that fails
    /// is false: the plain question.
    public func appTabFolderMarkedUntrusted(_ cwd: String, tabID: String, macID: String) async -> Bool {
        switch appTabTrustRoute(tabID: tabID, macID: macID) {
        case .daemon(let client, let surface)?:
            guard let reply = try? WorkspaceSync.check(await client.request("agent-session-trust", params: ["surface": surface, "cwd": cwd])),
                  let answer = reply["data"] as? [String: Any] else { return false }
            return answer["decided"] as? Bool == true && answer["level"] as? String == "untrusted"
        case .acpmux?:
            guard let acpmux else { return false }
            return (try? await acpmux.isMarkedUntrusted(cwd)) == true
        case nil:
            return false
        }
    }

    /// The composer's picks over a New Tab's (``pendingTabStarts``): each value picked last wins.
    /// nil when neither picked anything.
    nonisolated static func merged(_ picks: AgentChatStart, over pending: AgentChatStart?) -> AgentChatStart? {
        let picked = picks.harness != nil || picks.model != nil || picks.effort != nil || picks.mode != nil || !picks.options.isEmpty
        guard picked else { return pending }
        var start = pending ?? AgentChatStart()
        // Another harness than the New Tab's: its model was that harness's.
        if let harness = picks.harness, harness != start.harness {
            start = AgentChatStart(harness: harness)
        }
        start.model = picks.model ?? start.model
        start.effort = picks.effort ?? start.effort
        start.mode = picks.mode ?? start.mode
        start.options.merge(picks.options) { _, picked in picked }
        return start
    }

    nonisolated static func appTabStartParams(surface: Int, harness: String?, model: String?, cwd: String?,
                                              homeConfirmed: Bool = false) -> [String: Any] {
        var params: [String: Any] = ["surface": surface]
        if let harness, !harness.isEmpty { params["harness"] = harness }
        if let model, !model.isEmpty { params["model"] = model }
        // No folder: the daemon picks the tab's own (its workspace's agent folder, first terminal
        // folder, or the agent home), as the Mac's first send does.
        if let cwd, cwd.hasPrefix("/") { params["cwd"] = cwd }
        // Only after the person answered "Start in your home folder?" with yes, as on the Mac.
        if homeConfirmed { params["home_confirmed"] = true }
        return params
    }

    /// The daemon's answer to `agent-session-start`. `bound`: the session the Mac's tree lists
    /// for the tab now, for a refusal that says another client bound it first. `mac`: the Mac's
    /// name, for a refusal the phone says in its own words.
    nonisolated static func appTabStartResult(_ reply: Data, cwd: String?, bound: String?,
                                              mac: String? = nil) throws -> AppTabStartResult {
        let object = (try? JSONSerialization.jsonObject(with: reply) as? [String: Any]) ?? [:]
        let data = object["data"] as? [String: Any]
        if object["ok"] as? Bool == true {
            guard let session = data?["session"] as? String, !session.isEmpty else {
                throw WorkspaceCreationError("The Mac didn't start the chat", isForPerson: true)
            }
            return .bound(session: session)
        }
        // The Mac refuses this iPhone's agent chats, read from `data.reason` whatever the code
        // (the daemon's `agent_session.not_trusted`, the mobile host's `not_trusted`), and never
        // said in the Mac's English: an older daemon there (`daemon.outdated`) reads as a Mac to
        // update; one still finishing an update after the quiet tries (its daemon,
        // `daemon.updating`, or its agent service, `acpmux.outdated`: ``askedWhilePending``) says it is
        // finishing an update; a phone the person removed from the Mac (`device.revoked`) says so;
        // Chief's lane, which takes this iPhone's chats only with Full access on
        // (`chief.separate_agent_service`, `chief.owner_outdated`) or could not confirm this
        // iPhone's access (`chief.access_unconfirmed`), says why, asked once.
        if let reason = data?["reason"] as? String {
            if AgentStartCopy.outdatedReasons.contains(reason) { return .unsupported }
            // Still no pairing record for this iPhone after the quiet tries (``askedWhilePending``):
            // the Mac is still setting up its access, said in the phone's words.
            if reason == AgentStartCopy.pendingReason {
                throw WorkspaceCreationError(AgentStartCopy.pending(mac), isForPerson: true)
            }
            if let refused = AgentStartCopy.refusal(reason, mac: mac) {
                throw WorkspaceCreationError(refused, isForPerson: true)
            }
        }
        // A folder outside the Mac's Web roots, which hold a phone whose Full access is off there
        // (acpmux `remote.cwd_outside_roots`): the chat can't start in it, said as the Mac says it
        // for a folder above home.
        if object["error_code"] as? String == "agent_session.refused",
           data?["reason"] as? String == "remote.cwd_outside_roots",
           let folder = data?["cwd"] as? String ?? cwd {
            throw WorkspaceCreationError(AgentStartCopy.aboveHome(folder), isForPerson: true)
        }
        switch object["error_code"] as? String {
        case "agent_session.bound":
            if let session = data?["session"] as? String ?? bound, !session.isEmpty { return .bound(session: session) }
            throw WorkspaceCreationError("This chat started elsewhere. It opens here in a moment.", isForPerson: true)
        case "agent_session.untrusted_folder":
            return .untrusted(cwd: data?["cwd"] as? String ?? cwd ?? "")
        case "agent_session.home_unconfirmed":
            return .homeUnconfirmed(cwd: data?["cwd"] as? String ?? cwd ?? "")
        case "agent_session.above_home":
            // The Mac's own words ("Chats can't start in /Users"): the draft comes back.
            let folder = data?["cwd"] as? String ?? cwd ?? "/"
            throw WorkspaceCreationError(AgentStartCopy.aboveHome(folder), isForPerson: true)
        case "forbidden", "unknown_command", "unknown_cmd":
            // A cmux-mobile-host or daemon that does not take the start from a phone.
            return .unsupported
        default:
            let message = object["error"] as? String ?? (object["error"] as? [String: Any])?["message"] as? String
            throw WorkspaceCreationError(message.map { "The Mac didn't start the chat: \($0)" } ?? "The Mac didn't start the chat",
                                         isForPerson: true)
        }
    }

    /// New Agent Chat in a folder on a Mac that starts a tab's chat from its first message: an
    /// empty workspace and its unbound chat tab, at once; the chat's first send starts it in `cwd`.
    func createUnboundChatWorkspace(_ start: AgentChatStart, cwd: String?, request: NewWorkspaceRequest, placeholder: Workspace,
                                    client: DaemonClient, deadline: ContinuousClock.Instant) async throws -> Workspace {
        do {
            var agent: [String: String] = [:]
            if let harness = start.harness, !harness.isEmpty { agent["harness"] = harness }
            // Its agent warms while the workspace is made and the person types (``prewarmAgent``).
            let warm = prewarmAgent(start, cwd: cwd, macID: request.macID)
            // Keyed: sent again over a link that came back, the Mac answers with what it made.
            let made: (key: String, surface: Int?)
            do {
                made = try await createKeyedChatWorkspace(name: placeholder.title, creationKey: request.creationKey,
                                                          agentSession: agent, macID: request.macID,
                                                          client: client, deadline: deadline)
            } catch {
                releasePrewarm(warm)
                throw error
            }
            let (key, surface) = made
            if let surface {
                pendingTabStarts[DaemonTree.tabID(surface: surface)] = (start, cwd, warm)
            } else {
                // No tab to start the chat in: nothing will take the warm agent.
                releasePrewarm(warm)
            }
            if let workspace = try await listedWorkspace(key, macID: request.macID, deadline: deadline) {
                finishCreation(request.creationKey)
                return workspace
            }
            throw WorkspaceCreationError("The new workspace didn't appear on the Mac")
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }
}

extension WorkspaceCreationError {
    /// What a start says when the Mac's agents stayed away for
    /// ``LiveWorkspaceCreationBackend/agentsWait`` after it asked for them (I62): the outcome of
    /// what the person just did, said where they did it, with what to do. Never that the Mac
    /// "didn't answer" (`NoRawTimeoutCopyTests`), and never before the wait.
    static let agentsAwayText = "Can't reach agents on this Mac right now. Make sure cmux is open on it, then try again."
}
