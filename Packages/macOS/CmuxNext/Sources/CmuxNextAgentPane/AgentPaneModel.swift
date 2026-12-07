public import AppKit
public import CmuxNextCloud
public import CmuxNextDesign
public import CmuxNextSettings
public import Foundation
public import Observation

/// One agent pane's host-side state: which acpmux session it shows. The
/// session, its transcript and every chat action live in acpmux and the
/// page; this only answers the page's host requests.
@Observable
public final class AgentPaneModel {
    /// The session the page last reported, nil for a new chat that has not sent its first prompt.
    public private(set) var sessionId: String?
    /// Page projection of its single session-host Git capability read, never an authorization grant.
    public private(set) var checkpointAvailable = false
    @ObservationIgnored public var onCheckpointAvailability: ((Bool) -> Void)?
    /// The composer holds text or chips (`pane.composerFilled`): a swap to the terminal asks the page for its draft only then.
    @ObservationIgnored public internal(set) var composerFilled = false
    /// The page commands the native palette may run in this chat now (`pane.commandAvailability`).
    public internal(set) var pageCommands: Set<String> = []
    /// The page drew its first frame (`pane.painted`).
    public internal(set) var hasPainted = false
    /// That first frame drew a chat from a kept tail (`pane.painted`'s
    /// `drewKeptTail`, tailCache.ts): it is already on screen, so the pane's
    /// loading state shows the page in one frame instead of fading it in
    /// (``AgentPaneView/pageFades(hasNewTab:isVisible:fromKeptTail:)``). False
    /// for a chat read cold, for a page that says nothing, and for the host's
    /// own give-up path, which keep the fade unless a child-window page is replacing a saved frame.
    public internal(set) var paintedFromKeptTail = false
    /// That first frame was the chat's settled view (`pane.painted`'s `settled`, hq#9655 stage 1):
    /// the chat as it stands, not a partial page on its way to it. The loading state ends on it in
    /// one step, as for a kept tail. False for a page that says nothing and for the give-up path.
    public internal(set) var paintedSettled = false
    /// The first reveal came from the page's after-render report, rather than the watchdog.
    @ObservationIgnored var pageReportedPaint = false
    @ObservationIgnored var paintWaiters: [() -> Void] = []; @ObservationIgnored var bootPaint = AgentPaneBootPaint()
    /// Told each paint report of a page reloading under its picture (``AgentPaneView/reloadUnderCover(_:)``),
    /// with whether that frame drew the chat as it stands (a kept tail or the settled view).
    @ObservationIgnored var reloadPaintWaiters: [(_ settled: Bool) -> Void] = []
    /// The chat whose settled paint this pane last published (``RemoteChatEvents``): a repaint publishes nothing.
    @ObservationIgnored var livePaintedSession: String?
    /// The waits for another process this open ran before its first paint, as the host sees them.
    @ObservationIgnored public internal(set) var openWaits = AgentPaneOpenWaits()
    /// The page's acpmux client is connected and its page actions answer (`pane.clientReady`); false
    /// while it connects or after it lost its connection. A prewarmed New Tab page serves a tab
    /// opening an existing chat only while this holds (`NewTabSparePool.takeConnectedSpare`).
    @ObservationIgnored public internal(set) var clientReady = false
    /// Tells the page to take the files another app sent (``AgentPaneView/attachExternal(_:claimed:)``).
    /// Runs on every `pane.clientReady` while files are still held (``AgentPaneDroppedPaths/holdsExternal``),
    /// not once: a command sent to a page whose connection then restarts (a handshake sets
    /// `clientReady` false) is lost, and the files waited for the next file sent.
    @ObservationIgnored var sendHeldExternal: (@MainActor () -> Void)?
    /// The page's finish sound (`pane.finishSound`), with its own gap between sounds.
    @ObservationIgnored let finishSound = AgentPaneFinishSound()

    /// The tab this pane shows (the store's id), asked each time: what a pane keeps per view, not per
    /// chat, is kept by it (its transcript's place, ``AgentPaneScrollAnchors``; its Session Info, the
    /// page's `sessionInfoState.ts`), since one chat can be open in two tabs at once. Nil for a page
    /// that is no tab's (a prewarmed spare until a tab adopts it, the quick panel): those keep by chat.
    @ObservationIgnored public var tabKey: @MainActor () -> String? = { nil } { didSet { onTabKeyChange?() } }
    /// The view tells a page that already had its handshake (a spare a tab adopted) its tab.
    @ObservationIgnored var onTabKeyChange: (() -> Void)?
    /// Called when the page switches to or creates a session, so the App can keep it with the tab.
    @ObservationIgnored public var onSessionChange: ((String) -> Void)?
    @ObservationIgnored var onQuestionKeySessionChange: (() -> Void)?
    /// Called when acpmux reports the agent the pane's session runs (its `session/new` or
    /// `_acpmux/attach` reply; ``AcpmuxPaneSessions/harness(of:)``), so the App records the
    /// harness on the tab (cx-w4bbw). Only for the session the pane shows.
    @ObservationIgnored public var onSessionHarness: ((_ session: String) -> Void)?
    @ObservationIgnored public var onUnsentDraft: ((String) -> Void)? // a new chat's typed text, until it has a session
    @ObservationIgnored public var onCloudStartQueue: ((String) -> Void)? // what Return sent while a Cloud start was out
    @ObservationIgnored public var onNewChatLeftover: ((String) -> Void)? // what a new chat leaves when its tab opens another chat
    @ObservationIgnored public var onNewChatLeftoverTaken: ((String) -> Void)? // a New Tab page showed that text as its draft
    @ObservationIgnored public var machineLink: AgentPaneMachineLink? // the chat's machine dot (``AgentPanePageHost/currentEvents(_:)``)
    /// The questions this pane's Cloud starts wait on in their cards (`cloud.answerStart`).
    @ObservationIgnored public let cloudAsks = AgentPaneCloudAsks()
    /// Reports each settled scroll and returns the native display settings to the page.
    @ObservationIgnored public var onFramePacing: (([Double]) -> [String: Any])?
    /// Applies the page's adaptive rendering decision.
    @ObservationIgnored public var onRenderRate: ((Bool) -> Void)?
    /// Every `pane.painted` report, the first one too, after ``markPainted()``: a page that loaded again
    /// (a reload, a crash retry) reports its first frame here (``AgentPaneDocumentCover``).
    @ObservationIgnored var onPaintReport: (() -> Void)?
    /// The page's error boundary caught a render error (`pane.renderFailed`): the view covers the empty document.
    @ObservationIgnored var onRenderFailed: (() -> Void)?
    /// The new tab page this pane shows until it has a session (cleared then), nil for a plain chat.
    public private(set) var newTab: AgentPaneNewTab? {
        didSet {
            if newTab != nil { cloudOpenLeaseSpent = false }
            if (oldValue == nil) != (newTab == nil) { newTabViewLeft = false; onNewTabChange?() }
        }
    }
    @ObservationIgnored var onNewTabChange: (() -> Void)? // it became or left a New Tab page, or its New Tab view (the view's bar on top)
    @ObservationIgnored var newTabViewLeft = false { didSet { if oldValue != newTabViewLeft { onNewTabChange?() } } } // the page left its New Tab view with no chat yet (`newTab.viewShown`): a start draws the chat seconds before its session makes this pane a chat (``adoptSession(_:)``)
    /// Receives the current opening’s focused-field acknowledgement.
    @ObservationIgnored public var onNewTabInputReady: ((String) -> Void)?
    /// The new tab page chose a terminal or browser (`tab.open`).
    @ObservationIgnored public var onOpenTab: ((AgentPaneOpenTab) -> Void)?
    /// A redeemed Run attempt asks the App to open its enrolled worker's terminal (`run.attach`).
    @ObservationIgnored public var onRunAttach: (@MainActor (AgentPaneRunAttach) async throws -> Void)?
    /// What the user typed after `!` so far (`tab.typeAhead`).
    @ObservationIgnored public var onTypeAhead: ((String) -> Void)?
    /// The agent picked on the new tab screen, to remember (`newTab.remember`).
    @ObservationIgnored public var onRememberNewTab: ((AgentPaneRememberedPick) -> Void)?
    /// Cloud's last pick as the app keeps it (``NewTabChoiceMemory/cloudStartedProject``, the same defaults).
    @ObservationIgnored public var cloudPick: @MainActor () -> String? = { NewTabChoiceMemory().cloudStartedProject }
    /// Cloud's own agent pick as the app keeps it (``NewTabChoiceMemory/cloudAgent``, the same defaults).
    @ObservationIgnored public var cloudAgentPick: @MainActor () -> AgentPaneLastPicks.Pick? = { NewTabChoiceMemory().cloudAgent }
    /// The permission modes last picked for new chats (``AgentPaneLastPicks/newChatModes``), for a chat page's `newTab.cloudPick`.
    @ObservationIgnored public var newChatModes: @MainActor () -> [String: [String: String]]? = { NewTabChoiceMemory().newChatModes }
    /// The GitHub repositories added as projects (``AgentPaneLastPicks/addedRepos``), for a chat page's `newTab.cloudPick`.
    @ObservationIgnored public var addedRepos: @MainActor () -> [AgentPaneLastPicks.AddedRepo]? = { NewTabChoiceMemory().addedRepos }
    /// The new tab page's style switch picked a template.
    @ObservationIgnored public var onEditNewTab: ((AgentPaneNewTabEdit) -> Void)?
    /// The location bar picked an open tab or workspace (`tab.jump`).
    @ObservationIgnored public var onJump: ((AgentPaneJumpTarget, String) -> Void)?
    /// The new tab page asked to change a kind's shortcut.
    @ObservationIgnored public var onEditShortcut: ((AgentPaneTabKind) -> Void)?
    /// Runs an app action requested by an empty-state or new-tab control, with its string arguments.
    @ObservationIgnored public var onRunAction: ((String, [String: String]) -> AgentPaneActionRun)?
    /// `editors.list`: `{"default": {"id","name"} | null, "others": [{"id","name"}]}`, the installed editors.
    @ObservationIgnored public var onEditorsList: (@MainActor () -> [String: Any])?
    /// Resolves the explicit Browse… fallback in the project picker.
    @ObservationIgnored public var onBrowseProject: (() async -> String?)?
    /// A new chat's Sandboxed send (`sandbox.run`, hq#3367): the App runs one task on a throwaway
    /// Cloud VM behind Labs and answers the page's reply (the receipt, or a typed refusal). Nil: no
    /// sandboxes in this app. `incognito` is ``sendIsIncognito``'s answer as the send was issued.
    @ObservationIgnored public var onSandboxRun: (@MainActor (_ task: String, _ agent: String?, _ key: String, _ incognito: Bool) async -> [String: Any])?
    /// Whether this pane's tab is in an incognito window now, as the App knows it. Read when a
    /// Sandboxed send is issued, before its send line drains: the tab may close during that wait
    /// (#31109). Nil: taken as incognito.
    @ObservationIgnored public var sendIsIncognito: (@MainActor () -> Bool)?
    /// A Cloud chat's hand-off turn (`cloud.handoffTurn`, ``AgentPaneHandoffPrompt``): the App opens
    /// it and answers `{turn}` or a refusal. Nil: no hand-offs in this app.
    /// Another machine picked for this pane's Cloud chat whose first send has not run
    /// (``AgentPaneCloudRepick``): the App moves the chat there and sends its first prompt again.
    @ObservationIgnored public var onCloudRepickChat: (@MainActor (AgentPaneCloudRepick) async -> [String: Any])?
    @ObservationIgnored public var onCloudHandoffTurn: (@MainActor (_ sessionId: String) async -> [String: Any])?
    /// "Fork first" on a risky step (``AgentPaneForkFirst``): the App forks the chat's Cloud machine with the
    /// person's token and answers `{fork, forkMs}` or a refusal. Nil: no Fork first in this app.
    @ObservationIgnored public var onCloudForkFirst: (@MainActor (AgentPaneForkFirst) async -> [String: Any])?
    /// The session a pane with no chat yet asked hand-off turns for (`cloud.handoffTurn`).
    @ObservationIgnored private var handoffSession: String?
    /// Shared web owns each compose's warm request; native only forwards it to Rust.
    @ObservationIgnored public var onCloudReservation: (@MainActor (AgentPaneCloudReservationRequest) async -> [String: Any])?
    /// Called when the person picks or chooses a local folder on a composer with an active Cloud
    /// reservation so the host can pre-warm that folder's projection cache and spare VM size.
    @ObservationIgnored public var onCloudFolderChanged: (@MainActor (_ folder: String) -> Void)?
    /// The local folder the person picked (`workspace.useFolder`) or chose (`workspace.chooseFolder`)
    /// on this pane, if any.
    public var composerFolder: String? { pickedFolder ?? chosenFolder }
    /// Whether this pane currently holds an unsent Cloud compose reservation.
    var hasActiveCloudReservation: Bool { cloudReservationComposeKey != nil && !cloudReservationSent }
    /// The one speculative Cloud lease this pane may own before its first chat. The page may
    /// retry the same compose key, but a second key must release the first one first.
    @ObservationIgnored private var cloudReservationComposeKey: String?
    /// The empty local chat that reservation was made for (``AgentPaneCloudReservationRequest/replacesChat``); nil: none.
    @ObservationIgnored private var cloudReservationReplaces: String?
    /// Reservations this pane stopped owning when its chat changed (``adoptSession(_:)``): no Send binds them,
    /// but the page's release of each still reaches Rust, so none waits out the platform's hold.
    @ObservationIgnored private var cloudReservationsLeft: Set<String> = []
    /// ``AgentPaneCloudLeaseOnOpenFlag``: a composer that opens on Cloud leases its machine with no gesture.
    @ObservationIgnored public var cloudLeaseOnOpen = AgentPaneCloudLeaseOnOpenFlag.current.enabled
    /// Whether the pane is in a window and not hidden (the view sets it): a pooled spare page, which nobody
    /// sees, never leases a machine at open.
    @ObservationIgnored public var paneShown: @MainActor () -> Bool = { false }
    /// This New Tab page took its one no-gesture lease (``takeCloudOpenLease(_:)``); a new page gets another.
    @ObservationIgnored private var cloudOpenLeaseSpent = false

    /// The one reserve a shown composer that opened on Cloud makes without a gesture: under the flag, once per
    /// New Tab page, never for a hidden page. The page releases it after RESERVATION_IDLE_RELEASE_MS with no
    /// intent, and the platform's hold bounds it if the page is gone. Every other reserve needs the pick's gesture.
    func takeCloudOpenLease(_ request: AgentPaneCloudReservationRequest) -> Bool {
        guard request.atOpen, cloudLeaseOnOpen, !cloudOpenLeaseSpent, paneShown() else { return false }
        cloudOpenLeaseSpent = true
        return true
    }

    /// A Send named the pane's reservation: it is that start's from here on, whether or not its answer arrives.
    @ObservationIgnored private var cloudReservationSent = false

    /// Whether a Cloud start may bind the pane's currently live reservation.
    func ownsCloudReservation(_ key: String) -> Bool { cloudReservationComposeKey == key }

    /// A Send names the pane's reservation `key`: a chat change after this never leaves it to a cold Send
    /// (``releaseLeftCloudReservation(_:)``), since a retry of a Send whose answer was lost must not make a second machine.
    func markCloudReservationSent(_ key: String) { if cloudReservationComposeKey == key { cloudReservationSent = true } }

    /// The start that named `key` began its chat on that machine: the reservation is spent, and no longer this pane's.
    func cloudReservationBound(_ key: String) {
        guard cloudReservationComposeKey == key else { return }
        cloudReservationComposeKey = nil
        cloudReservationReplaces = nil
    }

    /// A Send that names a reservation this pane left when its chat changed (the page sent before it reset its
    /// compose): that machine is released here, as the page no longer will (it handed the key off), and true:
    /// the Send goes without it. False: not such a reservation.
    func releaseLeftCloudReservation(_ key: String) async -> Bool {
        guard cloudReservationsLeft.remove(key) != nil else { return false }
        if let onCloudReservation,
           let release = AgentPaneCloudReservationRequest(method: "cloud.releaseReservation", params: ["composeKey": key]) {
            _ = await onCloudReservation(release)
        }
        return true
    }
    /// The reserve still out, and whether a Send went without it meanwhile (``dropCloudReservation()``).
    @ObservationIgnored private var cloudReserveOut: (key: String, dropped: Bool)?

    /// A Cloud Send went without the pane's reservation while its reserve is still out (the page stopped
    /// waiting for it, cloudComposeReservation.ts): this pane releases it as it answers, so no machine stays
    /// reserved when the tab has closed by then.
    func dropCloudReservation() {
        guard let out = cloudReserveOut, !out.dropped else { return }
        cloudReserveOut?.dropped = true
        AgentPaneCloudReservationRequest.log.notice("cloud reserve: the Send went without it (the page stopped waiting); it is released as it answers")
    }
    /// The person pressed Send with Cloud picked: the page reserved that Send's gesture, before its speculative lease settles and
    /// ``onCloudStartChat`` runs (up to `RESERVATION_SEND_WAIT_MS`). Its tab reads as a Cloud chat from now (cmux#51000).
    @ObservationIgnored public var onCloudSendGesture: (@MainActor () -> Void)?
    /// A new chat's first send with Cloud picked (``AgentPaneCloudStart``); nil: no Cloud chats here.
    @ObservationIgnored public var onCloudStartChat: (@MainActor (AgentPaneCloudStart) async -> [String: Any])?
    /// Signs into the app's Cloud account for inline first-send recovery; nil when Cloud is unavailable.
    @ObservationIgnored public var onCloudSignIn: (@MainActor () async -> Bool)?
    /// The Set up Cloud card's way in, then the wait for a connection serving the family (``CloudSetup/setUp(_:family:)``);
    /// The result binds the retry to its Cloud placement. Nil means the wait ended or Cloud is unavailable.
    @ObservationIgnored public var onCloudSetUp: (@MainActor (CloudSetup.Action, String, String?, String?) async -> Result<CloudSetup.SetupCompletion, CloudSetup.SetUpEnd>)?
    /// Per family a Cloud chat runs, readiness and the reason when disconnected (``CloudSetup/served()``); nil when Cloud is unavailable.
    @ObservationIgnored public var onCloudServed: (@MainActor (String?, String?) async -> CloudSetup.Readiness)?
    /// Opens Settings > Cloud > Cloud models for the picker's Connect (``CloudSetup/connect(family:)``); nil when Cloud is unavailable.
    @ObservationIgnored public var onCloudConnect: (@MainActor (String, String?, String?, String?) -> Void)?
    /// Proves the current tab's connection to its own Cloud machine before opening Models for recovery.
    @ObservationIgnored var ownsCloudConnectionMachine: (@MainActor (String) -> Bool)?
    @ObservationIgnored public var mayRecoverCloudConnection: (@MainActor (String) async -> String?)?
    /// Which families an unscoped Cloud start can run now, or nil when there was no read.
    @ObservationIgnored public var onCloudSetupState: (@MainActor () async -> [String: Bool]?)?

    /// Wires Cloud setup, scoped readiness, the unscoped picker read and the Settings action.
    public func useCloudSetup(_ setup: CloudSetup?) {
        guard let setup else {
            (onCloudSetUp, onCloudServed, onCloudConnect, onCloudSetupState) = (nil, nil, nil, nil)
            ownsCloudConnectionMachine = nil
            return
        }
        ownsCloudConnectionMachine = { setup.ownsMachine?($0) == true }
        onCloudSetUp = { await setup.setUpResult($0, family: $1, machine: $2, environment: $3) }
        onCloudServed = { await setup.served(machine: $0, environment: $1) }
        onCloudSetupState = { await setup.serving() }
        onCloudConnect = { setup.connect(family: $0, machine: $1, environment: $2, recoverySession: $3) }
    }
    /// Whether the app's Cloud account is signed in now (in another pane, window or Settings, say):
    /// a `cloud.signIn` then resumes without opening the browser. nil reads as not signed in.
    @ObservationIgnored public var onCloudSignedIn: (@MainActor () -> Bool)?
    /// Bumped by `cloud.signInCancel`: a `cloud.signIn` that began under an older value keeps no click.
    @ObservationIgnored var cloudSignInGeneration = 0
    /// The empty chat of this pane a `cloud.startChat` named as the one it replaces (``AgentPaneCloudStart/replacesChat``):
    /// its start's `cloud.signIn` and `cloud.setUp` are taken while this pane still shows that chat.
    @ObservationIgnored var cloudStartReplaces: String?
    /// The Cloud start this pane's page sent, from its run to its end, for a page built again meanwhile
    /// (``AgentPaneCloudStartResume``): nil when none runs or ended unseen.
    @ObservationIgnored public internal(set) var cloudStartResume: AgentPaneCloudStartResume?
    /// This pane's browser sign-in while a `cloud.signIn` waits on it; an expired `cloud.signInCancel` cancels it.
    @ObservationIgnored var cloudSignInBrowser: Task<Bool, Never>?
    /// This pane's Set up Cloud wait while a `cloud.setUp` waits on it; `cloud.signInCancel` cancels it.
    @ObservationIgnored var cloudSetUpWait: Task<Result<CloudSetup.SetupCompletion, CloudSetup.SetUpEnd>, Never>?
    /// The model picker's set up wait (`cloud.setUp` with no key), apart from the card's ``cloudSetUpWait``.
    @ObservationIgnored var pickerSetUpWait: Task<Result<CloudSetup.SetupCompletion, CloudSetup.SetUpEnd>, Never>?
    /// The click a `cloud.signIn` kept once it signed in, for the page's one send again of that start
    /// (``AgentPaneModel/takeCloudSignInGrant(_:)``); `cloud.signInCancel` drops it.
    @ObservationIgnored var cloudSignInGrant: (key: String, generation: Int, until: ContinuousClock.Instant, completion: CloudSetup.SetupCompletion)?
    /// Reads this Mac's local repository catalog through its cmux daemon frame connection.
    @ObservationIgnored public var onCloudRepositoryLocal: (@MainActor () async throws -> Data)?
    /// For a Cloud chat, forwards machine actions through its tab host even while the page's
    /// ACP transport is a local connection.
    /// This pane's Sandboxed send, kept across a page reload (``AgentPaneSandboxRuns``).
    @ObservationIgnored public let sandboxRuns = AgentPaneSandboxRuns()
    /// Agent session avatars (the app's ``ChiefAvatarUploads``, keyed per session): the avatar as a
    /// small data URL, Set Avatar… (an open panel, then the upload; the new data URL, nil when
    /// cancelled or refused, which the app says itself) and Remove Avatar.
    /// A custom harness's SF Symbol icon for the page (`harness.symbol`); the app may share one
    /// cache between panes.
    @ObservationIgnored public var harnessSymbols = HarnessSymbolImages()
    @ObservationIgnored public var onAgentAvatar: ((String) async -> String?)?
    @ObservationIgnored public var onSetAgentAvatar: ((String) async -> String?)?
    @ObservationIgnored public var onRemoveAgentAvatar: ((String) -> Void)?
    /// The agent session the floating mini stands for (nil: the Chief), and Show in Mini for one
    /// (nil: the Chief again): the chat menu's Show in Mini row. Unset, or for a chat the mini cannot
    /// reach (`miniUnreachable`: a Chief home's or another machine's tab), the page hides the row.
    @ObservationIgnored public var onMiniSubject: (() -> String?)?
    @ObservationIgnored public var onShowInMini: ((String?) -> Void)?
    @ObservationIgnored public var miniUnreachable = false
    /// `chief.face`: Chief `chief`'s name and avatar as the sidebar shows them (`name`, `src` or `text`).
    @ObservationIgnored public var onChiefFace: ((String) async -> [String: String])?
    /// Returns bounded project paths for the picker, optionally filtered by query.
    @ObservationIgnored public var onListProjects: ((String?) async -> [String])?
    /// The folders a chat on another machine can pick: that machine's (its workspace's folders
    /// there), never this Mac's (cx-k21v).
    @ObservationIgnored public var onListRemoteProjects: ((String?) async -> [String])?
    /// The new chat folder picker's GitHub section (`github.status`, `github.connect`, `github.repos.list`);
    /// nil: the picker shows none.
    @ObservationIgnored public var gitHub: AgentPaneGitHub?
    /// A chat on another machine (set by the host when it makes the page, and by a handshake that
    /// gives a remote connection; never cleared): the page's folder tools (project list, Browse,
    /// Choose Folder, Use Folder, the shell box) act there or are refused, never on this Mac (cx-k21v).
    @ObservationIgnored public var remoteChat = false
    @ObservationIgnored var repositoryClone = AgentPaneRepositoryClone()
    /// The origin the pane's page is served from, which its granted media URLs use (the page's CSP
    /// plays media only from its own origin): the pane's own host, or the shared page host's
    /// (``AgentPaneMediaGrants/pageOrigin``), set by the view that hosts the page there.
    @ObservationIgnored var mediaOrigin = AgentPaneSource.bundledOrigin
    /// Logs each missing-chat view the page reports (`chat.missing`).
    @ObservationIgnored let missingChatLog = AgentPaneMissingChatLog()
    @ObservationIgnored public var onOpenChat: ((String) -> Void)? // `chats.open`: the app's shared Open Chat path
    @ObservationIgnored public var onOpenChatInTerminal: ((String) -> Void)? // `chats.openInTerminal`: a row's right-click menu
    @ObservationIgnored public var onWatchChat: ((String) -> Void)? // `chats.watch`: View Only from a row's right-click menu
    @ObservationIgnored public var onChatsPage: ((AgentPaneChatsQuery) async -> AgentPaneChatsPage?)? // `chats.page` (cx-n0i9)
    /// The chat's own right-click menu on empty space: detached items the App renders from its placements.
    @ObservationIgnored public var chatMenuItems: (@MainActor () -> [NSMenuItem])?
    /// The right-click rows of another chat the transcript names (a link, a name, a sender: a
    /// `session` part), after Open on Right and Go to Chat: that chat's sidebar row menu, detached
    /// items the App renders from the catalog's placements. Leo, 2026-11-05: "right clicking on a
    /// deeplink/link to another session/name of another session/rendering of it shuold give thes options".
    @ObservationIgnored public var sessionMenuItems: (@MainActor (String) -> [NSMenuItem])?
    /// Search the Web on selected chat text: a browser tab with the omnibar's search engine.
    @ObservationIgnored public var onSearchWeb: (@MainActor (String) -> Void)?
    /// `(id, shown title)`: runs an action advertised by the host's omnibar, when its title is still the one the page's list has.
    @ObservationIgnored public var onAppAction: ((String, String) -> Void)?
    /// The chat header's tab actions and tab state (``AgentPaneHeaderHooks``).
    @ObservationIgnored public var header: AgentPaneHeaderHooks?
    /// The header's tools in the pane's tab row (``AgentPaneTabRow``).
    @ObservationIgnored public let tabRow = AgentPaneTabRow(defaults: .standard, firstLaunchWidth: AgentPaneTabRow.firstLaunchWidth)
    /// Page-owned Session Info content drawn by AppKit.
    @ObservationIgnored public let sessionInfo = AgentPaneSessionInfo()
    /// The page's bottom stack (a question, the tray, queued prompts, the composer) in its viewport,
    /// CSS pixels: the window's toasts rest above it (AgentPaneView+ToastAvoidance.swift). Nil while
    /// the page reports none.
    @ObservationIgnored public internal(set) var toastAvoidance: AgentPaneSessionInfoOverlay?
    /// Called when ``toastAvoidance`` changes: the view moves the window's toasts clear of it.
    @ObservationIgnored var onToastAvoidance: (() -> Void)?
    /// Shows the page's feedback as a native toast (`pane.toast`); the view shows it in its window. Nil:
    /// the page draws it itself.
    @ObservationIgnored var onToast: ((CmuxToast) -> Void)?
    /// The page's floating glass the App draws under the page.
    @ObservationIgnored public let hostGlass = AgentPaneHostGlass()
    /// Declarative native controls published by the page for the shared tab row.
    public private(set) var tabRowTools: [PaneTabRowTool] = []
    @ObservationIgnored public var onTabRowToolInvoked: ((String, String?) -> Void)?
    @ObservationIgnored public var onTabRowToolMenuRequested: ((String, String?) -> Void)?
    /// Pops the app's Customizations menu at a point of the page (AgentPaneView); false when there is none.
    @ObservationIgnored public var onCustomizationsMenuRequested: ((CGPoint) -> Bool)?
    /// Supplies host data for opening native New Tab omnibar menus (Extensions, Browser Profile, More).
    @ObservationIgnored public var onNewTabToolbarMenu: (() -> AgentPaneNewTabToolbarMenuContext?)?
    /// Maps a New Tab omnibar button's CSS rect into an AppKit anchor view (AgentPaneView).
    @ObservationIgnored var onNewTabToolbarMenuRect: ((AgentPaneNewTabToolbarButton, CGRect) -> Bool)?
    /// Gets the composer's dictation requests (the pane's mic).
    @ObservationIgnored public var onDictation: ((AgentPaneDictationCommand) -> Void)?
    /// Takes back a long recording the pane's dictation gave the page, for chat `session`
    /// (``AgentPaneDictation/takeRecording(_:session:)``); nil for any other path.
    @ObservationIgnored var onDictationRecording: ((_ path: String, _ session: String) -> AgentPaneIssuedRecording?)?
    /// Gives back a long recording of chat `session` whose upload failed, so the page may try again
    /// (``AgentPaneDictation/giveBackRecording(_:session:)``).
    @ObservationIgnored var onDictationRecordingUnsent: ((_ recording: AgentPaneIssuedRecording, _ session: String) -> Void)?
    /// The long recordings uploading now, and the ones whose chip's × stopped them.
    @ObservationIgnored var dictationUploads = AgentPaneDictationUploads()
    /// Opens a changed file the page names; false when it could not.
    @ObservationIgnored public var onOpenFile: (@MainActor (URL, AgentPaneFileTarget, Int?) async -> Bool)?
    /// Opens a file of a Cloud chat's machine (an absolute path there) in cmux's file pages, read through that machine's
    /// daemon with no symlink followed, or a folder there in the Files tree; never this Mac's of the same path. False
    /// when it could not, or when the path reaches through a symlink there.
    @ObservationIgnored public var onOpenMachineFile: (@MainActor (String) async -> Bool)?
    /// Opens a turn's local web page in a browser tab beside the agent;
    /// false when it could not.
    @ObservationIgnored public var onOpenPreview: (@MainActor (URL) -> Bool)?
    /// Opens an authenticated Cloud preview for this chat's machine.
    @ObservationIgnored public var onOpenCloudPreview: (@MainActor (Int) async throws -> Bool)?
    /// Claude's automatic sign-in page of a Cloud chat (``AgentPaneSignInPage/callbackPort(_:)``),
    /// in a Chromium tab whose localhost is the chat's machine: the open, or nil when no such tab
    /// can be made here (the card then opens the page that gives a code to paste). Asked before any
    /// gesture is spent.
    @ObservationIgnored public var onOpenSignInOnMachine: (@MainActor (URL) -> (@MainActor () -> Bool)?)?
    /// Start Agent's panel (``AgentPaneQuickHooks``): its page's `quick.*` requests.
    @ObservationIgnored public var quick: AgentPaneQuickHooks?
    /// This build's URL scheme, handed to the page with every handshake so
    /// the links it copies open in this build; nil leaves it out.
    @ObservationIgnored public var linkScheme: String?
    /// A `#turn-<turnId>` link's turn the page has not been handed yet; the
    /// next handshake carries it (`revealTurn`) and clears it.
    @ObservationIgnored public var pendingRevealTurn: String?
    /// The subagent this tab's page shows, with its chat (``AgentPaneShownSubagent``): every fresh page
    /// of the tab gets it (`subagentPane`), so a page built again while it shows (a crash, a reload)
    /// never comes back as the chat. ``pendingRevealTurn`` is one page's.
    @ObservationIgnored public var shownSubagent: AgentPaneShownSubagent?
    /// Whether this tab's next page opens on a subagent: the tab was opened on one (``pendingRevealTurn``),
    /// its last page showed one (``shownSubagent``), or the page it wakes from did (``pendingWake``).
    public var opensOnSubagent: Bool {
        AgentPaneShownSubagent(reveal: pendingRevealTurn, session: sessionId) != nil || shownSubagent?.subagent(of: sessionId) != nil
            || AgentPaneShownSubagent(subagent: pendingWake?.subagentPane, session: sessionId) != nil
    }
    /// What this chat's last page held when it let go (hibernation); the next handshake
    /// carries it (`wake`) and clears it.
    @ObservationIgnored public var pendingWake: AgentPaneWakeState?
    /// The last quit's state of this chat while the launch still reads it (``AgentPaneRelaunchWake/hand(_:to:)``):
    /// the page's first `ready` awaits it into ``pendingWake``.
    @ObservationIgnored public var wakeSource: (@MainActor () async -> AgentPaneWakeState?)?
    /// The state the page's last `ready` took, kept for a quit the page does not answer in time.
    @ObservationIgnored public internal(set) var handedWake: AgentPaneWakeState?
    /// Whether the page has asked for a handshake, so its bridge is up and
    /// a turn can be revealed through it directly.
    @ObservationIgnored public internal(set) var hasHandshake = false { didSet { if hasHandshake, !oldValue { onHandshake?() } } }; @ObservationIgnored var onHandshake: (() -> Void)? // a kept loading cover's wait (`armPaintGiveUp`)
    /// A tab took this New Tab page before its handshake (``AgentPaneView/adoptNewTab(_:)``): that can be unheard. Read with no page host only.
    @ObservationIgnored var newTabAdoptUnheard = false
    /// The New Tab context came from the spare pool's prepare (the tab a Cmd-T would make), not from a tab: the
    /// handshake (a reconnect too) never takes its folder, which is no tab's yet (SHORTCUT FRAMES F2 review).
    @ObservationIgnored public internal(set) var newTabPrepared = false
    /// The binary on the socket when the last handshake was refused with a daemon this app may
    /// replace: only then does `acpmux.restart` stop it, and only while that same binary holds
    /// the socket (``AgentPaneHandshakeReply/restartAcpmux(in:)``).
    @ObservationIgnored var acpmuxRestartOffered: AcpmuxSocketOwner?
    /// Runs a git read on the session host and returns its JSON result.
    /// Throws an ``AgentPaneGitFailure`` saying who failed; any other error
    /// reaches the page as `native.failed`.
    @ObservationIgnored public var onGit: (@MainActor (AgentPaneGitRequest) async throws -> Data)?
    /// Runs a commit or push on the session host in the given folder (the pane's session's,
    /// from the host) and returns its `MutationResult` as JSON; throws like ``onGit``.
    @ObservationIgnored public var onGitWrite: (@MainActor (AgentPaneGitWrite, String) async throws -> Data)?
    /// Whether the Changes view's git writes (cx-tcwj) may run here: only a chat on this Mac. Unset: never.
    @ObservationIgnored public var gitWritesHere: (@MainActor () -> Bool)?
    /// Whether a Cloud or SSH chat's git writes reach that chat's own machine (its daemon's link,
    /// never this Mac's): New Worktree makes the worktree there. Unset: never.
    @ObservationIgnored public var gitWritesOnChatMachine: (@MainActor () -> Bool)?
    /// Moves a file the turn created to the Trash (`turn.undo`); tests replace it.
    @ObservationIgnored public var trashFile: @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }

    /// Whether this pane's tab may turn into a terminal or browser tab (`tab.open`, `tab.typeAhead`): a local tab's, also one that adopted the spare (cx-ckt2z).
    @ObservationIgnored public package(set) var allowsTabConversion: Bool
    /// The host's acpmux socket for this pane (in the app the page never holds one).
    @ObservationIgnored public let transport: AgentPaneTransport
    @ObservationIgnored public let shell = AgentPaneShell() // shell mode: shell.run, shell.read, shell.stop
    /// The App's side of reply chips, images and the preview card's browsers.
    @ObservationIgnored public let replyLinks = AgentPaneReplyLinks()
    /// The last handshake's connection, until the page opens it: used once, so the LocalApp token is never kept beyond one handshake.
    @ObservationIgnored var pendingConnection: AcpmuxConnection?
    /// The folders of this pane's workspace the App knows (its local tabs' folders). With the
    /// handshake's cwd and the new tab page's folders they are the roots every `cwd` or `path`
    /// the page sends must be under (``AcpmuxPathPolicy``).
    @ObservationIgnored public var workspaceRoots: (@MainActor () -> [String])?
    /// The workspace's agent-home folder (AGENT-CWD-FOR-FOLDERLESS-WORKSPACE): a root once it
    /// exists, and where a new chat starts when the workspace has no folder (no other root).
    @ObservationIgnored public var workspaceAgentHome: (@MainActor () -> AgentHomeFill?)?
    /// Where this pane's new chat starts: the store's answer and its rules (cx-9aps).
    @ObservationIgnored public let startFolders = AgentPaneStartFolders()
    /// Makes and keeps the JSON text of the New Tab context's shared part (``AgentPaneNewTabText``): the app gives
    /// each page's model its one, so the pages share the text.
    @ObservationIgnored public var newTabText = AgentPaneNewTabText() { didSet { newTabSharedGeneration = nil } }
    /// The generation of the shared text that this page's document has; nil for none (a new document).
    @ObservationIgnored var newTabSharedGeneration: Int?
    /// Shows the native folder sheet for "Choose Folder…" and saves the pick as the workspace's
    /// agent folder; a refusal carries its localized text (an older background service, a save
    /// that failed).
    @ObservationIgnored public var onChooseFolder: (@MainActor () async -> AgentPaneFolderChoice)?
    /// Choose Folder… for a chat whose folder is missing: the native folder sheet on this pane,
    /// then acpmux's `chat_open` with the pick (cx-nn3e.1).
    @ObservationIgnored public var onChooseChatFolder: (@MainActor (_ chat: String) async -> AgentPaneChatFolderResult)?
    /// Share with Me: grants the signed-in person chats on this remote chat's Cloud machine.
    @ObservationIgnored public var onShareMachineWithMe: (@MainActor () async -> AgentPaneMachineShare)?
    /// The Share dialog's ops on this pane's chat; the app answers for the tab it shows (``AgentPaneShareOp``).
    @ObservationIgnored public var onShareOp: (@MainActor (AgentPaneShareOp, _ session: String?) async -> AgentPaneShareReply?)?
    /// A native notice's button (`pane.noticeAction`): the pane runs the action of the notice `id`;
    /// false when it shows no such notice with an enabled button.
    @ObservationIgnored var onPaneNoticeAction: (@MainActor (_ id: String) -> Bool)?
    /// The folder this pane's user chose with "Choose Folder…": new chats start there until the
    /// workspace's own field (``workspaceRoots``) carries it.
    @ObservationIgnored public internal(set) var chosenFolder: String?
    @ObservationIgnored internal(set) var handshakeCwd: String?
    /// The project the person picked on the New Tab page (`workspace.useFolder`) before the first
    /// send: where a terminal from this pane starts until the chat's session names its own.
    @ObservationIgnored internal(set) var pickedFolder: String?
    /// Counts `workspace.useFolder` picks and folder choices, so a pick that finishes after a
    /// later one never replaces it (``notePicked(_:_:)``).
    @ObservationIgnored var pickSequence = 0

    /// Saves the inspector's exported log or a side panel document where the user picks; true
    /// when saved, false when the user cancelled. Nil leaves the page to copy the text instead.
    @ObservationIgnored public var onSaveFile: (@MainActor (AgentPaneSave) async throws -> Bool)?
    /// Add Files to Project's open panel: the files the user picked, none when they cancelled.
    @ObservationIgnored public var onChooseFiles: (@MainActor () async -> [URL])?
    /// Attach files or folders' open panel: what the user picked, none when they cancelled.
    @ObservationIgnored public var onChooseAttachments: (@MainActor () async -> [URL])?
    /// Whether this chat's folder is on this Mac and the chat was not moved to Cloud: files the
    /// person drops or pastes then go as their own paths (``AgentPaneDroppedPaths``). Nil: never.
    @ObservationIgnored public var onLocalPaths: (@MainActor () -> Bool)?
    /// The file URLs of the person's last native drop or paste on the page.
    @ObservationIgnored var droppedPaths = AgentPaneDroppedPaths()
    /// Where a dropped screenshot or recording preview is kept (``retainedDropURLs``); tests point it elsewhere.
    @ObservationIgnored var chatUploadFolders = ChatUploadFolders.standard
    /// The icons of the apps this pane said attachments came from (`attachment.sourceIcon`).
    @ObservationIgnored let sourceIcons = AttachmentSourceIcons()
    /// The mic's hand-off to the dictation app `agentPane.dictationSource` names.
    @ObservationIgnored var dictationHandoff = AgentPaneDictationHandoff()
    @ObservationIgnored public internal(set) var composer = AgentPaneComposerSetting.fallback
    /// The native Debug Settings baseline for the sidebar's latest-reply preview. A user's
    /// `layout.sidebarPreviewVariant` can temporarily override it in the page.
    @ObservationIgnored public internal(set) var sidebarPreviewVariant = AgentPaneSidebarPreviewVariant.card
    /// Diff Colors (`diff.colors`) as the page last got it: "theme", "muted" or "standard".
    @ObservationIgnored public internal(set) var diffColors = "theme"
    /// The Experiments switches as the page last got them (AgentPaneView+Experiments.swift).
    @ObservationIgnored public internal(set) var experiments: [String: Bool] = [:]
    @ObservationIgnored public var onComposerSetting: (@MainActor ([String], Bool) async throws -> Void)?
    /// The chat's look as the page last got it, and where its popover writes (AgentPaneView+Display.swift).
    @ObservationIgnored public internal(set) var display = AgentPaneDisplaySetting.fallback
    /// The app's feature tip records (`tips.state`); a test gives its own defaults.
    @ObservationIgnored public var featureTipRecords = AgentPaneFeatureTipRecords()
    @ObservationIgnored public var onDisplaySetting: (@MainActor ([String], JSONValue?) async throws -> Void)?
    /// The chat's tool cards (``AgentPaneToolCard``), and the App's answer to a click on one: the card's id, the button's
    /// and what the person typed in the card's field, if the button sends it.
    @ObservationIgnored public internal(set) var toolCards: [AgentPaneToolCard] = []
    @ObservationIgnored public var onToolCard: (@MainActor (_ card: String, _ action: String, _ value: AgentPaneToolCard.Entered?) -> Void)?
    /// The chat's live preview card (``AgentPaneComputerUsePreview``), and the App's answer to a click on it (its session).
    @ObservationIgnored public internal(set) var computerUsePreview: AgentPaneComputerUsePreview?
    @ObservationIgnored public var onComputerUsePreview: (@MainActor (_ session: String, _ action: AgentPaneComputerUsePreview.Action) -> Void)?
    /// Computer Use's state for this pane's page (``AgentPaneComputerUse``, the App's one); nil (tests): none.
    @ObservationIgnored var computerUse: AgentPaneComputerUse?
    /// The App's upload for this chat (a chat moved to a Cloud machine), nil when it takes none (``AgentPaneUpload``).
    @ObservationIgnored public var onUpload: (@MainActor () -> AgentPaneUploader?)?
    @ObservationIgnored public var onUploadStage: (@MainActor () -> AgentPaneUploadStager?)?
    /// Runs the Cloud machine + latest transcript fork and opens its sibling without selecting this chat.
    /// The session is the one this pane showed when the click arrived, so a pane that switched
    /// sessions meanwhile never forks the newly selected chat.
    @ObservationIgnored public var onTryAnotherApproach: (@MainActor (_ throughSeq: Int, _ session: String) async throws -> [String: Any])?
    /// Runs a Cloud chat's turn checkpoint or rewind for the session this pane showed when the call
    /// arrived; nil unless the app offers it (signed in, a Cloud chat, `cloud.turnCheckpoints` on).
    @ObservationIgnored public var onCloudTurnRewind: (@MainActor (_ request: AgentPaneCloudTurnRewind, _ session: String) async throws -> [String: Any])?
    /// Sources > Add Folder: the person picks a Mac folder, its read-only copy goes to the chat's Cloud
    /// machine and joins the chat's folders; answers `{applied, path, from}` (`applied` "cancelled"
    /// when no folder was picked). Nil unless the app offers it (a Cloud chat, `cloud.addFolderLive` on).
    @ObservationIgnored public var onCloudFolderAdd: (@MainActor (_ session: String) async throws -> [String: Any])?
    public static let cloudFolderAddMethod = "cloud.folder.add"
    /// The application-owned marked-tab list shared by this page and the palette.
    @ObservationIgnored public let attentionTabs: AgentPaneAttentionTabs?

    /// The page's host; a Cloud start in place re-homes it onto the Cloud machine's (``rehome(onto:seed:)``).
    @ObservationIgnored private(set) var host: any AgentPaneHostProviding
    /// Writes the page's `pane.copyText` text and says whether it took: the person's clipboard in the app
    /// (``writeGeneralClipboard(_:)``), a recorder in a test, which must never replace the clipboard of whoever
    /// runs it and runs where a session has no pasteboard server (the fleet's: every write failed there).
    @ObservationIgnored let writeClipboard: @MainActor (String) -> Bool

    /// `newTab.cloudPick`'s answer: Cloud's last folder (`cloudStarted`) and its own agent pick (`cloudAgent`:
    /// harness, model, effort), each when there is one.
    nonisolated static func cloudPickReply(folder: String?, agent: AgentPaneLastPicks.Pick?, modes: [String: [String: String]]? = nil,
                                           addedRepos: [AgentPaneLastPicks.AddedRepo]? = nil) -> [String: Any] {
        var reply: [String: Any] = [:]
        if let folder { reply["cloudStarted"] = folder }
        if let modes, !modes.isEmpty { reply["newChatModes"] = modes }
        if let addedRepos, !addedRepos.isEmpty {
            reply["addedRepos"] = addedRepos.map { ["fullName": $0.fullName, "private": $0.isPrivate, "at": $0.at] as [String: Any] }
        }
        if let agent {
            var pick: [String: Any] = ["harness": agent.harness]
            if agent.model != AgentPaneLastPicks.defaultModel { pick["model"] = agent.model }
            if let effort = agent.effort { pick["effort"] = effort }
            reply["cloudAgent"] = pick
        }
        return reply
    }

    /// The app's clipboard write: replaces the general pasteboard's contents with `text`.
    public static func writeGeneralClipboard(_ text: String) -> Bool {
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }
    /// The page's host is another machine's (cx-k21v): it never becomes this Mac's prewarmed spare.
    @ObservationIgnored public var neverPooled = false
    /// Its page was closed (``AgentPaneView/close()``): it is no longer a live page (``AgentPageLiveness``).
    @ObservationIgnored public internal(set) var pageClosed = false
    /// When this tab's page got each step of opening (``AgentPageStamps``), reported by `agent.chat.perf` as `page_stamps`.
    public var pageStamps = AgentPageStamps()
    /// What a new chat inherits from the tab it was opened from.
    @ObservationIgnored private(set) var seed: AgentPaneSeedSource?; @ObservationIgnored var seedAdoptionPaint = AgentPaneSeedAdoptionPaint() // a new chat adopted this spare (AgentPaneSeedAdopter): the New Tab screen's late paint report is no chat's

    public init(
        host: any AgentPaneHostProviding,
        attentionTabs: AgentPaneAttentionTabs? = nil,
        sessionId: String? = nil,
        seed: AgentPaneSeedSource? = nil,
        newTab: AgentPaneNewTab? = nil,
        allowsTabConversion: Bool = false,
        transport: AgentPaneTransport = AgentPaneTransport(),
        writeClipboard: @escaping @MainActor (String) -> Bool = AgentPaneModel.writeGeneralClipboard
    ) {
        self.allowsTabConversion = allowsTabConversion
        self.writeClipboard = writeClipboard
        self.host = host
        self.attentionTabs = attentionTabs
        self.transport = transport
        (self.sessionId, self.seed) = (sessionId, seed)
        self.newTab = sessionId == nil ? newTab : nil
        sandboxRuns.restore(seed?.sandboxResult)
        transport.roots = { [weak self] in self?.roots() ?? [] }
        transport.gestureRoots = { [weak self] in self?.gestureRoots() ?? [] }
        transport.primaryRoot = { [weak self] in self?.primaryRoot() }
        transport.inheritedFolders = { [weak self] in self?.inheritedFolders() ?? [] }
        transport.agentHome = { [weak self] in self?.startFolders.answer?.agentHomeFill ?? self?.workspaceAgentHome?() }
        if let sessionId { transport.sessions.add(sessionId) }
        transport.requestModeConfirmation = { [weak self] asked, answer in
            guard let onConfirmMode = self?.onConfirmMode else { return answer(false) }
            onConfirmMode(asked, answer)
        }
        transport.requestHarnessEnable = { [weak self] prompt, answer in
            guard let onConfirmHarness = self?.onConfirmHarness else { return answer(false) }
            onConfirmHarness(prompt, answer)
        }
        transport.sessions.onHarness { [weak self] session, _ in
            // task-owner: one hop to the main actor per reply that names a session's harness
            Task { @MainActor in
                guard let self, session == self.sessionId else { return }
                self.onSessionHarness?(session)
            }
        }
    }

    /// The app's one Read aloud voice (``AgentPaneReadAloud``); nil refuses the page's speaker.
    @ObservationIgnored public var readAloud: AgentPaneReadAloud?
    /// Session Info's Remote Control switch (``AgentPaneRemoteControl``, the iPhone host's); nil: no row.
    @ObservationIgnored public var remoteControl: AgentPaneRemoteControl?
    /// The app's Cloud machines for `cloudMachine.*` (``AgentPaneCloudMachines``); nil refuses every method.
    @ObservationIgnored public var cloudMachines: AgentPaneCloudMachines? { didSet { cloudMachines?.follow(self) } }
    /// Runs when the account's active team changes (``AgentPaneCloudMachines/publishTeamChange()``): the view tells its page.
    @ObservationIgnored var onCloudTeamChange: (() -> Void)?
    @ObservationIgnored public var onCloudEnvironment: (@MainActor (AgentPaneCloudEnvironmentRequest) async -> [String: Any])?
    /// `cloud.snapshot.list` for the composer's Cloud options (``AgentPaneCloudSnapshotRequest``); nil refuses it.
    @ObservationIgnored public var onCloudSnapshotList: (@MainActor (AgentPaneCloudSnapshotRequest) async -> [String: Any])?
    @ObservationIgnored public var onCloudSpareWarm: (@MainActor (AgentPaneCloudSpareWarmRequest) -> Void)?
    @ObservationIgnored public var onIMessage: (@MainActor (AgentPaneIMessageAction) async -> [String: Any])?
    /// Asks the user to confirm a config option that is not free (the view's native sheet).
    @ObservationIgnored public var onConfirmMode: (@MainActor (_ asked: AgentPaneModeConfirmation, _ answer: @escaping @MainActor (Bool) -> Void) -> Void)?
    /// Asks the person the shared-data consent in the view's native dialog and answers the page's reply
    /// (``AgentPaneInferenceConsent/reply(agreed:)``); nil: the page draws its own sheet.
    @ObservationIgnored public var onInferenceConsent: (@MainActor (_ ask: AgentPaneInferenceConsent) async -> [String: Any])?
    /// Asks the person about a Cloud plan limit in the view's native dialog and answers the page's reply
    /// (``AgentPaneCloudLimitAsk/reply(_:)``); nil: the page draws its own sheet.
    @ObservationIgnored public var onCloudLimitAsk: (@MainActor (_ ask: AgentPaneCloudLimitAsk) async -> [String: Any])?
    /// Asks the user to enable a folder harness profile (the view's native Enable harness sheet).
    @ObservationIgnored public var onConfirmHarness: (@MainActor (_ prompt: AgentPaneHarnessEnablePrompt, _ answer: @escaping @MainActor (Bool) -> Void) -> Void)?

    /// Cmd-T adopted this prewarmed new tab page: `page` is the context of the tab it became (plans/cmux-next/new-tab.md section 2.2). A page that already became a chat keeps its chat.
    /// User input reached the page (the host marks it first: ``hostTouch``), or it ran any op beyond boot (the handshake, frame pacing, render
    /// rate, capabilities). A touched page is never recycled into the prewarm pool (coordinator: strictly untouched).
    public var userTouched: Bool { pageTouched || hostTouch.marked }
    private var pageTouched = false
    public let hostTouch = AgentPaneHostTouch()
    /// The request that first touched the page, its case name only (diagnostics).
    public private(set) var touchedBy: String?

    /// The page is tab's New Tab page from here, with `page` as its whole context. Only chat-less views
    /// are handed one (the spare pool's, an untouched New Tab tab's: ``AgentPaneView/isUntouchedNewTab``), so
    /// there is no chat here to refuse it for (ask-acaf57cddd: "a new tab shouldn't be reading agent-chat state").
    public func adoptNewTab(_ page: AgentPaneNewTab) {
        newTab = page
    }

    /// The New Tab page's context as the page gets it: the host's page and the start folder, nothing
    /// from any agent chat (no window leftover, no chat's draft; ask-acaf57cddd).
    public var newTabForPage: AgentPaneNewTab? {
        guard var page = newTab else { return nil }
        page.start = startFolders.local(of: self)
        return page
    }

    /// A tab bound to session `session` (an existing chat it opens) adopted this prewarmed, connected
    /// New Tab page: the model is that tab's from here, as if its handshake had named the session
    /// (``AgentPaneView/adoptSession(_:revealTurn:)``). Its first paint is ahead again: the pane
    /// keeps its cover until the page draws the chat. False, changing nothing, for a page that is
    /// not an untouched, connected New Tab page. `session` nil: a new chat adopted it with `seed` (``AgentPaneSeedAdopter``).
    @discardableResult
    public func adoptSpareSession(_ session: String?, seed: AgentPaneSeedSource? = nil) -> Bool {
        guard sessionId == nil, newTab != nil, hasHandshake, !userTouched, !remoteChat, !neverPooled else { return false }
        (sessionId, self.seed, seedAdoptionPaint.phase) = (session, seed ?? self.seed, session == nil ? .pending : .none)
        if let session { transport.sessions.add(session) }
        newTab = nil
        // The spare's start folder was no tab's; the chat's folder comes with its session.
        handshakeCwd = nil
        (hasPainted, paintedFromKeptTail, paintedSettled, pageReportedPaint) = (false, false, false, false); bootPaint.reset()
        // The chat's open starts here: the page's own load and connection ran before any tab asked.
        openWaits = AgentPaneOpenWaits()
        return true
    }

    /// A new workspace's first tab (its view made before the store's reply
    /// named it a new tab page): a chat that has no session yet becomes the
    /// page. A chat with a session keeps it.
    public func becomeNewTab(_ page: AgentPaneNewTab) {
        guard sessionId == nil else { return }
        newTab = page
    }
    /// The reply for one page request.
    public func respond(to request: AgentPaneRequest, userGesture: Bool = false) async -> [String: Any] {
        switch request {
        // Boot traffic, and a request the host refused (it changed nothing), leave it untouched.
        case .ready, .reconnect, .uiPointerReport, .framePacing, .renderRate, .checkpointAvailability, .commandAvailability, .composerFilled, .newTabViewShown, .painted, .renderFailed, .launchSettle, .inputEchoed, .clientReady, .newTabInputReady, .newTabContext, .newTabCloudPick, .newTabWarm, .unsupported,
             .transportOpen, .transportSend, .transportClose, .transportAck, .transportGesture, .transportGestureRelease, .chatsPage, .quickFloatingState, .quickContext,
             .tabRowTools, .tabRowToolsSet, .tabRowToolsOpenMenu, .sessionInfo, .sessionInfoOverlays, .sessionInfoPinch, .hostGlass, .toastAvoidance, .toast, .projectIcon, .completeFolder, .agentAvatar, .miniSubject, .chiefFace, .harnessSymbol, .attachmentSourceIcon, .environment(.list), .cloudMachine(.list), .cloudMachine(.freshList), .cloudMachine(.recoveryList), .cloudMachine(.prewarm),
             .sandboxState, .subagentShown, .dictationSources: break
        // The composer reports whether its harness takes audio on every mount (dictation.ts), and the
        // header, project notice, git folder badge and New Tab project list read their state on mount: boot traffic too (HQ#5914).
        case .dictation(.recordAudio), .tabState, .projectInstructions, .listProjects, .gitHub(.status), .gitHub(.repos), .git(.status), .githubRepository: break
        // Every page reads its tip records on mount (featureTipsModel.ts); counted as a touch, it
        // kept every subagent, side chat and sender open off the prewarmed page ("touched by
        // featureTips"), each one making a cold page instead.
        case .featureTips(.read): break
        // A claim is the page's own question (may this install see the tip now), sent with no input of the
        // person, and the X of a tip keeps one record. Both change the app's records
        // (``AgentPaneFeatureTipRecords``) and nothing a page keeps past its next adoption (cloudChatHintModel.ts
        // reads the records again then). Counted as touches, they kept every closed New Tab page of a default
        // profile out of the spare pool, one cold page per Cmd-W. `used` still touches: the person used the
        // tip's control in this page (picked Cloud there), and the page holds that pick.
        case .featureTips(.claim), .featureTips(.keep(id: _, state: "closed")): break
        case .reply(let reply) where reply.isPassive: break
        case .cloudReservation: break
        case .cloudEnvironment(let request) where request.action != "update": break
        case .cloudSnapshotList, .cloudSpareWarm: break
        case .cloudFolderEnv: break
        case .imessage(let action) where action.isPassive: break
        default:
            let name = String(String(describing: request).prefix { $0 != "(" })
            if touchedBy?.split(separator: ",").contains(Substring(name)) != true, (touchedBy?.count ?? 0) < 200 {
                touchedBy = touchedBy.map { $0 + "," + name } ?? name
            }
            pageTouched = true
        }
        switch request {
        case .uiPointerReport: return AgentPaneReply.success()
        case .ready, .reconnect:
            return await AgentPaneHandshakeReply.reply(to: request, in: self)
        case .addAccount(let account): return await account.reply(in: self)
        case .restartAcpmux: return await AgentPaneHandshakeReply.restartAcpmux(in: self)
        case .persistSession(let id): adoptSession(id); return AgentPaneReply.success()
        case .missingChat(let session, let reason):
            missingChatLog.record(session: session, reason: reason, tabSession: sessionId, remote: remoteChat)
            return AgentPaneReply.success()
        case .unsentDraft(let text): if sessionId == nil { onUnsentDraft?(text) }; return AgentPaneReply.success()
        case .cloudStartQueue(let text): if sessionId == nil { onCloudStartQueue?(text) }; return AgentPaneReply.success()
        case .newChatLeftover(let text): if sessionId == nil { onNewChatLeftover?(text) }; return AgentPaneReply.success()
        case .newChatLeftoverTaken(let text): onNewChatLeftoverTaken?(text); return AgentPaneReply.success()
        case .checkpointAvailability(let available):
            setCheckpointAvailable(available)
            return AgentPaneReply.success()
        case .composerFilled(let filled): composerFilled = filled; return AgentPaneReply.success()
        case .newTabViewShown(let shown): newTabViewLeft = newTab != nil && !shown; return AgentPaneReply.success()
        case .commandAvailability(let commands):
            pageCommands = Set(commands)
            return AgentPaneReply.success()
        case .clientReady(let ready):
            clientReady = ready
            if ready { openWaits.ran(.connected) }
            if ready, droppedPaths.holdsExternal { sendHeldExternal?() }
            return AgentPaneReply.success()
        case .framePacing(let intervals):
            return AgentPaneReply.success(onFramePacing?(intervals) ?? [:])
        case .renderRate(let full):
            onRenderRate?(full)
            return AgentPaneReply.success()
        case .launchSettle(let settledAt, let maxMovePx, let element, let shifts):
            // A New Tab page has no chat to settle; its report (none is sent) would not be the launch's.
            if newTab == nil {
                AgentPaneLaunchTimings.shared.layoutSettle(at: settledAt, maxMovePx: maxMovePx, element: element, shifts: shifts)
            }
            return AgentPaneReply.success()
        case .renderFailed:
            onRenderFailed?()
            return AgentPaneReply.success()
        case .inputEchoed(let echoedAt):
            // A New Tab page's composer is not the launch's front chat.
            if newTab == nil { AgentPaneLaunchTimings.shared.inputEchoed(at: echoedAt) }
            return AgentPaneReply.success()
        case .painted(let fromKeptTail, let settled, let copy, let live, let newTabDrawn, let boot):
            if newTab != nil ? newTabDrawn == false : seedAdoptionPaint.ignores(newTabDrawn: newTabDrawn) { return AgentPaneReply.success() }
            if boot { if let newTab, newTab.parked != true { AgentPaneLaunchTimings.shared.mark("agent_pane.newtab_boot_painted"); bootPaint.mark() }; return AgentPaneReply.success() }
            AgentPaneLaunchTimings.shared.mark(newTab != nil ? "agent_pane.newtab_painted" : "agent_pane.painted")
            if newTab == nil { pageStamps.mark("first_frame") }
            if settled, newTab == nil { AgentPaneLaunchTimings.shared.mark("agent_pane.painted_settled") }
            // The page's own app drew the chat (not the inert saved copy): what the relaunch bench times as
            // the chat drawn live (scripts/ci/relaunch_restore_check.py `page_painted_ms`, goal restart-to-chat).
            if !copy, newTab == nil { AgentPaneLaunchTimings.shared.mark("agent_pane.page_painted") }
            // The first report only, and before `markPainted`: the pane's loading state leaves on
            // that call, and what that frame drew is what decides whether the page fades in
            // (``AgentPaneView/pageFades``). A later report describes a frame nothing is waiting on.
            if !hasPainted {
                paintedFromKeptTail = fromKeptTail
                paintedSettled = settled
                pageReportedPaint = true
            }
            markPainted()
            onPaintReport?()
            let reloadWaiters = reloadPaintWaiters
            for waiter in reloadWaiters { waiter(fromKeptTail || settled) }
            // The chat on screen is the live one: acpmux's settled view, or the page's attach to the chat
            // answered (`live`, a chat's first open, which has no settled view yet). A remote chat's
            // `agent.chat.live_paint`, once per chat.
            if settled || live, let events = machineLink?.events { livePaintedSession = events.livePainted(session: sessionId, last: livePaintedSession) }
            return AgentPaneReply.success()
        case .openTab(let request): return request.open(in: self)
        case .runAttach(let request): return await request.attach(in: self)
        case .invalidRunAttach: return AgentPaneRunAttach.invalidReply
        case .typeAhead(let text): return AgentPaneOpenTab.typeAhead(text, in: self)
        case .touched: return AgentPaneReply.success()
        // A chat on another machine runs its commands there, never on this Mac (cx-k21v).
        case .shellRun, .shellRead, .shellStop:
            return await respondToShell(request)
        // Tab completes against this Mac's shell and files: never for a chat on another machine.
        case .shellComplete(let line, let cwd):
            if chatIsElsewhere { return Self.unsupported("shell") }
            return await respondToShellComplete(line: line, cwd: cwd)
        case .newTabContext:
            // Only a page with no chat yet is a New Tab page, and marks so; the handshake still sends the same context.
            if sessionId == nil { AgentPaneLaunchTimings.shared.mark("agent_pane.newtab_context") }
            // The page asked: it gets the shared text too, whatever its document's mark says (a document that lost it).
            guard sessionId == nil, let newTab = newTabForPage, let object = newTabReply(newTab, always: true) else { return AgentPaneReply.success() }
            return AgentPaneReply.success(["newTab": object])
        // Cloud's last pick names a folder of this Mac or a repository: a chat on another machine gets none.
        case .newTabCloudPick: return AgentPaneReply.success(remoteChat ? [:] : Self.cloudPickReply(folder: cloudPick(), agent: cloudAgentPick(), modes: newChatModes(), addedRepos: addedRepos()))
        // Another machine's chats are not this Mac's: only a local page's list warms the next page.
        case .newTabWarm(let warm): if !remoteChat { AgentPaneNewTab.warmed = warm }; return AgentPaneReply.success()
        case .newTabInputReady(let token): guard newTab?.inputToken == token else { return Self.unsupported("newTab.inputReady") }; onNewTabInputReady?(token); return AgentPaneReply.success()
        case .rememberNewTab(let pick): guard let onRememberNewTab else { return Self.unsupported("newTab.remember") }; onRememberNewTab(pick); return AgentPaneReply.success()
        case .editNewTab(let edit): guard let onEditNewTab else { return Self.unsupported(edit.method) }; onEditNewTab(edit); return AgentPaneReply.success()
        case .nowPlaying(let command): return AgentPaneNowPlaying.shared.perform(command) ? AgentPaneReply.success() : Self.unsupported("nowPlaying.command")
        case .finishSound(let kind): finishSound.play(kind); return AgentPaneReply.success()
        case .readAloud(let command):
            guard let readAloud else { return Self.unsupported("readAloud") }
            if case .speak(let id, let text, let language) = command { readAloud.speak(text, id: id, language: language, owner: self) } else { readAloud.stop() }
            return AgentPaneReply.success()
        case .attentionOpen where !transport.gestures.consume(): return Self.transportFailure(.gestureRequired)
        case .attentionOpen(let tab): return attentionTabs?.open(tab) == true ? AgentPaneReply.success() : Self.unsupported("chat.attention.open")
        case .runAction(let id, let session, let environment, let handoff, let app, let repo, let returnTo, let org, let mode, let queued, let hasDraft, let sessions, let priority, let section):
            return runAction(id, session: session, environment: environment, handoff: handoff, app: app, repo: repo, returnTo: returnTo, org: org,
                             mode: mode, queued: queued, hasDraft: hasDraft, sessions: sessions, priority: priority, section: section)
        case .editorsList: return onEditorsList.map { AgentPaneReply.success($0()) } ?? Self.unsupported("editors.list")
        case .jump(let target, let id): guard newTab != nil, let onJump else { return Self.unsupported("tab.jump") }; onJump(target, id); return AgentPaneReply.success()
        case .chooseFolder where remoteChat: return Self.unsupported("workspace.chooseFolder")
        case .chooseFolder: return await chooseFolder()
        case .chooseChatFolder: return await chooseChatFolder()
        case .shareMachineWithMe: return await shareMachineWithMe(userGesture: userGesture)
        case .shareOp(let op, let session): return await shareOp(op, session: session, userGesture: userGesture)
        // The panel picks this Mac's files: never for a chat on another machine (cx-k21v).
        case .chooseAttachments where remoteChat: return Self.unsupported("chat.attach.choose")
        case .chooseAttachments: return await chooseAttachments()
        // Nor the paths of files dropped or pasted from this Mac. Before its handshake a page
        // reached over a remote route still reads `remoteChat == false`, so refuse it too.
        case .attachDropped where remoteChat || !hasHandshake: return Self.unsupported("chat.attach.dropped")
        case .attachDropped(let kind, let names, let gestureAt): return await attachDropped(kind, names: names, gestureAt: gestureAt)
        // A chat on another machine, or a page before its handshake, gets the pasteboard's claim
        // only, never this Mac's file metadata (`attachSource`).
        case .attachSource(let kind, let names, let gestureAt): return await attachSource(kind, names: names, gestureAt: gestureAt)
        case .attachExternal: return await takeExternalAttachments()
        case .attachmentSourceIcon(let bundleId):
            return AgentPaneReply.success(sourceIcons.dataURL(bundleId).map { ["src": $0] } ?? [:])
        // A GitHub repository with no folder (`github:owner/name`): only a Cloud start clones one (``AgentPaneCloudStart/repository``).
        case .useFolder(let cwd, _) where AgentPaneGitHubFolder.isRepository(cwd):
            return AgentPaneReply.failure(code: AgentPaneGitHubFolder.cloudOnlyReason, message: Self.gitHubFolderCloudOnlyMessage)
        case .useFolder(let cwd, let confirm) where remoteChat:
            // A folder of that machine: its store answers as this Mac's does (cx-1bhjj), its acpmux
            // checks the folder and its trust at the start; this Mac's disk is never read (cx-k21v).
            guard cwd.hasPrefix("/") else { return Self.transportFailure(.pathInvalid) }
            return await startFolders.useRemote(cwd, confirm: confirm, transport: transport)
        case .useFolder(let cwd, let confirm):
            let pick = beginPick()
            return await notePicked(pick, startFolders.use(cwd, confirm: confirm, transport: transport))
        case .browseProject where remoteChat: return Self.unsupported("project.browse")
        case .listProjects(let query) where remoteChat:
            // `machine`: the folders are the chat's machine's, so its folder menu lists them and a
            // pick there goes through `workspace.useFolder` (cmux#29213).
            return AgentPaneReply.success(["projects": await onListRemoteProjects?(query) ?? [], "machine": true])
        case .browseProject:
            guard let onBrowseProject else { return Self.unsupported("project.browse") }
            guard let cwd = await onBrowseProject() else { return AgentPaneReply.success() }
            return AgentPaneReply.success(["cwd": await transport.pick(cwd)])
        case .agentAvatar(let session):
            guard let src = await onAgentAvatar?(session) else { return AgentPaneReply.success() }
            return AgentPaneReply.success(["src": src])
        case .setAgentAvatar(let session):
            guard let onSetAgentAvatar else { return Self.unsupported("agent.avatar.set") }
            let src = await onSetAgentAvatar(session)
            return AgentPaneReply.success(src.map { ["src": $0] } ?? [:])
        case .harnessSymbol(let name):
            return AgentPaneReply.success(harnessSymbols.dataURL(name).map { ["src": $0] } ?? [:])
        case .removeAgentAvatar(let session):
            onRemoveAgentAvatar?(session)
            return AgentPaneReply.success()
        case .miniSubject:
            guard let onMiniSubject, !miniUnreachable else { return Self.unsupported("agent.mini") }
            return AgentPaneReply.success(["sessionId": onMiniSubject().map { $0 as Any } ?? NSNull()])
        case .showInMini(let session):
            guard let onShowInMini, !miniUnreachable else { return Self.unsupported("agent.mini.show") }
            // Only the person's click: the mini can open its reply box, which takes the keyboard.
            guard userGesture || transport.gestures.consume() else { return Self.transportFailure(.gestureRequired) }
            onShowInMini(session)
            return AgentPaneReply.success()
        case .chiefFace(let chief):
            return AgentPaneReply.success(await onChiefFace?(chief) ?? [:])
        case .projectIcon where remoteChat:
            // A chat on another machine: its folders are there, and this Mac's disk is never read (cx-k21v).
            return AgentPaneReply.success()
        case .completeFolder where remoteChat:
            // A chat on another machine: its folders are there, and this Mac's disk is never listed.
            return AgentPaneReply.success(["folders": [String]()])
        case .completeFolder(let path):
            return AgentPaneReply.success(["folders": await AgentPaneFolderCompletion().foldersInBackground(path) ?? []])
        case .projectIcon(let cwd):
            // Off the main actor, cached by file and modification date; neither keeps the page's letters.
            let answer = await AgentPaneProjectIcons.shared.answer(for: cwd)
            var value: [String: Any] = [:]
            if let src = answer.src { value["src"] = src }
            if let glyph = answer.glyph { value["glyph"] = glyph }
            return AgentPaneReply.success(value)
        case .listProjects(let query):
            guard let onListProjects else { return Self.unsupported("project.list") }
            // Each folder's repository, so the pickers fold worktrees under their repository.
            let projects = await onListProjects(query)
            return AgentPaneReply.success(["projects": projects, "repos": await AgentPaneProjectRepoReader.replies(for: projects)])
        case .openChat(let key): if let onOpenChat { onOpenChat(key); return AgentPaneReply.success() } else { return Self.unsupported("chats.open") }
        case .resumeChat(let ref): return AgentPaneReply.success(["status": await resumeChat(ref).rawValue])
        case .openChatInTerminal(let key): if let onOpenChatInTerminal { onOpenChatInTerminal(key); return AgentPaneReply.success() } else { return Self.unsupported("chats.openInTerminal") }
        case .watchChat(let key): if let onWatchChat { onWatchChat(key); return AgentPaneReply.success() } else { return Self.unsupported("chats.watch") }
        case .chatsPage(let query): return await respondToChatsPage(query)
        case .environment(let request): return await request.reply(store: startFolders.environments, newTabPage: newTab != nil && sessionId == nil)
        // A new chat's send elsewhere spends Cloud time: the Send's own gesture (``AgentPaneHandOff``).
        case .sandboxRun(let task, let agent, let key): return await AgentPaneHandOff(model: self).sandbox(task: task, agent: agent, key: key)
        case .cloudSignIn(let key): return await signInToCloud(key: key)
        case .cloudSetUp(let key, let action, let family, let machine, let environment): return await setUpCloud(key: key, action: action, family: family, machine: machine, environment: environment)
        // A read for the model picker: needs no gesture and changes nothing.
        case .cloudSetupState(let machine, let environment): return await cloudSetupState(machine: machine, environment: environment)
        case .cloudConnect(let family, let machine, let environment): return await connectCloud(family: family, machine: machine, environment: environment)
        case .cloudPickerSetupState: return await cloudPickerSetupState()
        // Starts nothing and needs no gesture: it only withdraws a pending sign-in's kept click.
        case .cloudSignInCancel(let expired): return cancelCloudSignIn(expired: expired)
        // Opens the plan's checkout in the browser on the person's click (one gesture).
        case .cloudPlanSubscribe(let plan): return subscribeToCloudPlan(plan)
        case .cloudStartChat(let start): return await AgentPaneHandOff(model: self).cloud(start)
        // Only a chat on another machine, on the person's own pick (one gesture).
        case .cloudRepickChat(let repick):
            guard let onCloudRepickChat, remoteChat, newTab == nil else { return Self.unsupported("cloud.repickChat") }
            guard transport.gestures.consume() else { return Self.transportFailure(.gestureRequired) }
            return await onCloudRepickChat(repick)
        // A start's question in its card: only this pane's, and a yes only on the person's own click
        // (never a gesture left by typing); declining needs none.
        case .cloudAnswerStart(let answer):
            guard cloudAsks.declines(answer) || transport.gestures.consumeAnswerClick() else { return Self.transportFailure(.gestureRequired) }
            return cloudAsks.answer(answer) ? AgentPaneReply.success() : AgentPaneReply.failure(code: "cloud_ask_gone", message: "cloud_ask_gone")
        // The shared-data consent in the app's own dialog: the view asks and answers (a ticket only on the
        // person's own click of Agree). No view (a pane not on screen): the page draws its own sheet.
        case .cloudInferenceConsent(let ask):
            guard let onInferenceConsent else { return Self.unsupported(AgentPaneInferenceConsent.method) }
            return await onInferenceConsent(ask)
        // A Cloud plan limit in the app's own dialog: the view asks and answers (a paying button only on the
        // person's own click). No view (a pane not on screen): the page draws its own sheet.
        case .cloudLimitAsk(let ask):
            guard let onCloudLimitAsk else { return Self.unsupported(AgentPaneCloudLimitAsk.method) }
            return await onCloudLimitAsk(ask)
        case .sandboxState(let wait):
            return await sandboxRuns.state(wait: wait)
        case .cloudHandoffTurn(let session):
            // Only this pane's own chat on another machine: its chat, or the one it is starting now
            // (a remote chat's session is made by its first send, just before this ask). A pane
            // with no chat yet is held to the first session it asks for.
            let own = sessionId ?? handoffSession ?? session
            guard let onCloudHandoffTurn, remoteChat, own == session else {
                return Self.unsupported("cloud.handoffTurn")
            }
            if sessionId == nil { handoffSession = session }
            return await onCloudHandoffTurn(session)
        case .cloudForkFirst(let fork): return await forkFirst(fork)
        case .cloudMachine(let request): return await request.reply(cloudMachines, gestures: transport.gestures)
        case .cloudRepository(let request):
            return await request.reply(remoteChat: remoteChat, sessionID: sessionId,
                                       request: transport.cloudRepository ?? { [host] method, params, timeout in
                                           try await host.cloudRepository(method: method, params: params, timeout: timeout)
                                       },
                                       localRequest: onCloudRepositoryLocal)
        case .cloudReservation(let request):
            // A pane with no chat, or one whose empty local chat the reserve names (``reserveReplaces(_:)``).
            guard !remoteChat, request.release || sessionId == nil || reserveReplaces(request.replacesChat) else {
                return Self.unsupported(request.release ? "cloud.releaseReservation" : "cloud.reserve")
            }
            guard let composeKey = request.composeKey, !composeKey.isEmpty,
                  let onCloudReservation else {
                return Self.unsupported(request.release ? "cloud.releaseReservation" : "cloud.reserve")
            }
            if request.release, cloudReservationsLeft.contains(composeKey) {
                let reply = await onCloudReservation(request)
                if reply["ok"] as? Bool == true { cloudReservationsLeft.remove(composeKey) }
                return reply
            }
            if request.release {
                // Release is idempotent: a late page cleanup for an already-cleared key is harmless.
                guard cloudReservationComposeKey == composeKey else { return AgentPaneReply.success() }
                let reply = await onCloudReservation(request)
                if reply["ok"] as? Bool == true { cloudReservationComposeKey = nil }
                return reply
            }
            if let current = cloudReservationComposeKey, current != composeKey {
                return AgentPaneReply.failure(code: "unavailable_now", message: "unavailable_now")
            }
            // Picking Cloud is a page gesture recorded by the native pane. Consume it before
            // the await so concurrent page calls cannot both authorize a paid reservation.
            if cloudReservationComposeKey != composeKey {
                guard takeCloudOpenLease(request) || transport.gestures.consume() else { return Self.transportFailure(.gestureRequired) }
                cloudReservationComposeKey = composeKey
                cloudReservationReplaces = request.replacesChat
                cloudReservationSent = false
            }
            cloudReserveOut = (composeKey, false)
            let reply = await onCloudReservation(request)
            let dropped = cloudReserveOut?.key == composeKey && cloudReserveOut?.dropped == true
            if cloudReserveOut?.key == composeKey { cloudReserveOut = nil }
            if dropped, reply["ok"] as? Bool == true,
               let late = AgentPaneCloudReservationRequest(method: "cloud.releaseReservation", params: ["composeKey": composeKey]) {
                _ = await onCloudReservation(late)
                if cloudReservationComposeKey == composeKey { cloudReservationComposeKey = nil }
                cloudReservationsLeft.remove(composeKey)
                return AgentPaneReply.failure(code: "unavailable_now", message: "unavailable_now")
            }
            if reply["ok"] as? Bool != true, cloudReservationComposeKey == composeKey { cloudReservationComposeKey = nil }
            return reply
        case .cloudEnvironment(let request):
            guard let onCloudEnvironment else { return Self.unsupported("cloud.environment.\(request.action)") }
            // The person's own click; or, on a Mac whose administrator's profile forces "Computer use can act
            // as me", a click another process posted (``AgentPaneActAsMe/managedCovers``).
            if request.action == "update" || request.action == "create", !transport.gestures.consume(),
               !transport.gestures.consumePosted(for: "cloud.environment.\(request.action)") {
                return Self.transportFailure(.gestureRequired)
            }
            return await onCloudEnvironment(request)
        case .cloudSnapshotList(let request): return await onCloudSnapshotList?(request) ?? Self.unsupported("cloud.snapshot.list")
        case .cloudSpareWarm(let request): onCloudSpareWarm?(request); return AgentPaneReply.success()
        case .cloudFolderEnv(let request):
            // Names only, never a value (AgentPaneCloudFolderEnv); two small files at most.
            return await request.reply()
        case .imessage(let action):
            guard let onIMessage else { return Self.unsupported("imessage") }
            guard action.isPassive || userGesture || transport.gestures.consume() else {
                return Self.transportFailure(.gestureRequired)
            }
            return await onIMessage(action)
        case .tryAnotherApproach(let request):
            guard remoteChat, newTab == nil, let session = sessionId, let onTryAnotherApproach else {
                return Self.unsupported(AgentPaneTryAnotherApproach.method)
            }
            // A Cloud machine snapshot plus a durable sibling chat: only the person's click starts
            // one (the host's authenticated click, or the legacy bridge's one-use gesture credit).
            guard userGesture || transport.gestures.consume() else { return Self.transportFailure(.gestureRequired) }
            do {
                return AgentPaneReply.success(try await onTryAnotherApproach(request.throughSeq, session))
            } catch {
                return AgentPaneReply.failure(code: "try_another_approach_failed", message: error.localizedDescription,
                                              details: nil, retryable: true, origin: "native")
            }
        case .cloudTurnRewind(let request):
            guard remoteChat, newTab == nil, let session = sessionId, let onCloudTurnRewind else {
                return Self.unsupported(request.method)
            }
            // A checkpoint follows each completed turn with no click (the setting is the person's
            // consent); a rewind replaces the machine, so only the person's click starts one.
            if case .rewind = request, !(userGesture || transport.gestures.consume()) {
                return Self.transportFailure(.gestureRequired)
            }
            do {
                return AgentPaneReply.success(try await onCloudTurnRewind(request, session))
            } catch {
                return AgentPaneReply.failure(code: "cloud_turn_rewind_failed", message: error.localizedDescription,
                                              details: nil, retryable: true, origin: "native")
            }
        case .cloudFolderAdd:
            guard remoteChat, newTab == nil, let session = sessionId, let onCloudFolderAdd else {
                return Self.unsupported(Self.cloudFolderAddMethod)
            }
            // It opens a panel and copies a folder off this Mac: only the person's click starts it.
            guard userGesture || transport.gestures.consume() else { return Self.transportFailure(.gestureRequired) }
            do {
                return AgentPaneReply.success(try await onCloudFolderAdd(session))
            } catch {
                return AgentPaneReply.failure(code: "cloud_folder_add_failed", message: error.localizedDescription,
                                              details: nil, retryable: true, origin: "native")
            }
        case .btwInline(let question, let sessionId):
            // Handshake-attached panes keep the daemon path in `acpmuxSocket`; direct
            // transport tests and pre-handshake calls retain the connection path.
            guard !remoteChat, self.sessionId == sessionId,
                  let socketPath = transport.acpmuxSocket ?? transport.socketPath else {
                return Self.unsupported("chat.btw.inline")
            }
            guard transport.gestures.consume() else { return Self.transportFailure(.gestureRequired) }
            do {
                let result = try await AcpmuxStatusClient.call(socketPath: socketPath, method: "_acpmux/btw",
                    params: ["sessionId": sessionId, "question": question, "inline": true, "_meta": ["acpmux": ["via": "app"]]], deadline: .seconds(120), detailed: true)
                guard let text = result["text"] as? String, !text.isEmpty else {
                    return AgentPaneReply.failure(code: "btw_failed", message: "Inline side question failed")
                }
                return AgentPaneReply.success(["text": text])
            } catch let refusal as AcpmuxRPCError where refusal.name == "trust.pending" || refusal.name == "trust.untrusted" {
                let reason = refusal.name ?? "trust.pending"
                var details: [String: Any] = ["reason": reason]
                if let cwd = refusal.cwd { details["cwd"] = cwd }
                return AgentPaneReply.failure(code: reason, message: refusal.message, details: details, retryable: true, origin: "session_host")
            } catch {
                return AgentPaneReply.failure(code: "btw_failed", message: "Inline side question failed")
            }
        case .paneAction, .moveToMachine, .diffTurn, .diffPatch, .preview, .setQuickActions, .tabState, .tabRowTools, .tabRowToolsSet, .tabRowToolsOpenMenu, .customizationsMenu, .newTabToolbarMenu, .sessionInfo, .sessionInfoOverlays, .sessionInfoPinch, .hostGlass, .toastAvoidance, .toast, .copyText, .sideChat, .subagentBack, .subagentPane, .subagentShown, .processTerminal, .chatTab, .offerOpen, .asksOpen, .asksAnswer, .newChatHere: return await respondToHeader(request)
        case .appAction(let id):
            // A row the page lists, never a person-only action (``AgentPaneOmnibar/Action/pageMayRun(_:)``): checked again here.
            guard AgentPaneOmnibar.Action.pageMayRun(id), let shown = newTab?.omnibar.actions.first(where: { $0.id == id }), let onAppAction else { return Self.unsupported("app.action") }
            onAppAction(id, shown.title)
            return AgentPaneReply.success()
        case .editShortcut(let kind): guard let onEditShortcut else { return Self.unsupported("shortcut.edit") }; onEditShortcut(kind); return AgentPaneReply.success()
        case .externalAccessOpenSettings(let kind):
            return AgentPaneExternalAccess().open(kind, remoteChat: remoteChat, gestures: transport.gestures)
        case .dictation(let command):
            guard let onDictation else { return AgentPaneReply.failure(code: "unsupported", message: "Dictation is unavailable") }
            onDictation(command)
            return AgentPaneReply.success()
        case .dictationHandoff:
            // It posts keys into whichever app is in front: only for the person's own click on the mic,
            // just now (``AgentPaneUserGestures/answerWindow``), spent once. Not the page's
            // `userGesture` (a page counts a click another process posted too) and not the generic
            // credit, which any key press leaves for half a minute, so page script cannot wait for
            // unrelated typing and spend it here. A key on the mic goes through Globe-D instead.
            guard transport.gestures.consumeAnswerClick() else { return Self.transportFailure(.gestureRequired) }
            return dictationHandoff.reply(composer)
        case .dictationSources:
            let sources = dictationHandoff.sources()
            sourceIcons.noteDictationApps(sources.compactMap { $0["bundleId"] as? String })
            return AgentPaneReply.success(["sources": sources])
        case .dictationRecordingUpload(let path): return await AgentPaneDictationUpload.respond(path, in: self)
        case .dictationRecordingCancel(let path): return AgentPaneDictationUpload.cancel(path, in: self)
        case .openFile(let path, let target): return await openFile(path, target: target)
        case .quickDismiss, .quickSetOnTop, .quickSetCollapsed, .quickFloatingState, .quickContext, .quickOpenInWindow, .quickStartInBackground:
            return await quick?.respond(to: request, in: self) ?? Self.unsupported(String(describing: request))
        case .openPreview(let url):
            guard let onOpenPreview, onOpenPreview(url) else {
                return AgentPaneReply.failure(code: "open_failed", message: Self.openPreviewFailedMessage)
            }
            return AgentPaneReply.success()
        case .openCloudPreview(let port):
            guard userGesture || transport.gestures.consume() else { return Self.transportFailure(.gestureRequired) }
            guard let onOpenCloudPreview else { return Self.unsupported("cloud.preview.open") }
            do {
                guard try await onOpenCloudPreview(port) else {
                    return AgentPaneReply.failure(code: "open_failed", message: Self.openPreviewFailedMessage)
                }
                return AgentPaneReply.success()
            } catch {
                return AgentPaneReply.failure(code: "open_failed", message: error.localizedDescription)
            }
        case .gitWrite(let write): return await AgentPaneGitWriteReply.reply(to: write, in: self)
        case .git, .invalidGit, .githubRepository, .gitStage, .gitPullRequest, .transportOpen, .transportSend, .transportGesture, .transportGestureRelease, .transportClose, .transportAck, .harnessUpdate, .harnessRestart:
            return await AgentPaneTransportReply.reply(to: request, in: self)
        case .turnUndo(let undo): return await AgentPaneTurnUndo.reply(to: undo, in: self)
        case .invalidTurnUndo: return await AgentPaneTurnUndo.reply(to: nil, in: self)
        case .projectInstructions, .projectAddFiles, .composerCapture: return await AgentPaneProjectFiles.respond(to: request, in: self)
        case .reply(let reply):
            replyLinks.remoteImageLoader = transport.remoteImageLoader
            return await respond(to: reply)
        case .saveFile(let save): return await saveFile(save)
        case .composerSetting(let path, let show): return await setComposer(path, show, userGesture: userGesture)
        case .displaySetting(let path, let value): return await setDisplay(path, value)
        case .featureTips(let tips): return featureTipState(tips)
        case .remoteControl(let on): return await AgentPaneRemoteControl.reply(on: on, in: self, userGesture: userGesture)
        case .paneNoticeAction(let id): return paneNoticeAction(id, userGesture: userGesture)
        case .toolCard(let card, let action, let value): return AgentPaneToolCard.respond(card: card, action: action, value: value, in: self)
        case .computerUsePreview(let action): return AgentPaneComputerUsePreview.respond(action, in: self)
        case .upload(let files): return await AgentPaneUpload.respond(files, in: self)
        case .uploadStage(let stage):
            // A native drop on another machine names the host-side path token instead of
            // streaming bytes through the page. Consume that one-shot token before the normal
            // staged uploader, whose batch target quite intentionally rejects unknown tokens.
            switch stage {
            case .begin(let name, _, let batchToken?, _)
                where AgentPaneDroppedPaths.isPutToken(batchToken):
                return await putDropped(token: batchToken, name: name)
            case .cancel(let token) where AgentPaneDroppedPaths.isPutToken(token):
                return cancelDroppedPut(token)
            default:
                break
            }
            // A chat with no session yet (a new chat, the New Tab page) stages too: its stager says
            // whether it can take one. Refusing it as unsupported told the page this host is too old
            // to stream, so a recording over the one-frame size failed with Retry (#28647).
            guard let stager = onUploadStage?() else { return Self.unsupported("chat.upload.stage") }
            // A batch's first begin needs no key press or click (Leo, 2026-11-17: "go remove this").
            if case .begin(_, _, let batchToken, _) = stage, batchToken == nil { _ = transport.gestures.consumeUpload() }
            return await stager(stage, sessionId)
        case .uploadStageForSend(let stage, let ticket):
            return await beginSendUpload(stage, ticket: ticket)
        case .gitHub(.checkout(let repo, let candidates, let key)):
            return await AgentPaneGitWriteReply.gitHubCheckout(repo: repo, candidates: candidates, key: key, userGesture: userGesture, in: self)
        case .gitHub(.cloneURL(let url, let key)):
            return await AgentPaneRepositoryClone.reply(url: url, key: key, userGesture: userGesture, in: self)
        case .gitHub(let request): return await request.reply(gitHub) { userGesture || transport.gestures.consume() }
        case .unsupported(let method): return Self.unsupported(method)
        }
    }

    /// A Cloud start that fronts this Mac tab in place keeps this page (Leo, 2026-11-25: "the pane itself
    /// switches over when you're in cloud"): from here its host is the Cloud machine's, and its next handshake
    /// starts the chat there from `seed` (the start's prompt and ticket). The page stays mounted: only its
    /// connection goes (``AgentPaneView/rehome(onto:seed:)``), and its own reconnect asks this host. An empty
    /// local chat the start replaces is no longer this page's.
    func rehome(onto host: any AgentPaneHostProviding, seed: AgentPaneSeedSource?) {
        self.host = host
        self.seed = seed
        if sessionId != nil { droppedPaths.clearForSessionChange() }
        sessionId = nil
        newTab = nil
        (remoteChat, neverPooled, miniUnreachable) = (true, true, true)
        handshakeCwd = nil
        // The start's hold (``AgentPaneHandOff``) kept this pane from starting a chat here too; from here the
        // page's own `session/new` starts that very Cloud chat on its new host, so the hold ends, or the start
        // is refused ("Couldn't start Claude Code: The app refused this request", cmux#55519).
        transport.replacements.endSandbox()
    }

    /// Leaves the New Tab page in place (e.g. onboarding replay promoting the composer into a chat).
    public func leaveNewTab() { newTab = nil }

    /// The page's chat became session `id` (it started, or the quick panel moved it); no longer a new tab page.
    func adoptSession(_ id: String) {
        guard id != sessionId else { return }
        if sessionId != nil { droppedPaths.clearForSessionChange() }
        sessionId = id
        // The reservation stays this pane's only for the empty chat it was made for (a reserve that went before
        // the host adopted that chat); another chat leaves it to the page's release.
        if let key = cloudReservationComposeKey, cloudReservationReplaces != id {
            if !cloudReservationSent { cloudReservationsLeft.insert(key) } // one a Send named is that start's, never released or sent cold here
            cloudReservationComposeKey = nil
        }
        newTab = nil
        onQuestionKeySessionChange?()
        onSessionChange?(id)
    }

    func setTabRowTools(_ tools: [PaneTabRowTool]) {
        guard tabRowTools != tools else { return }
        tabRowTools = tools
    }

    func setCheckpointAvailable(_ available: Bool) {
        guard checkpointAvailable != available else { return }
        checkpointAvailable = available
        onCheckpointAvailability?(available)
    }
}
