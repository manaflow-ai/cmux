import CmuxNextAgentLanes
import Foundation
import CmuxNextAccounts
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextPages
import CmuxNextSettings
import CmuxNextSidebar
import CmuxNextTabs

/// The New Tab page's chats. The cards read the app's one Chats feed (acpmux's device chat index,
/// newest few). The All chats list (cx-n0i9; the sidebar has no All chats since 2026-10-10) pages
/// from the daemon on demand (`chats.page`): the socket read and decode run off the main actor,
/// and only one page of rows reaches it. Everything opens through the shared Open Chat path
/// (``ChatsOpenCoordinator``): one click a new workspace with the agent pane, Open in Terminal
/// from a row's right-click menu. Every page also gets the saved environments, which only a New
/// Tab page may read or edit (``AgentPaneEnvironmentRequest``).
@MainActor
final class AgentPageChats {
    private(set) var chats: [AgentPaneDeviceChat] = []
    /// The Recently Closed section's newest items (NewTabClosed).
    var closed: AgentPaneClosedList = .empty
    private(set) var open: (@MainActor (String) -> Void)?
    private(set) var openInTerminal: (@MainActor (String) -> Void)?
    /// View Only from a row's right-click menu (``ChatsOpenCoordinator/open(_:inTerminal:watch:replacing:)``).
    private(set) var watch: (@MainActor (String) -> Void)?
    /// A row of the New Tab page's All chats: the chat opens in that page's tab, which becomes the
    /// chat (`(chat key, page tab key)`, Lawrence 2026-10-11: "like a browser link").
    private(set) var openHere: (@MainActor (String, String) -> Void)?
    private(set) var page: ((AgentPaneChatsQuery) async -> AgentPaneChatsPage?)?
    /// This Mac's saved environments, one store for every page (AgentTabStore.wired); none in a
    /// run with no state folder, where New Tab pages list none.
    var environments: (any AgentPaneEnvironmentStoring)?
    /// A new chat's Sandboxed send (``AgentPaneModel/onSandboxRun``), one runner for every page.
    var sandboxRun: (@MainActor (String, String?, String, Bool) async -> [String: Any])?
    /// The signed-in person's platform environment API, through the existing install mint and Rust transport.
    var cloudEnvironment: (@MainActor (AgentPaneCloudEnvironmentRequest) async -> [String: Any])?, cloudSnapshotList: (@MainActor (AgentPaneCloudSnapshotRequest) async -> [String: Any])?, cloudSpareWarm: (@MainActor (AgentPaneCloudSpareWarmRequest) -> Void)?
    var cloudReservation: (@MainActor (AgentPaneView?, AgentPaneCloudReservationRequest) async -> [String: Any])?
    var cloudFolderPrewarm: (@MainActor (String) -> Void)?
    /// The reserved machine's prep for a compose's Send (``CloudComposePrep``), which the Send adopts (``CloudStartChat``).
    var composePrep: CloudComposePrep?
    /// A new chat's first send in Cloud (``CloudStartChat``), one runner for every page, given the pane that sent.
    var cloudStart: (@MainActor (AgentPaneView?, AgentPaneCloudStart) async -> [String: Any])?, cloudSendGesture: (@MainActor (AgentPaneView?) -> Void)?
    /// The app's Cloud account sign-in, awaited by an inline first-send recovery card, and whether it is signed in now.
    var cloudSignIn: (@MainActor () async -> Bool)?
    var cloudSignedIn: (@MainActor () -> Bool)?
    var mayRecoverCloudConnection: (@MainActor (String) async -> String?)?
    var cloudSetup: CloudSetup? // Set up Cloud's ways in and the picker's read (``AgentPaneModel/useCloudSetup(_:)``)
    var gitHub: AgentPaneGitHub? // the new chat folder picker's GitHub section (``AgentPaneGitHub``)
    /// Another machine picked for a Cloud chat whose first send has not run (``CloudStartChat``'s repick), given the pane.
    var cloudRepick: (@MainActor (AgentPaneView?, AgentPaneCloudRepick) async -> [String: Any])?
    /// The chats Cloud starts opened, by their tab's key, for this run of the App: a repick moves only one
    /// of these. A relaunched App has none, and a pick there does what it did before.
    var cloudStarted: AgentTabMap<AgentPaneCloudStarted> = .init()
    /// The app-level waiter on every Sandboxed send's Run, and its notification (``SandboxRunNotices``).
    private(set) var runNotices: SandboxRunNotices?
    /// A Cloud chat's hand-off turn (``CloudHandoffTurnOpener``), one runner for every page, given the pane that asked.
    var handoffTurn: (@MainActor (AgentPaneView?, String) async -> [String: Any])?
    /// "Fork first" on a risky step of a Cloud chat (``CloudHandoffTurnOpener/forkFirst(_:services:)``), one runner for every page, given the pane that asked.
    var forkFirst: (@MainActor (AgentPaneView?, AgentPaneForkFirst) async -> [String: Any])?
    /// The app-level waiter on every hand-off of a chat to a Cloud machine, and its notification.
    private(set) var handoffNotices: HandoffNotices?

    /// A click on banner `id` of a Run or a hand-off; false when it is neither's.
    func openNotice(banner id: String) -> Bool {
        runNotices?.open(banner: id) == true || handoffNotices?.open(banner: id) == true
    }

    /// The app quits: every Run's and hand-off's wait ends (the saved ones resume at the next launch).
    func stopNotices() {
        runNotices?.stop()
        handoffNotices?.stop()
    }

    /// Follows `feed` for every page of `tabs`; cards open through `opener`.
    static func wire(_ tabs: AgentTabStore, to feed: ChatsFeed, opener: ChatsOpenCoordinator) {
        tabs.pageChats.follow(feed, open: { [weak opener] key in opener?.open(key) }) { [weak tabs] in
            guard let tabs else { return [] }
            return Array(tabs.views.values) + tabs.standaloneViews.allObjects
        }
    }

    /// The All chats list's pages come from `environment`'s daemon; rows open through `opener`.
    static func wirePager(_ tabs: AgentTabStore, environment: AcpmuxEnvironment?, opener: ChatsOpenCoordinator) {
        let chats = tabs.pageChats
        if chats.open == nil { chats.open = { [weak opener] key in opener?.open(key) } }
        chats.openInTerminal = { [weak opener] key in opener?.openInTerminal(key) }
        chats.watch = { [weak opener] key in opener?.open(key, watch: true) }
        chats.openHere = { [weak opener] key, page in opener?.open(key, replacing: page) }
        guard let environment else { return }
        chats.page = { query in
            // One bounded page (<= AgentPaneChatsQuery.maximumLimit rows), read and decoded off the main actor.
            guard var page = try? await environment.chatsPage(query) else { return nil }
            page.design = SidebarChatsDesign.tunable.value.rawValue
            return page
        }
    }

    /// The cards follow their window (acpmux sorts and pages; only that window's changes push).
    func follow(_ feed: ChatsFeed, open: @escaping @MainActor (String) -> Void, views: @escaping @MainActor () -> [AgentPaneView]) {
        self.open = open
        let window = feed.windows.window(AcpmuxChatWindows.Spec.newTabCards.window)
        window.follow(self) { [weak self] rows in
            guard let self, AgentPaneDeviceChat.replace(&chats, with: Self.deviceChats(rows)) else { return }
            for view in views() { view.deviceChats = chats }
        }
        feed.windows.open(.newTabCards)
        chats = Self.deviceChats(window.rows)
    }

    /// A new page starts with the current chats and closed items.
    func seed(_ view: AgentPaneView) {
        view.deviceChats = chats
        view.recentlyClosed = closed
        view.model.startFolders.environments = environments
        view.model.onSandboxRun = sandboxRun
        view.model.sendIsIncognito = { [weak self, weak view] in view.flatMap { self?.runNotices?.sendIsIncognito($0) } ?? true }
        view.model.onCloudEnvironment = cloudEnvironment; view.model.onCloudSnapshotList = cloudSnapshotList; view.model.onCloudSpareWarm = cloudSpareWarm
        if let run = cloudReservation {
            view.model.onCloudReservation = { @MainActor [weak view] (request: AgentPaneCloudReservationRequest) async -> [String: Any] in
                await run(view, request)
            }
        } else {
            view.model.onCloudReservation = nil
        }
        view.model.onCloudFolderChanged = cloudFolderPrewarm
        if let prep = composePrep {
            view.model.onCloudComposePrep = { @MainActor [weak prep] (intent: AgentPaneCloudComposePrep) -> Void in prep?.prepare(intent) }
        } else {
            view.model.onCloudComposePrep = nil
        }
        let sendGesture = cloudSendGesture; view.model.onCloudSendGesture = { @MainActor [weak view] () -> Void in sendGesture?(view) } // typed out: Xcode 26.6 could not type the `map` form
        if let run = handoffTurn {
            view.model.onCloudHandoffTurn = { @MainActor [weak view] (session: String) async -> [String: Any] in
                await run(view, session)
            }
        } else {
            view.model.onCloudHandoffTurn = nil
        }
        if let run = forkFirst {
            view.model.onCloudForkFirst = { @MainActor [weak view] (fork: AgentPaneForkFirst) async -> [String: Any] in
                await run(view, fork)
            }
        } else {
            view.model.onCloudForkFirst = nil
        }
        // Written out with its type: Xcode 26.6 could not type the `map` form.
        if let run = cloudStart {
            view.model.onCloudStartChat = { @MainActor [weak view] (start: AgentPaneCloudStart) async -> [String: Any] in
                await run(view, start)
            }
        } else {
            view.model.onCloudStartChat = nil
        }
        view.model.onCloudSignIn = cloudSignIn
        view.model.onCloudSignedIn = cloudSignedIn
        view.model.useCloudSetup(cloudSetup)
        view.model.mayRecoverCloudConnection = mayRecoverCloudConnection
        view.useGitHub(gitHub)
        if let run = cloudRepick {
            view.model.onCloudRepickChat = { @MainActor [weak view] (repick: AgentPaneCloudRepick) async -> [String: Any] in
                await run(view, repick)
            }
        } else {
            view.model.onCloudRepickChat = nil
        }
    }

    /// Sandboxed sends run through `services`' signed-in Cloud client (hq#3367), only while Labs >
    /// Show Preview Features is on and Cloud isn't turned off by policy. Each waits for its Run's
    /// receipt through ``CloudDaemon/runSandbox(task:agent:timeoutMs:idempotencyKey:incognito:teardown:callsMargin:now:follow:)``,
    /// which answers by the task timeout plus teardown whatever the calls do. The Run's wait is
    /// ``SandboxRunNotices``': it goes on after the tab closes and notifies when the Run ends.
    static func wireSandbox(_ tabs: AgentTabStore, services: AppServices) {
        let notices = SandboxRunNotices(services: services)
        tabs.pageChats.runNotices = notices
        (tabs.pageChats.cloudStart, tabs.pageChats.cloudSendGesture) = (CloudStartChat.runner(tabs, services: services), CloudStartChat.sendGesture(tabs, services: services))
        tabs.pageChats.cloudSignIn = { [weak services] in await services?.cloud.auth.signInEndedOnCancel() ?? false }
        tabs.pageChats.cloudSignedIn = { [weak services] in services?.cloud.auth.isSignedIn ?? false }
        CloudStartChat.wireSetup(services)
        tabs.pageChats.cloudSetup = services.cloud.setup
        tabs.pageChats.mayRecoverCloudConnection = { [weak services] tabID in
            guard let services, let (tab, _) = services.locateTab(tabID),
                  let daemon = try? services.machines.agentDaemon(forTab: tab), !daemon.isLocal,
                  let machine = services.machines.session(daemon.machineID) else { return nil }
            return await CloudMove.ownerAnswer(machine).vmKind == "owner" ? machine.machineID : nil
        }
        tabs.pageChats.cloudRepick = CloudStartChat.repickRunner(tabs, services: services)
        tabs.pageChats.gitHub = .live(CloudGitHubPicker(auth: services.cloud.auth, identity: services.cloud.installIdentity)) { LinkRouter.shared.openGitHubConnect($0) }
        let warmFolder: @MainActor (String) -> Void = { [weak services] folder in
            guard let services, !services.registry.disabledFeatures.contains(.cloud), services.cloud.mayCallCloud,
                  !AgentPaneGitHubFolder.isRepository(folder),
                  AgentPaneCloudFolderRefusal.written(folder, home: NSHomeDirectory()) == nil else { return }
            services.cloud.folderPrewarm.warm(folder: folder) { [weak services] size in
                guard let services,
                      services.settings.flatMap({ CloudNewWorkspaceSetting().defaultMachineShape(in: $0.snapshot.root) }) == nil else { return }
                CloudStartChat.warmSpare(services, size: size)
            }
        }
        tabs.pageChats.cloudFolderPrewarm = warmFolder
        let composePrep = CloudComposePrep(services: services); tabs.pageChats.composePrep = composePrep
        let openLeaseGate = AgentPaneCloudReservationRequest.OpenLeaseGate(); tabs.pageChats.cloudReservation = { [weak tabs, weak services, weak composePrep] view, request in
            guard let services else { return AgentPaneReply.failure(code: "cloud_disabled", message: "cloud_disabled") }
            if request.release, let key = request.composeKey { composePrep?.release(key) }
            if !request.release, services.cloud.mayCallCloud {
                CloudStartChat.warmSpare(services)
                Task { await services.cloud.capability.prefetch(services.cloud.installIdentity) } // never awaited (task-owner: fire and forget): Send's gesture ticket waits only on the reserve
                if let folder = view?.model.composerFolder ?? CloudStartChat.localTab(view, tabs, services)?.cwd {
                    warmFolder(folder)
                }
            }
            return await request.run(allowed: !services.registry.disabledFeatures.contains(.cloud) && services.cloud.mayCallCloud, binary: services.cloud.move.cli,
                                     configuration: services.cloud.configuration, auth: services.cloud.auth, openLeaseGate: openLeaseGate, install: { try await services.cloud.installIdentity.installToken() }) { [weak services, weak composePrep, key = request.composeKey] machine in
                services?.cloud.spareReadiness.prime(machine, dials: true)
                if let key { composePrep?.reserved(key, machine: machine) } // the Send's folder and agent get ready on it once the page says which (`cloud.prepareCompose`)
            } // no login copy onto the reserve's machine (its agents reach models through its edge); keyed, linked and dialed before Send
        }
        tabs.pageChats.cloudEnvironment = { [weak services] request in
            guard let services else { return AgentPaneReply.failure(code: "cloud_disabled", message: "cloud_disabled") }
            return await request.run(
                allowed: !services.registry.disabledFeatures.contains(.cloud) && services.cloud.mayCallCloud,
                connection: services.machines.local.connection, platform: services.cloud.configuration.artifactsAPIBaseURL()) {
                    let team = try await services.cloud.auth.accessTokenTeam(requested: nil)
                    return (try await services.cloud.installIdentity.accessToken(team: team)).accessToken
                }
        }
        tabs.pageChats.cloudSnapshotList = { [weak services] request in await CloudStartOptions.listReply(request, refusal: services.map { $0.registry.disabledFeatures.contains(.cloud) || !$0.cloud.mayCallCloud ? "cloud_disabled" : $0.cloud.isSignedIn ? nil : "not_signed_in" } ?? "cloud_disabled", activeTeam: services?.cloud.auth.teamID, appOps: services?.cloud.appOps ?? CloudStartOptions.noAppOps, teamOps: { team in services.map { CloudPersonCreate.ops($0.cloud.sessionCall(team: team), after: {}) } ?? CloudStartOptions.noAppOps }) { (($0 as? CloudAppOpFailure)?.code, CloudStrings.errorText($0)) } }; tabs.pageChats.cloudSpareWarm = { [weak services] request in if let services { CloudStartChat.warmSpare(services, size: request.size) } } // the composer's Cloud options' snapshots and size pre-warm
        notices.start()
        let handoffs = HandoffNotices(services: services)
        tabs.pageChats.handoffNotices = handoffs
        handoffs.start()
        tabs.pageChats.handoffTurn = CloudHandoffTurnOpener.runner(tabs, services: services)
        tabs.pageChats.forkFirst = CloudHandoffTurnOpener.forkFirst(tabs, services: services)
        tabs.pageChats.sandboxRun = { [weak services] task, agent, key, incognito in
            guard let services else { return AgentPaneReply.failure(code: "cloud_disabled", message: "cloud_disabled") }
            // Cloud turned off by policy, or the managed team it requires missing: a definite
            // refusal, nothing was asked of the server.
            guard !services.registry.disabledFeatures.contains(.cloud), services.cloud.mayCallCloud else {
                return AgentPaneReply.failure(code: "cloud_disabled", message: "cloud_disabled")
            }
            // Not behind Labs (Leo, 2026-10-30: "i dont like putting so much stuff in labs"): the
            // person picked Sandboxed and sent, Cloud is allowed and they are signed in. `account` is the account and team
            // they sent under, read now: the daemon starts the Run only while the app is still on them (CloudDaemon.runSandbox).
            guard services.cloud.isSignedIn, let account = services.cloud.auth.runAccount else { return AgentPaneReply.failure(code: "not_signed_in", message: "not_signed_in") }
            let team = account.team, api = services.cloud.machineAPI.sending(as: account) // the Stack team, as followed
            let follow: @Sendable (String) async throws -> Data = { id in
                try await notices.follow(id: id, task: task, key: key, team: team, incognito: incognito)
            }
            return await AgentPaneReply.sandbox({ try await api.runSandbox(task: task, agent: agent, idempotencyKey: key, incognito: incognito, follow: follow) },
                                                code: AgentPageChats.sandboxCode)
        }
    }

    /// A Sandboxed send's failure as the page's code (AgentPaneReply keeps only the codes it words).
    /// A refusal answered before the server stored anything is definite, so the tab may send again.
    nonisolated static func sandboxCode(_ error: any Error) -> String {
        switch error as? CloudAPIError {
        // An expired or revoked session: sign in again.
        case .notSignedIn?, .http(401, _, _, _, _)?: "not_signed_in"
        // A rate limit, or no backend configured: nothing was stored or sent.
        case .http(429, _, _, _, _)?, .noBackend?: "unavailable_now"
        // A Run API with no sandboxed Runs yet asks for a repository source and recipe. It refuses the
        // body before storing anything, so Sandboxed isn't enabled here, and the tab may send again.
        case .http(400, "run_source_required"?, _, _, _)?, .http(400, "run_recipe_required"?, _, _, _)?:
            "run_sandbox_unavailable"
        case let other?: other.code
        case nil: "unavailable"
        }
    }

    /// The newest chats, as the page cards take them.
    static func deviceChats(_ chats: [AcpmuxChat]) -> [AgentPaneDeviceChat] {
        chats.prefix(AgentPaneDeviceChat.maximumPushed).map {
            AgentPaneDeviceChat(key: $0.id, harness: $0.harness, title: $0.title, updatedAt: $0.updatedAt)
        }
    }
}
