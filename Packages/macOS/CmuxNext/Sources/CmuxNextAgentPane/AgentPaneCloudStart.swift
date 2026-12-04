public import CmuxNextCloud
import CmuxNextCompat
public import CmuxNextSettings
public import Foundation
import os
import CmuxNextWakeups

/// `cloud.startChat {task, cwd?, harness?, model?, mode?, effort?, account?, key}`: a new chat's first send with Cloud picked
/// as where it runs (the environment picker's Cloud row, Labs). The App picks or makes a Cloud
/// machine sized for the chat, copies the chat's folder there, starts the chat there with this
/// prompt and shows it, with no machine, size or environment prompt (``AgentPaneModel/onCloudStartChat``).
public nonisolated struct AgentPaneCloudStart: Sendable, Equatable {
    /// The person's first prompt (never logged).
    public var task: String
    /// The composer's chips, in draft order. Mac paths are never used as file-read authority.
    public var attachments: [JSONValue] = []
    /// The chat's folder on this Mac, absolute; nil: the tab's own folder, or none with ``home``.
    public var cwd: String?
    /// The page said the chat has no project (cloudRun.ts `cloudStartFolder`): nothing is copied,
    /// and the chat starts in the machine's own folder for chats. Never with ``cwd``.
    public var home = false
    /// The GitHub repository (`owner/name`) the page named as the chat's folder (`cwd: github:owner/name`): the
    /// machine clones it and the chat starts there (``cloneRepository(on:machineName:size:report:)``). Never with ``cwd``.
    public var repository: String?
    public var harness: String?
    public var model: String?
    private var cloudOnly = false
    /// A hybrid first turn reuses the Mac's composer selection and credentials.
    /// A start with Cloud options picked (size, snapshot, variables, MCP servers) never starts here first.
    public var allowsHybridStart: Bool { !cloudOnly && account == nil && !hasCloudOptions }
    /// Whether the composer's Cloud options picked anything for this start.
    public var hasCloudOptions: Bool { requestedSize != nil || snapshot != nil || !envVars.isEmpty || mcpServers != nil }
    /// The permission mode the person picked for the chat before its first send; nil: the machine's
    /// own start mode. The chat's machine applies it only when it is the caller's own (``seed(cwd:draft:)``).
    public var mode: String?
    /// The picker's effort for that model; nil keeps the agent's default.
    public var effort: String?
    /// The connection the picker's Account menu chose (a connection id of this Mac's acpmux); nil is
    /// the family's first Cloud-serving one (``CloudSetup/choose(harness:model:account:)``,
    /// cmux-tui/docs/model-connections.md, Revision 2).
    public var account: String?
    /// The selected Cloud environment id; nil lets workspace ensure resolve personal Default.
    public var environment: String?
    /// The machine pinned by this send's native setup retry grant.
    public var machine: String?
    public internal(set) var usesMachineLogin = false
    /// The warm machine reserved by this compose; Send binds it using ``key``.
    public var reservationKey: String?
    /// The size a new machine needs for the chat's folder or repository (``sized(_:local:)``); nil: the chat size.
    public var size: CloudChatSize?
    /// The bytes the folder's copy sends, as the start's preflight counted them; nil when not counted.
    public var folderBytes: Int64?
    /// The size a projected folder's whole listing and reads want (``sized(_:local:footprintAllowed:)``), within the
    /// plan: its machine's create asks at least its vCPUs and memory. Nil: none past the chat size.
    public var footprint: CloudChatSize?
    /// The largest size the account's plan gives, as the page read it (`cloudMachine.list` `plan.max_size`); nil: not known.
    public var planMax: CloudChatSize?
    /// Native Send authorization reserved before waiting for the speculative lease.
    var gestureTicket: String?
    /// The page's send again after its `cloud.signIn` signed in: authorized only by
    /// the click that sign-in kept for this ``key`` (``AgentPaneModel/takeCloudSignInGrant(_:)``), never a gesture.
    var signedIn = false
    /// The team to switch to before this send (the plan card's Switch to <team>): a team id of the
    /// person's, switched to by the App as the team picker does; nil keeps the active team.
    public var team: String?
    /// The machine size the composer's Cloud options picked (`size`, a ``CloudChatSize`` ladder name, cloudPlans.ts
    /// `CLOUD_SIZES`); nil: sized for the folder alone. It is a floor: the folder may still need more
    /// (``sized(_:local:)``). One past ``planMax`` is refused with the plan's upgrade (``requestedSizeRefusal``).
    public var requestedSize: CloudChatSize?
    /// The snapshot (`cloud.snapshot.list`) the chat's new machine boots from (`cloud.snapshot.restore`); nil: a
    /// fresh or warm machine. Never with ``machine``; it replaces ``environment`` (the snapshot has its own disk).
    public var snapshot: String?
    /// Environment variables the Cloud options set for this chat, carried to cmux-tui's start plan as is
    /// (`env_vars`); what each scope means on the machine is cmux-tui's (`link/start_chat_cli.rs` `PlanRequest`).
    public var envVars: [AgentPaneCloudStartEnvVar] = []
    /// Hosted MCP server ids (`/v1/mcp-servers`) the Cloud options picked for this chat, carried to the start
    /// plan as is (`mcp_servers`). Nil: not chosen, every server; empty: none.
    public var mcpServers: [String]?
    /// The page's empty chat this start replaces (a new chat whose local session opened before its
    /// first send, webviews App.tsx `emptyLocalChat`): the start is taken from a pane that shows that
    /// chat, and the App closes the tab with it once the Cloud chat opens. Nil: a pane with no chat.
    public var replacesChat: String?
    /// The page's send: a second call with the same key while one runs is the same send.
    public var key: String
    var autoPlaced = false
    /// The folder the copy uploads (the Git working copy that holds ``cwd``, else ``cwd``), set by
    /// the pane once it checked that folder against its roots too (``AgentPaneHandOff``); nil when
    /// the page named no folder. The App copies only this folder, never one it finds anew.
    public var uploadRoot: String?
    /// The Mac files this send's link chips may carry to the machine, set by the pane from what it
    /// authorized itself (``AgentPaneModel/cloudCarriedFiles(_:)``); never read from the page.
    public var carriedFiles: Set<String> = []
    /// Those of ``carriedFiles`` this app saved under Chat Uploads (in `~/Library`, which the upload
    /// CLI never reads from): cloned into the private paste folder first, as image copies are. Only
    /// app-owned files are staged: a staged copy no longer carries the CLI's folder rules.
    public var stagedFiles: Set<String> = []

    public init(task: String, cwd: String?, harness: String? = nil, model: String? = nil, key: String, environment: String? = nil, reservationKey: String? = nil, gestureTicket: String? = nil) {
        (self.task, self.cwd, self.harness, self.model, self.key) = (task, cwd, harness, model, key)
        self.environment = environment
        self.reservationKey = reservationKey
        self.gestureTicket = gestureTicket
    }

    /// The page's params, checked; nil for anything else.
    public init?(params: [String: Any]?) {
        let name = { (key: String) -> String?? in
            guard let value = params?[key] else { return .some(nil) }
            guard let text = value as? String, !text.isEmpty, text.count <= 128 else { return nil }
            return .some(text)
        }
        let attachments: [JSONValue]
        if let value = params?["attachments"] {
            guard let json = JSONValue(foundation: value), let list = json.arrayValue,
                  list.allSatisfy({ $0.objectValue != nil }) else { return nil }
            attachments = list
        } else { attachments = [] }
        guard let task = params?["task"] as? String,
              !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty,
              task.count <= AgentPaneRequest.maximumSandboxTask,
              let key = params?["key"] as? String, UUID(uuidString: key) != nil,
              let harness = name("harness"), let model = name("model"), let environment = name("environment"),
              let team = name("team"), let mode = name("mode"), let effort = name("effort"), let account = name("account"),
              let replacesChat = name("replacesChat"), let machine = name("machine"),
              machine.map(CloudSetup.isConnectionID) != false else { return nil }
        // A connection id only (``CloudSetup/isConnectionID(_:)``).
        if let account, !CloudSetup.isConnectionID(account) { return nil }
        let reservationKey = params?["reservationKey"]
        if let reservationKey, (reservationKey as? String).flatMap(UUID.init(uuidString:)) == nil { return nil }
        let gestureTicket = params?["gestureTicket"]
        if let gestureTicket, (gestureTicket as? String).flatMap(UUID.init(uuidString:)) == nil { return nil }
        let cwd = params?["cwd"]
        let repository = (cwd as? String).flatMap(AgentPaneGitHubFolder.repository)
        if let cwd, repository == nil, !((cwd as? String).map { $0.hasPrefix("/") && !$0.contains("\0") && $0.count <= 4096 } ?? false) { return nil }
        let home = params?["home"]
        if let home, !(home is Bool) || cwd != nil { return nil }
        self.init(task: task, cwd: repository == nil ? cwd as? String : nil, harness: harness, model: model, key: key, environment: environment, reservationKey: reservationKey as? String, gestureTicket: gestureTicket as? String)
        self.machine = machine
        (self.home, self.repository) = (home as? Bool ?? false, repository)
        self.team = team
        self.replacesChat = replacesChat
        self.autoPlaced = params?["autoPlaced"] as? Bool == true
        self.cloudOnly = params?["cloudOnly"] as? Bool == true
        self.mode = mode
        (self.effort, self.account) = (effort, account)
        self.attachments = attachments
        let signedIn = params?["signedIn"]
        if let signedIn, !(signedIn is Bool) { return nil }
        self.signedIn = signedIn as? Bool ?? false
        self.planMax = (params?["planMax"] as? String).flatMap(CloudChatSize.init(rawValue:)) // a size this app does not know: none
        // The Cloud options menu's picks: all well formed, or the start is refused (never run with part of them).
        guard let options = AgentPaneCloudStartOptions(params: params), options.snapshot == nil || machine == nil else { return nil }
        // A snapshot brings its own disk image (environment gives way to it), while a picked size still grows the restored machine.
        (self.requestedSize, self.snapshot, self.envVars, self.mcpServers) = (options.size, options.snapshot, options.envVars, options.mcpServers)
        self.size = options.size // a start with no folder to size keeps it; ``sized(_:local:)`` raises it for a folder
        if options.snapshot != nil { self.environment = nil }
    }

    public func onMachine(_ id: String) -> Self {
        var copy = self
        copy.machine = id
        return copy
    }

    // The send's machine, its create, tab and copy keys and its pin are cmux-tui's
    // (`cmux link start-chat`, cmux-tui `link/start_chat_cli.rs`), keyed by ``key``.

    /// The folder `cmux link sync push` copies for a chat in `folder`: the nearest folder at or
    /// above it holding `.git` (a Git working copy's top), else `folder` itself (as
    /// `CloudMoveFolder` picks it). Reads the disk.
    public nonisolated static func uploadRoot(of folder: String) -> String {
        // The folder and each one above it, up to `/`: a bounded walk, one step per path component.
        let components = (folder as NSString).pathComponents
        for count in stride(from: components.count, through: 1, by: -1) {
            let current = NSString.path(withComponents: Array(components.prefix(count)))
            if FileManager.checked.fileExists(atPath: (current as NSString).appendingPathComponent(".git")) { return current }
        }
        return folder
    }

    /// The git folders `cmux link sync push` copies with the working copy at `root` (its objects and
    /// refs): `root/.git` when it is a folder, else the folder a `.git` file names (`gitdir: X`, a
    /// linked worktree or `--separate-git-dir`), plus the common folder that one's `commondir` names.
    /// Each may lie outside `root`, so the send checks each the way it checks the folder. Empty
    /// outside git. Reads the disk.
    public nonisolated static func gitFolders(of root: String) -> [String] {
        let dotGit = (root as NSString).appendingPathComponent(".git")
        var isFolder: ObjCBool = false
        guard FileManager.checked.fileExists(atPath: dotGit, isDirectory: &isFolder) else { return [] }
        func resolved(_ path: String, against base: String) -> String {
            let path = path.trimmingCharacters(in: .whitespacesAndNewlines)
            return ((path.hasPrefix("/") ? path : (base as NSString).appendingPathComponent(path)) as NSString).standardizingPath
        }
        let own: String
        if isFolder.boolValue {
            own = dotGit
        } else {
            guard let text = try? String(blockingContentsOf: URL(fileURLWithPath: dotGit), encoding: .utf8),
                  let line = text.split(whereSeparator: \.isNewline).first, line.hasPrefix("gitdir:") else { return [dotGit] }
            own = resolved(String(line.dropFirst("gitdir:".count)), against: root)
        }
        var folders = [own]
        let commonFile = URL(fileURLWithPath: (own as NSString).appendingPathComponent("commondir"))
        if let common = try? String(blockingContentsOf: commonFile, encoding: .utf8), !common.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            folders.append(resolved(common, against: own))
        }
        return folders
    }

    /// The seed of the chat on the Cloud machine, in `cwd` (the folder's copy there): the person's
    /// prompt, sent once with the Send's gesture, on the agent, model and effort the page picked.
    /// `draft`: what the sending tab's composer held when the chat opened (typed after the Send), shown, never sent.
    public func seed(cwd: String?, draft: String? = nil) -> AgentPaneSeed {
        var seed = AgentPaneSeed(cwd: cwd, draft: draft, prompt: task, promptAttachments: attachments.isEmpty ? nil : attachments,
                                 promptBy: .person, harness: harness, model: model, mode: mode)
        seed.effort = effort; seed.hostedMcpServers = mcpServers
        seed.autoCloudStartKey = autoPlaced ? key : nil
        return seed
    }
}

/// `cloud.repickChat {machine?, name?}`: the person picked another machine in the environment picker
/// for a Cloud chat whose first send has not run (it failed, say "Claude is not signed in here"). The
/// App moves the chat there and sends its first prompt again (``AgentPaneModel/onCloudRepickChat``,
/// CmuxNextApp `CloudStartChat+Repick`), rather than leaving it on the machine it was on. `machine`: an
/// account Cloud machine's id (a row acpmux does not list); `name`: the machine's name as acpmux lists
/// it as a peer. At least one. Leo, 2026-10-31: he "picked zesty-indigo-lemur in the machine picker,
/// but the chat stayed on sr2-tunnel-probe".
public nonisolated struct AgentPaneCloudRepick: Sendable, Equatable {
    public var machine: String?
    public var name: String?

    public init(machine: String?, name: String?) {
        (self.machine, self.name) = (machine, name)
    }

    /// The page's params, checked; nil for anything else.
    public init?(params: [String: Any]?) {
        let params = params ?? [:]
        guard Set(params.keys).isSubset(of: ["machine", "name"]) else { return nil }
        func text(_ key: String) -> String?? {
            guard let value = params[key] else { return .some(nil) }
            guard let text = value as? String, !text.isEmpty, text.utf8.count <= 128,
                  text.unicodeScalars.allSatisfy({ $0.isASCII && !CharacterSet.controlCharacters.contains($0) }) else { return nil }
            return .some(text)
        }
        guard let machine = text("machine"), let name = text("name"), machine != nil || name != nil else { return nil }
        self.init(machine: machine, name: name)
    }
}

/// A new chat's first send that runs somewhere other than this Mac's chat: a Sandboxed send
/// (`sandbox.run`) or a Cloud chat (`cloud.startChat`). Both are the Send's own gesture, only for a
/// chat that has not started or opened here, one at a time, and while one runs no chat starts or
/// opens here. The send line drains first, so a start or open the page handed over before is counted.
@MainActor
struct AgentPaneHandOff {
    let model: AgentPaneModel

    func sandbox(task: String, agent: String?, key: String) async -> [String: Any] {
        guard let run = model.onSandboxRun else { return AgentPaneModel.unsupported("sandbox.run") }
        // Read as the send is issued, before `held` waits on the send line: the tab may close by then (#31109).
        let incognito = model.sendIsIncognito?() ?? true
        return await held("sandbox.run") { replacements, _ in
            await model.sandboxRuns.run(task: task, key: key) {
                defer { replacements.endSandbox() }
                return await run(task, agent, key, incognito)
            }
        }
    }

    /// The most a Cloud start or Sandboxed send waits for the send line, while it moves.
    nonisolated static let lineDrainLimit: Duration = .seconds(60)

    private static let cloudLog = Logger(subsystem: "com.cmuxterm.app.next", category: "app.cloud")

    /// `cloud.startChat`, and a refusal made here, before the App's start ran (the folder check, the
    /// gesture, an attachment), logged under `app.cloud` beside the App's own start failures: such a
    /// refusal never reaches CloudStartChat, so without this the log said nothing at all.
    func cloud(_ start: AgentPaneCloudStart) async -> [String: Any] {
        // The Send's gesture is taken as the start arrives, before anything here awaits (the folder
        // checks, the attachments, the send line): its age is judged at the Send, not after the
        // Mac's line. A start that waited behind a busy line (up to ``lineDrainLimit``) found the
        // gesture past its lifetime and was refused `transport.gesture_required` (cmux#73990,
        // 2026-12-03 21:51:02). Still one gesture per start: spent here, never kept for another.
        // A send again after a sign-in is authorized by the click that sign-in kept (`held`).
        let gesture = start.signedIn ? nil
            : takeGesture("cloud.startChat", ticket: start.gestureTicket, params: ["key": start.key])
        let reply = await cloudChecked(start, gesture: gesture)
        if let code = Self.refusedHere(reply) {
            Self.cloudLog.error("cloud start chat refused on this Mac before it reached Cloud (nothing was sent): \(code, privacy: .public)")
        }
        return reply
    }

    /// The codes this pane refuses a start with before the App's start runs, besides `transport.*`:
    /// an attachment Cloud can't take, a pane that can't start one, the send line or another hand-off
    /// still out (`held`), and the tab's one Sandboxed send (`AgentPaneSandboxRuns.refusal`). The page
    /// keeps the same list (webviews cloudStartProgress.ts `REFUSED_HERE`).
    nonisolated static let refusedHereCodes: Set<String> = ["cloud_attachments", "unsupported", "unavailable_now", "sandbox_busy", "sandbox_spent",
                                                             "cloud_folder_missing", "cloud_folder_home", "cloud_folder_secret"]

    /// The reply's code when this pane refused the start itself; nil for a success or the App's own failure.
    nonisolated static func refusedHere(_ reply: [String: Any]) -> String? {
        guard reply["ok"] as? Bool == false, let code = (reply["error"] as? [String: Any])?["code"] as? String else { return nil }
        return code.hasPrefix("transport.") || refusedHereCodes.contains(code) ? code : nil
    }

    /// Whether the App answered the start with Run on This Mac (``CloudMachineCap/runHereCode``).
    nonisolated static func runsHere(_ reply: [String: Any]) -> Bool {
        reply["ok"] as? Bool == false && (reply["error"] as? [String: Any])?["code"] as? String == CloudMachineCap.runHereCode
    }

    private func cloudChecked(_ start: AgentPaneCloudStart, gesture: Bool?) async -> [String: Any] {
        // The folder is a path on this Mac: a chat on another machine never names one to copy.
        guard let run = model.onCloudStartChat, !model.chatIsElsewhere else { return AgentPaneModel.unsupported("cloud.startChat") }
        var start = start
        if let reservationKey = start.reservationKey,
           !model.ownsCloudReservation(reservationKey) {
            // The pane's chat changed after this compose reserved (a harness switch): the Send goes cold
            // and that machine is released. Anything else is never attached: a page cannot bind a lease
            // owned by another compose or pane. The native model is the source of truth for the one live
            // reservation; page state is only a hand-off hint.
            guard await model.releaseLeftCloudReservation(reservationKey) else {
                return AgentPaneReply.failure(code: "unavailable_now", message: "unavailable_now")
            }
            start.reservationKey = nil
        } else if let reservationKey = start.reservationKey {
            model.markCloudReservationSent(reservationKey)
        }
        // A Send without the reservation: one still out is this pane's to release as it answers.
        if start.reservationKey == nil { model.dropCloudReservation() }
        (start.carriedFiles, start.stagedFiles) = await model.cloudCarriedFiles(start.attachments)
        guard AgentPaneCloudAttachments(start.attachments, files: start.carriedFiles, staged: start.stagedFiles) != nil else {
            return AgentPaneReply.failure(code: "cloud_attachments", message: AgentPaneCloudAttachments.refusal(start.attachments))
        }
        // The page names the folder the composer shows as the chat's, and the Send's gesture (`held`)
        // is the person's pick of it, as a typed folder's is for a chat that starts here
        // (AgentPaneTransport `grantTypedFolders`): it need not be one of the tab's roots. The folder,
        // the Git working copy that holds it and that copy's git folders (history, refs) are copied
        // off this Mac, so each must be a real folder that is never home or above it. Leo, on a Cloud
        // start of a folder inside a Git working copy refused as "This folder isn't open in this
        // tab": "what's this". Nil: the App uses the tab's folder.
        start.uploadRoot = nil
        if let cwd = start.cwd {
            switch await AgentPaneCloudStart.checkedFolder(cwd, home: model.transport.homeFolder) {
            case .success(let checked):
                start.cwd = checked.folder
                start.uploadRoot = checked.root
            case .failure(let refusal): return refusal.reply
            }
        }
        // The send again after a sign-in: the click that sign-in kept for this key authorizes it,
        // taken in `held` right before `run`, so a `cloud.signInCancel` the page sent first always wins.
        let grantKey = start.signedIn ? start.key : nil
        // The empty chat it replaces: its sign-in and set-up are this start's too (``AgentPaneModel/cloudStartReplaces``).
        if let chat = start.replacesChat, chat == model.sessionId { model.cloudStartReplaces = chat }
        let picksFolder = await AgentPaneCloudStart.picksFolder(start, transport: model.transport) // else a Send needs no gesture
        return await held("cloud.startChat", replacing: start.replacesChat, gesture: gesture,
                          signInGrant: grantKey, needsGesture: picksFolder) { [start] replacements, completion in
            var start = start
            if let completion, (completion.usesMachineLogin && completion.machine == nil)
                || (completion.bindsEnvironment && (completion.environment != start.environment
                    || (start.machine != nil && completion.machine != nil && start.machine != completion.machine))) {
                replacements.endSandbox()
                return AgentPaneReply.failure(code: "cloud_sign_in_cancelled", message: "cloud_sign_in_cancelled")
            }
            start.machine = completion?.machine ?? start.machine
            start.usesMachineLogin = completion?.usesMachineLogin == true
            let reply = await run(start)
            // The App answered Run on This Mac (a hybrid start's first turn, or the cap card's button): the
            // page now starts the chat here in the folder this send named. The Send's gesture went to this
            // start, which took that folder as the person's pick without making it a root, so the chat's
            // `session/new` was refused as outside the pane's folders (cmux#66911). The pick goes on here.
            if let folder = start.cwd, Self.runsHere(reply) {
                await model.transport.grantPicked(folder, trust: false)
            }
            // A chat that started on the machine keeps the hold, even if the App could not close this pane.
            // Placement handles the reservation when it binds the spare or picks a ready machine.
            if reply["ok"] as? Bool != true { replacements.endSandbox() } else if let key = start.reservationKey { model.cloudReservationBound(key) }
            return reply
        }
    }

    /// The shared guards, then `body` with the replacements held (it ends the hold).
    /// `replacing`: the page's empty chat a Cloud start replaces (``AgentPaneCloudStart/replacesChat``): a pane
    /// showing that chat may start, and the chat it opened does not hold the start back; nil: only a pane with none.
    /// `signInGrant`: the start's key, authorized only by the click its sign-in kept (no gesture);
    /// without that click (withdrawn, spent or stale) the send is `cloud_sign_in_cancelled`.
    /// `needsGesture` false: a gesture is spent if there is one, but none refuses nothing, except for a seeded prompt (``AgentPaneUserGestures/automationSeedWaits``).
    /// `gesture`: the Send's gesture as taken when the start arrived (``takeGesture(_:ticket:params:)``); nil: taken
    /// here, before the send line's wait, so the wait never ages it out.
    private func held(_ method: String, replacing chat: String? = nil, gesture taken: Bool? = nil,
                      signInGrant: String? = nil, needsGesture: Bool = true,
                      _ body: @MainActor (AcpmuxPaneReplacements, CloudSetup.SetupCompletion?) async -> [String: Any]) async -> [String: Any] {
        guard model.sessionId == nil || (chat != nil && model.sessionId == chat) else { return AgentPaneModel.unsupported(method) }
        let notNow = AgentPaneReply.failure(code: "unavailable_now", message: "unavailable_now")
        let transport = model.transport
        let gesture = signInGrant == nil ? taken ?? takeGesture(method, ticket: nil, params: nil) : false
        // A start waits for the line while it moves (a busy daemon sends slowly); a fixed 5 s refused
        // a slow but working line as `unavailable_now`. A line that stops moving still refuses.
        guard await transport.lineDrained(quiet: .seconds(5), limit: Self.lineDrainLimit) else { return notNow }
        if let refusal = model.sandboxRuns.refusal { return AgentPaneReply.failure(code: refusal, message: refusal) }
        let replacements = transport.replacements
        guard replacements.beginSandbox(replacingOpened: chat != nil) else { return notNow }
        let authorized: Bool
        var completion: CloudSetup.SetupCompletion?
        let free = !needsGesture && !transport.gestures.automationSeedWaits
        if let signInGrant {
            // No await from here to `body`'s `run`: the check and the start are one turn.
            guard let grant = model.takeCloudSignInGrant(signInGrant) else {
                replacements.endSandbox()
                return AgentPaneReply.failure(code: "cloud_sign_in_cancelled", message: "cloud_sign_in_cancelled")
            }
            completion = grant
            authorized = true
        } else {
            authorized = gesture || free
        }
        guard authorized else {
            replacements.endSandbox()
            return AgentPaneModel.transportFailure(.gestureRequired)
        }
        return await body(replacements, completion)
    }

    /// Spends the Send's gesture now: its reserved ticket (this connection's, fresh, for exactly this
    /// start), else the person's gesture within ``AgentPaneUserGestures/lifetime``, else the credit of
    /// the folder pick that spent the click (a too-big card's repository, #40957). True when one paid.
    /// Taken once per start and never given back, so no later frame can replay it.
    func takeGesture(_ method: String, ticket: String?, params: [String: Any]?) -> Bool {
        let transport = model.transport
        if let ticket, let params {
            // The pane's latest connection, even while its socket is down: needing an open socket refused the start (cmux#73990).
            return transport.gestures.redeem(ticket, connection: transport.connection ?? transport.current, method: method, params: params)
        }
        return transport.gestures.consume()
            || transport.pickCredit.take(connection: transport.current, now: transport.gestures.uptime, lifetime: AgentPaneUserGestures.lifetime) == true
    }
}

extension AgentPaneCloudStart {
    /// The clone row's fields for a seed's or copy's progress line (webviews `cloudStartProgress.ts`):
    /// `progress` (`received_bytes`, `bytes_total`, `objects`, `total_objects`, `files_done`,
    /// `files_total`), and `fallback` and `install_url` when a seed copied instead.
    nonisolated static func fields(_ progress: SeedProgress) -> [String: JSONValue] {
        let numbers: [(String, Int?)] = [("received_bytes", progress.bytesDone), ("bytes_total", progress.bytesTotal),
                                         ("objects", progress.objects), ("total_objects", progress.objectsTotal),
                                         ("files_done", progress.filesDone), ("files_total", progress.filesTotal)]
        var fields: [String: JSONValue] = [:]
        let counts = numbers.compactMap { key, value in value.map { (key, JSONValue.number(Double($0))) } }
        if !counts.isEmpty { fields["progress"] = .object(Dictionary(uniqueKeysWithValues: counts)) }
        if let code = progress.fallbackCode { fields["fallback"] = .string(code) }
        if let url = progress.installURL { fields["install_url"] = .string(url) }
        return fields
    }
}

extension AgentPaneCloudStart {
    /// How this start goes, for the card under the message (webviews `cloudStartProgress.ts`): the
    /// step it is on (`machine`, `folder`, `opening`), the folder it copies, and the machine and its
    /// size once known, keyed by the page's send so a card for another start ignores it.
    @MainActor public func progress(_ step: String, folder: String? = nil, machine: String? = nil, size: String? = nil,
                                    cloneState: String? = nil, clonePhase: String? = nil,
                                    cloneStartedAt: Double? = nil, cloneFinishedAt: Double? = nil,
                                    environmentId: String? = nil, setupState: String? = nil, setupStatus: String? = nil,
                                    setupStartedAt: Double? = nil, setupFinishedAt: Double? = nil,
                                    setupError: String? = nil, setupHasScript: Bool? = nil,
                                    cloneProgress: SeedProgress? = nil, leftOnMac: Int64? = nil, to view: AgentPaneView) {
        var value: [String: JSONValue] = ["key": .string(key), "step": .string(step)]
        if let folder { value["folder"] = .string(folder) }
        if let machine { value["machine"] = .string(machine) }
        if let size { value["size"] = .string(size) }
        var cloneFields: [String: JSONValue] = [:]
        if let cloneState { cloneFields["state"] = .string(cloneState) }
        if let clonePhase { cloneFields["phase"] = .string(clonePhase) }
        if let cloneStartedAt { cloneFields["startedAt"] = .number(cloneStartedAt) }
        if let cloneFinishedAt { cloneFields["finishedAt"] = .number(cloneFinishedAt) }
        if let cloneProgress { cloneFields.merge(Self.fields(cloneProgress)) { $1 } }
        // A first pass: the files left on this Mac, so the card says the copy is partial.
        if let leftOnMac, leftOnMac > 0 { cloneFields["left_on_mac"] = .number(Double(leftOnMac)) }
        if !cloneFields.isEmpty { value["clone"] = .object(cloneFields) }
        if let environmentId { value["environmentId"] = .string(environmentId) }
        var setupFields: [String: JSONValue] = [:]
        if let setupState { setupFields["state"] = .string(setupState) }
        if let setupStatus { setupFields["status"] = .string(setupStatus) }
        if let setupStartedAt { setupFields["startedAt"] = .number(setupStartedAt) }
        if let setupFinishedAt { setupFields["finishedAt"] = .number(setupFinishedAt) }
        if let setupError { setupFields["error"] = .string(setupError) }
        if let setupHasScript { setupFields["hasScript"] = .bool(setupHasScript) }
        if !setupFields.isEmpty { value["setup"] = .object(setupFields) }
        let push = JSONValue.object(value)
        view.model.noteCloudStartProgress(push) // a page built again shows the steps so far (AgentPaneCloudStartResume)
        view.deliver([AgentPageEvent(kind: "cloudStartProgress", value: push)],
                     scripts: ["window.cmuxAcpmuxBridge?.cloudStartProgress?.(\(push.compactText));"])
    }

    /// Whether the card's machine step says "Waking machine": while the start's machine settles out of a pause or
    /// a resume in flight, as Rust's `cloud_move_settle` answers (ask-259986a6c4). Keeps the step it is on.
    @MainActor public static func waking(_ on: Bool, start key: String, to view: AgentPaneView) {
        let push = JSONValue.object(["key": .string(key), "waking": .bool(on)])
        view.deliver([AgentPageEvent(kind: "cloudStartProgress", value: push)],
                     scripts: ["window.cmuxAcpmuxBridge?.cloudStartProgress?.(\(push.compactText));"])
    }
}

extension AgentPaneModel {
    /// `cloud.signIn {key}`: the Cloud start card's Sign in, on its click. Signs the app's Cloud account
    /// in (no browser when it already is, in another pane, window or Settings) and keeps the click for
    /// the page's one send again of start `key` (`cloud.startChat {..., signedIn: true}`). The page owns
    /// the rest: the card's waiting state, the wait's deadline and its cancel (webviews cloudSignIn.ts).
    func signInToCloud(key: String) async -> [String: Any] {
        guard onCloudStartChat != nil, !chatIsElsewhere, sessionId == nil || sessionId == cloudStartReplaces else { return Self.unsupported("cloud.signIn") }
        guard transport.gestures.consume() else { return Self.transportFailure(.gestureRequired) }
        let generation = cloudSignInGeneration
        var signedIn = onCloudSignedIn?() == true
        if !signedIn, let signIn = onCloudSignIn {
            // One browser sign-in per pane: a click after a cancel, while that browser is still open,
            // waits on it again; a second `auth.signIn()` would end it and lose its progress.
            let browser = cloudSignInBrowser ?? Task { @MainActor in await signIn() }
            cloudSignInBrowser = browser
            signedIn = await browser.value
            if cloudSignInBrowser == browser { cloudSignInBrowser = nil }
        }
        guard signedIn else { return AgentPaneReply.failure(code: "not_signed_in", message: "Sign in to continue") }
        // The page left Cloud or gave up meanwhile: the sign-in stands, but no click is kept.
        guard cloudSignInGeneration == generation else {
            return AgentPaneReply.failure(code: "cloud_sign_in_cancelled", message: "cloud_sign_in_cancelled")
        }
        keepCloudSignInGrant(key, generation: generation)
        return AgentPaneReply.success(["signedIn": true])
    }

    /// `cloud.setUp {key, action, family}`: the Set up Cloud card's button, on its click. Runs that way
    /// in (Settings > Cloud > Cloud models at the family's form), waits for a connection serving `family` and keeps the click for
    /// the page's one send again of start `key` (`cloud.startChat {..., signedIn: true}`), as
    /// `cloud.signIn` does: the chat starts with no retyping once one appears. `cloud.signInCancel`
    /// withdraws it (the page left Cloud, or gave up).
    func setUpCloud(key: String?, action: String, family: String, machine: String?, environment: String? = nil) async -> [String: Any] {
        guard let onCloudSetUp, let way = CloudSetup.Action(rawValue: action),
              key == nil || (onCloudStartChat != nil && !chatIsElsewhere && (sessionId == nil || sessionId == cloudStartReplaces)),
              machine.map({ ownsCloudConnectionMachine?($0) == true }) != false else {
            return Self.unsupported("cloud.setUp")
        }
        guard transport.gestures.consume() else { return Self.transportFailure(.gestureRequired) }
        guard let key else {
            return await setUpCloudFromPicker { await onCloudSetUp(way, family, machine, environment) }
        }
        let generation = cloudSignInGeneration
        cloudSetUpWait?.cancel() // one wait per pane: a newer click replaces it
        let wait = Task { await onCloudSetUp(way, family, machine, environment) } // the model's own actor: it only awaits the App's wait
        cloudSetUpWait = wait
        let result = await wait.value
        let current = cloudSetUpWait == wait
        if current { cloudSetUpWait = nil }
        if current, let failed = Self.setUpFailure(result) { return failed }
        guard case .success(let completion) = result, current, cloudSignInGeneration == generation else {
            return AgentPaneReply.failure(code: "cloud_sign_in_cancelled", message: "cloud_sign_in_cancelled")
        }
        keepCloudSignInGrant(key, generation: generation, completion: completion)
        return AgentPaneReply.success(["ready": true])
    }

    /// Opens Settings > Cloud > Cloud models for the named family. The picker reads `cloud.setup.state` again when reopened.
    func connectCloud(family: String, machine: String?, environment: String? = nil) async -> [String: Any] {
        guard let onCloudConnect else { return Self.unsupported("cloud.connect") }
        let recoveryMachine: String?
        let recoverySession: String?
        if chatIsElsewhere {
            guard family == "claude", let mayRecoverCloudConnection, let tab = tabKey(),
                  let session = sessionId else { return Self.unsupported("cloud.connect") }
            guard transport.gestures.consume() else { return Self.transportFailure(.gestureRequired) }
            guard let owned = await mayRecoverCloudConnection(tab), tab == tabKey(), session == sessionId,
                  machine == nil || machine == owned else { return Self.unsupported("cloud.connect") }
            recoveryMachine = owned
            recoverySession = session
        } else {
            guard onCloudStartChat != nil, machine.map({ ownsCloudConnectionMachine?($0) == true }) != false else {
                return Self.unsupported("cloud.connect")
            }
            guard transport.gestures.consume() else { return Self.transportFailure(.gestureRequired) }
            recoveryMachine = machine
            recoverySession = nil
        }
        onCloudConnect(family, recoveryMachine, chatIsElsewhere ? nil : environment, recoverySession)
        return AgentPaneReply.success()
    }

    /// Cloud launch support and credential readiness are independent. Only readiness can be unknown
    /// for an individual supported family.
    /// Only a new chat's page asks for this state.
    func cloudSetupState(machine: String?, environment: String? = nil) async -> [String: Any] {
        guard let onCloudServed, onCloudStartChat != nil, !chatIsElsewhere else { return Self.unsupported("cloud.setup.state") }
        let state = await onCloudServed(machine, environment)
        var fields: [String: Any] = [
            "families": state.families,
            "runnableFamilies": Array(Set(CloudSetup.families).union(state.families.keys)).sorted(),
            "servedHarnesses": state.servedHarnesses,
            "pendingHarnesses": state.pendingHarnesses,
            "unavailableEndpointHarnesses": state.unavailableEndpointHarnesses,
            "reasons": state.reasons.mapValues(\.rawValue),
        ]
        if let matches = state.environmentMatches { fields["environmentMatches"] = matches }
        return AgentPaneReply.success(fields)
    }

    /// The model picker's setup has its own bounded wait and keeps no click for a start.
    private func setUpCloudFromPicker(_ run: @escaping @MainActor () async -> Result<CloudSetup.SetupCompletion, CloudSetup.SetUpEnd>) async -> [String: Any] {
        pickerSetUpWait?.cancel()
        let wait = Task { await run() }
        pickerSetUpWait = wait
        let deadline = DemandTimer(owner: "agent-pane-picker-cloud-set-up")
        deadline.schedule(after: Self.pickerSetUpLimit) { wait.cancel() }
        let result = await wait.value
        deadline.cancel()
        let current = pickerSetUpWait == wait
        if current { pickerSetUpWait = nil }
        if current, let failed = Self.setUpFailure(result) { return failed }
        guard current, !wait.isCancelled, case .success = result else {
            return AgentPaneReply.failure(code: "cloud_sign_in_cancelled", message: "cloud_sign_in_cancelled")
        }
        return AgentPaneReply.success(["ready": true])
    }

    /// A set up whose in-place sign-in failed (cmux#63349): `cloud_setup_failed` with acpmux's code, so the card
    /// stops waiting, says why and offers Try again. Nil for any other end.
    static func setUpFailure(_ result: Result<CloudSetup.SetupCompletion, CloudSetup.SetUpEnd>) -> [String: Any]? {
        guard case .failure(.failed(let code)) = result else { return nil }
        return AgentPaneReply.failure(code: "cloud_setup_failed", message: code)
    }

    /// How long the picker's set up waits for a connection: the Set up Cloud card's (cloudSetup.ts `CLOUD_SETUP_LIMIT_MS`).
    static let pickerSetUpLimit: Duration = .seconds(600)

    /// `cloud.setupState`: `{families: {claude: Bool, codex: Bool}}` (``CloudSetup/serving()``), or `{}` when nothing
    /// could be read, which the picker reads as nothing to hold back.
    func cloudPickerSetupState() async -> [String: Any] {
        guard let families = await onCloudSetupState?() else { return AgentPaneReply.success([:]) }
        return AgentPaneReply.success(["families": families])
    }

    /// `cloud.signInCancel {expired?}`: the page stopped waiting on a `cloud.signIn` (it left Cloud, or
    /// its deadline passed), so the kept click goes and a sign-in still out keeps none. An expired one
    /// also ends its browser sign-in (the App's sign-in ends its auth attempt on that), so the card's
    /// Sign in again opens a fresh one instead of waiting on the abandoned one.
    func cancelCloudSignIn(expired: Bool) -> [String: Any] {
        cloudSignInGeneration += 1
        cloudSignInGrant = nil
        cloudSetUpWait?.cancel()
        cloudSetUpWait = nil
        if expired {
            cloudSignInBrowser?.cancel()
            cloudSignInBrowser = nil
        }
        return AgentPaneReply.success()
    }

    /// How long a sign-in's kept click waits for the page's send again; the page sends it at once.
    nonisolated static let cloudSignInGrantLifetime: Duration = .seconds(30)

    /// Keeps the click of a `cloud.signIn` that signed in, for one send again of the start `key`
    /// while ``cloudSignInGeneration`` is still `generation`.
    func keepCloudSignInGrant(_ key: String, generation: Int, completion: CloudSetup.SetupCompletion = .init()) {
        cloudSignInGrant = (key, generation, ContinuousClock.now.advanced(by: Self.cloudSignInGrantLifetime), completion)
    }

    /// Takes the kept click for the start `key` within its lifetime. Any try spends it.
    func takeCloudSignInGrant(_ key: String) -> CloudSetup.SetupCompletion? {
        guard let grant = cloudSignInGrant else { return nil }
        cloudSignInGrant = nil
        guard grant.key == key, grant.generation == cloudSignInGeneration, ContinuousClock.now < grant.until else { return nil }
        return grant.completion
    }
}
