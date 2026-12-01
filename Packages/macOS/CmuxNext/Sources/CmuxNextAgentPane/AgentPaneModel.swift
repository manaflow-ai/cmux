public import AppKit
public import CmuxNextCloud
public import CmuxNextDesign
public import CmuxNextSettings
public import Foundation
public import Observation

/// One agent pane's host-side state: which acpmux session it shows. Chat state and
/// actions live in acpmux and the page; this answers the page's host requests.
@Observable
public final class AgentPaneModel {
    /// The session the page last reported, nil for a new chat that has not sent its first prompt.
    public private(set) var sessionId: String?
    /// Page projection of its single session-host Git capability read, never an authorization grant.
    public private(set) var checkpointAvailable = false
    @ObservationIgnored public var onCheckpointAvailability: ((Bool) -> Void)?
    /// The composer holds text or chips (`pane.composerFilled`): a swap to the terminal asks the
    /// page for its draft only then.
    @ObservationIgnored public internal(set) var composerFilled = false
    /// The page commands the native palette may run in this chat now (`pane.commandAvailability`).
    public internal(set) var pageCommands: Set<String> = []
    /// The page drew its first frame after the handshake (`pane.painted`).
    /// Until then the pane keeps what it showed.
    public internal(set) var hasPainted = false
    /// That first frame drew a chat from a kept tail (`drewKeptTail`): the pane shows the
    /// page in one frame instead of fading it in (``AgentPaneView/pageFades(hasNewTab:isVisible:fromKeptTail:)``).
    /// False for a cold read, a silent page, and the host's give-up path.
    public internal(set) var paintedFromKeptTail = false
    /// That first frame was the chat's settled view (`pane.painted`'s `settled`), not a
    /// partial page: the loading state ends in one step. False for a silent page and the give-up path.
    public internal(set) var paintedSettled = false
    /// The first reveal came from the page's after-render report, rather than the watchdog.
    @ObservationIgnored var pageReportedPaint = false
    @ObservationIgnored var paintWaiters: [() -> Void] = []
    /// Told each paint report of a page reloading under its picture (``AgentPaneView/reloadUnderCover(_:)``),
    /// with whether that frame drew the settled chat.
    @ObservationIgnored var reloadPaintWaiters: [(_ settled: Bool) -> Void] = []
    /// The chat whose settled paint this pane last published (``RemoteChatEvents``): a repaint publishes nothing.
    @ObservationIgnored var livePaintedSession: String?
    /// The waits for another process this open ran before its first paint, as the host sees them.
    @ObservationIgnored public internal(set) var openWaits = AgentPaneOpenWaits()
    /// The page's acpmux client is connected (`pane.clientReady`). A prewarmed New Tab page serves
    /// a tab opening an existing chat only while this holds (`NewTabSparePool.takeConnectedSpare`).
    @ObservationIgnored public internal(set) var clientReady = false
    /// Tells the page to take files another app sent (``AgentPaneView/attachExternal(_:claimed:)``).
    /// Runs on every `pane.clientReady` while files are held, since a command sent before a
    /// connection restart is lost.
    @ObservationIgnored var sendHeldExternal: (@MainActor () -> Void)?
    /// The page's finish sound (`pane.finishSound`), with its own gap between sounds.
    @ObservationIgnored let finishSound = AgentPaneFinishSound()

    /// The tab this pane shows (the store's id), asked each time: per-view state (scroll place,
    /// Session Info) is kept by tab, since one chat can be open in two tabs. Nil for a page no
    /// tab owns (a prewarmed spare, the quick panel): those keep by chat.
    @ObservationIgnored public var tabKey: @MainActor () -> String? = { nil } { didSet { onTabKeyChange?() } }
    /// The view tells a page that already had its handshake (a spare a tab adopted) its tab.
    @ObservationIgnored var onTabKeyChange: (() -> Void)?
    /// Called when the page switches to or creates a session, so the App can keep it with the tab.
    @ObservationIgnored public var onSessionChange: ((String) -> Void)?
    @ObservationIgnored var onQuestionKeySessionChange: (() -> Void)?
    /// Called when acpmux reports the agent the shown session runs (``AcpmuxPaneSessions/harness(of:)``),
    /// so the App records the harness on the tab.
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
    /// Every `pane.painted` report, after ``markPainted()``: a reloaded page reports its first frame here.
    @ObservationIgnored var onPaintReport: (() -> Void)?
    /// The page's error boundary caught a render error (`pane.renderFailed`): the view covers the empty document.
    @ObservationIgnored var onRenderFailed: (() -> Void)?
    /// The new tab page this pane shows until it has a session (cleared then), nil for a plain chat.
    public private(set) var newTab: AgentPaneNewTab? {
        didSet {
            if newTab != nil { cloudOpenLeaseSpent = false }
            if (oldValue == nil) != (newTab == nil) { onNewTabChange?() }
        }
    }
    @ObservationIgnored var onNewTabChange: (() -> Void)? // it became or left a New Tab page (the view's bar on top)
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
    /// A new chat's Sandboxed send (`sandbox.run`): the App runs one task on a throwaway Cloud VM
    /// and answers the receipt or a refusal. Nil: no sandboxes. `incognito` is ``sendIsIncognito``'s
    /// answer when the send was issued.
    @ObservationIgnored public var onSandboxRun: (@MainActor (_ task: String, _ agent: String?, _ key: String, _ incognito: Bool) async -> [String: Any])?
    /// Whether this pane's tab is in an incognito window, read when a Sandboxed send is issued
    /// (the tab may close before it drains). Nil: taken as incognito.
    @ObservationIgnored public var sendIsIncognito: (@MainActor () -> Bool)?
    /// A Cloud chat's hand-off turn (`cloud.handoffTurn`): the App answers `{turn}` or a refusal.
    /// Nil: no hand-offs.
    /// Another machine picked for this pane's Cloud chat before its first send ran
    /// (``AgentPaneCloudRepick``): the App moves the chat and sends its first prompt again.
    @ObservationIgnored public var onCloudRepickChat: (@MainActor (AgentPaneCloudRepick) async -> [String: Any])?
    @ObservationIgnored public var onCloudHandoffTurn: (@MainActor (_ sessionId: String) async -> [String: Any])?
    /// "Fork first" on a risky step (``AgentPaneForkFirst``): the App forks the chat's Cloud machine
    /// and answers `{fork, forkMs}` or a refusal. Nil: unsupported.
    @ObservationIgnored public var onCloudForkFirst: (@MainActor (AgentPaneForkFirst) async -> [String: Any])?
    /// The session a pane with no chat yet asked hand-off turns for (`cloud.handoffTurn`).
    @ObservationIgnored private var handoffSession: String?
    /// Shared web owns each compose's warm request; native only forwards it to Rust.
    @ObservationIgnored public var onCloudReservation: (@MainActor (AgentPaneCloudReservationRequest) async -> [String: Any])?
    /// The one speculative Cloud lease this pane may own before its first chat. The page may
    /// retry the same compose key, but a second key must release the first one first.
    @ObservationIgnored private var cloudReservationComposeKey: String?
    /// The empty local chat that reservation was made for (``AgentPaneCloudReservationRequest/replacesChat``); nil: none.
    @ObservationIgnored private var cloudReservationReplaces: String?
    /// Reservations this pane stopped owning when its chat changed: the page's release of each
    /// still reaches Rust, so none waits out the platform's hold.
    @ObservationIgnored private var cloudReservationsLeft: Set<String> = []
    /// ``AgentPaneCloudLeaseOnOpenFlag``: a composer that opens on Cloud leases its machine with no gesture.
    @ObservationIgnored public var cloudLeaseOnOpen = AgentPaneCloudLeaseOnOpenFlag.current.enabled
    /// Whether the pane is in a window and not hidden (the view sets it): a pooled spare page, which nobody
    /// sees, never leases a machine at open.
    @ObservationIgnored public var paneShown: @MainActor () -> Bool = { false }
    /// This New Tab page took its one no-gesture lease (``takeCloudOpenLease(_:)``); a new page gets another.
    @ObservationIgnored private var cloudOpenLeaseSpent = false

    /// The one gesture-free reserve: a shown composer that opened on Cloud, once per New Tab page,
    /// under the flag. The page releases it after RESERVATION_IDLE_RELEASE_MS; the platform's hold
    /// bounds it if the page is gone. Every other reserve needs a gesture.
    func takeCloudOpenLease(_ request: AgentPaneCloudReservationRequest) -> Bool {
        guard request.atOpen, cloudLeaseOnOpen, !cloudOpenLeaseSpent, paneShown() else { return false }
        cloudOpenLeaseSpent = true
        return true
    }

    /// A Send named the pane's reservation: it is that start's from here on, whether or not its answer arrives.
    @ObservationIgnored private var cloudReservationSent = false

    /// Whether a Cloud start may bind the pane's currently live reservation.
    func ownsCloudReservation(_ key: String) -> Bool { cloudReservationComposeKey == key }

    /// A Send names the pane's reservation `key`: a later chat change never leaves it to a cold
    /// Send, since a retried Send must not make a second machine.
    func markCloudReservationSent(_ key: String) { if cloudReservationComposeKey == key { cloudReservationSent = true } }

    /// The start that named `key` began its chat on that machine: the reservation is spent, and no longer this pane's.
    func cloudReservationBound(_ key: String) {
        guard cloudReservationComposeKey == key else { return }
        cloudReservationComposeKey = nil
        cloudReservationReplaces = nil
    }

    /// A Send naming a reservation this pane left on a chat change: release that machine here
    /// (the page handed the key off) and return true, so the Send goes without it.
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

    /// A Cloud Send went without the pane's still-pending reservation: release it as we answer,
    /// so no machine stays reserved after the tab closes.
    func dropCloudReservation() {
        guard let out = cloudReserveOut, !out.dropped else { return }
        cloudReserveOut?.dropped = true
        AgentPaneCloudReservationRequest.log.notice("cloud reserve: the Send went without it (the page stopped waiting); it is released as it answers")
    }
    /// The person pressed Send with Cloud picked, before the speculative lease settles and
    /// ``onCloudStartChat`` runs: the tab reads as a Cloud chat from now.
    @ObservationIgnored public var onCloudSendGesture: (@MainActor () -> Void)?
    /// A new chat's first send with Cloud picked (``AgentPaneCloudStart``); nil: no Cloud chats here.
    @ObservationIgnored public var onCloudStartChat: (@MainActor (AgentPaneCloudStart) async -> [String: Any])?
    /// Signs into the app's Cloud account for inline first-send recovery; nil when Cloud is unavailable.
    @ObservationIgnored public var onCloudSignIn: (@MainActor () async -> Bool)?
    /// The Set up Cloud card's way in, then the wait for a connection serving the family
    /// (``CloudSetup/setUp(_:family:)``). Nil means the wait ended or Cloud is unavailable.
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
    /// Whether the app's Cloud account is signed in now, so `cloud.signIn` resumes without the
    /// browser. Nil reads as not signed in.
    @ObservationIgnored public var onCloudSignedIn: (@MainActor () -> Bool)?
    /// Bumped by `cloud.signInCancel`: a `cloud.signIn` that began under an older value keeps no click.
    @ObservationIgnored var cloudSignInGeneration = 0
    /// The empty chat a `cloud.startChat` replaces: its `cloud.signIn` and `cloud.setUp` are taken
    /// only while this pane still shows that chat.
    @ObservationIgnored var cloudStartReplaces: String?
    /// The Cloud start this pane's page sent, for a page rebuilt while it runs
    /// (``AgentPaneCloudStartResume``); nil when none runs.
    @ObservationIgnored public internal(set) var cloudStartResume: AgentPaneCloudStartResume?
    /// This pane's browser sign-in while a `cloud.signIn` waits on it; an expired `cloud.signInCancel` cancels it.
    @ObservationIgnored var cloudSignInBrowser: Task<Bool, Never>?
    /// This pane's Set up Cloud wait while a `cloud.setUp` waits on it; `cloud.signInCancel` cancels it.
    @ObservationIgnored var cloudSetUpWait: Task<Result<CloudSetup.SetupCompletion, CloudSetup.SetUpEnd>, Never>?
    /// The model picker's set up wait (`cloud.setUp` with no key), apart from the card's ``cloudSetUpWait``.
    @ObservationIgnored var pickerSetUpWait: Task<Result<CloudSetup.SetupCompletion, CloudSetup.SetUpEnd>, Never>?
    /// The click a `cloud.signIn` kept once signed in, for the page's single resend of that start
    /// (``takeCloudSignInGrant(_:)``); `cloud.signInCancel` drops it.
    @ObservationIgnored var cloudSignInGrant: (key: String, generation: Int, until: ContinuousClock.Instant, completion: CloudSetup.SetupCompletion)?
    /// Reads this Mac's local repository catalog through its cmux daemon frame connection.
    @ObservationIgnored public var onCloudRepositoryLocal: (@MainActor () async throws -> Data)?
    /// For a Cloud chat, forwards machine actions through its tab host even while the page's
    /// ACP transport is a local connection.
    /// This pane's Sandboxed send, kept across a page reload.
    @ObservationIgnored public let sandboxRuns = AgentPaneSandboxRuns()
    /// Agent session avatars (``ChiefAvatarUploads``, per session): get as a data URL, Set
    /// Avatar… (nil when cancelled or refused) and Remove Avatar.
    /// A custom harness's SF Symbol icon for the page (`harness.symbol`); may be shared between panes.
    @ObservationIgnored public var harnessSymbols = HarnessSymbolImages()
    @ObservationIgnored public var onAgentAvatar: ((String) async -> String?)?
    @ObservationIgnored public var onSetAgentAvatar: ((String) async -> String?)?
    @ObservationIgnored public var onRemoveAgentAvatar: ((String) -> Void)?
    /// The agent session the floating mini stands for (nil: the Chief), and Show in Mini for one.
    /// Unset, or for a chat the mini cannot reach, the page hides the row.
    @ObservationIgnored public var onMiniSubject: (() -> String?)?
    @ObservationIgnored public var onShowInMini: ((String?) -> Void)?
    @ObservationIgnored public var miniUnreachable = false
    /// `chief.face`: Chief `chief`'s name and avatar as the sidebar shows them (`name`, `src` or `text`).
    @ObservationIgnored public var onChiefFace: ((String) async -> [String: String])?
    /// Returns bounded project paths for the picker, optionally filtered by query.
    @ObservationIgnored public var onListProjects: ((String?) async -> [String])?
    /// The folders a chat on another machine can pick: that machine's (its workspace's folders
    /// there), never this Mac's.
    @ObservationIgnored public var onListRemoteProjects: ((String?) async -> [String])?
    /// The new chat folder picker's GitHub section (`github.status`, `github.connect`, `github.repos.list`);
    /// nil: the picker shows none.
    @ObservationIgnored public var gitHub: AgentPaneGitHub?
    /// A chat on another machine (never cleared): the page's folder tools act there or are refused,
    /// never on this Mac.
    @ObservationIgnored public var remoteChat = false
    @ObservationIgnored var repositoryClone = AgentPaneRepositoryClone()
    /// The origin the page is served from, which its granted media URLs use (the page's CSP plays
    /// media only from its own origin).
    @ObservationIgnored var mediaOrigin = AgentPaneSource.bundledOrigin
    /// Logs each missing-chat view the page reports (`chat.missing`).
    @ObservationIgnored let missingChatLog = AgentPaneMissingChatLog()
    @ObservationIgnored public var onOpenChat: ((String) -> Void)? // `chats.open`: the app's shared Open Chat path
    @ObservationIgnored public var onOpenChatInTerminal: ((String) -> Void)? // `chats.openInTerminal`: a row's right-click menu
    @ObservationIgnored public var onWatchChat: ((String) -> Void)? // `chats.watch`: View Only from a row's right-click menu
    @ObservationIgnored public var onChatsPage: ((AgentPaneChatsQuery) async -> AgentPaneChatsPage?)? // `chats.page` (cx-n0i9)
    /// The chat's own right-click menu on empty space: detached items the App renders from its placements.
    @ObservationIgnored public var chatMenuItems: (@MainActor () -> [NSMenuItem])?
    /// The right-click rows for another chat the transcript names (a link, name or sender), after
    /// Open on Right and Go to Chat: that chat's sidebar row menu, rendered from the catalog.
    /// Leo, 2026-11-05: "right clicking on a deeplink/link to another session/name of another session/rendering of it shuold give thes options".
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
    /// The page's bottom stack (question, tray, queued prompts, composer) in viewport CSS pixels:
    /// the window's toasts rest above it. Nil while the page reports none.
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
    /// Gets the composer's dictation requests (the pane's mic).
    @ObservationIgnored public var onDictation: ((AgentPaneDictationCommand) -> Void)?
    /// Takes back a long recording the pane's dictation gave the page for chat `session`; nil for any other path.
    @ObservationIgnored var onDictationRecording: ((_ path: String, _ session: String) -> AgentPaneIssuedRecording?)?
    /// Gives back a long recording whose upload failed, so the page may retry.
    @ObservationIgnored var onDictationRecordingUnsent: ((_ recording: AgentPaneIssuedRecording, _ session: String) -> Void)?
    /// The long recordings uploading now, and the ones whose chip's × stopped them.
    @ObservationIgnored var dictationUploads = AgentPaneDictationUploads()
    /// Opens a changed file the page names; false when it could not.
    @ObservationIgnored public var onOpenFile: (@MainActor (URL, AgentPaneFileTarget, Int?) async -> Bool)?
    /// Opens a file (absolute path) on a Cloud chat's machine in cmux's file pages, or a folder in
    /// the Files tree, never this Mac's same path. False on failure or when the path crosses a symlink.
    @ObservationIgnored public var onOpenMachineFile: (@MainActor (String) async -> Bool)?
    /// Opens a turn's local web page in a browser tab beside the agent;
    /// false when it could not.
    @ObservationIgnored public var onOpenPreview: (@MainActor (URL) -> Bool)?
    /// Opens an authenticated Cloud preview for this chat's machine.
    @ObservationIgnored public var onOpenCloudPreview: (@MainActor (Int) async throws -> Bool)?
    /// Claude's automatic sign-in page of a Cloud chat, in a Chromium tab whose localhost is the
    /// chat's machine; nil when no such tab can be made (the card then offers a paste code).
    /// Asked before any gesture is spent.
    @ObservationIgnored public var onOpenSignInOnMachine: (@MainActor (URL) -> (@MainActor () -> Bool)?)?
    /// Start Agent's panel (``AgentPaneQuickHooks``): its page's `quick.*` requests.
    @ObservationIgnored public var quick: AgentPaneQuickHooks?
    /// This build's URL scheme, handed to the page with every handshake so
    /// the links it copies open in this build; nil leaves it out.
    @ObservationIgnored public var linkScheme: String?
    /// A `#turn-<turnId>` link's turn the page has not been handed yet; the
    /// next handshake carries it (`revealTurn`) and clears it.
    @ObservationIgnored public var pendingRevealTurn: String?
    /// The subagent this tab's page shows: every fresh page of the tab gets it, so a rebuilt page
    /// never comes back as the chat. ``pendingRevealTurn`` is per page.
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
    /// The last quit's state of this chat during launch; the page's first `ready` awaits it into ``pendingWake``.
    @ObservationIgnored public var wakeSource: (@MainActor () async -> AgentPaneWakeState?)?
    /// The state the page's last `ready` took, kept for a quit the page does not answer in time.
    @ObservationIgnored public internal(set) var handedWake: AgentPaneWakeState?
    /// Whether the page has asked for a handshake, so its bridge is up and
    /// a turn can be revealed through it directly.
    @ObservationIgnored public internal(set) var hasHandshake = false { didSet { if hasHandshake, !oldValue { onHandshake?() } } }; @ObservationIgnored var onHandshake: (() -> Void)? // a kept loading cover's wait (`armPaintGiveUp`)
    /// A tab took this New Tab page before its handshake (``AgentPaneView/adoptNewTab(_:)``): that can be unheard. Read with no page host only.
    @ObservationIgnored var newTabAdoptUnheard = false
    /// The New Tab context came from the spare pool's prepare, not a tab: the handshake never
    /// takes its folder, which is no tab's yet.
    @ObservationIgnored public internal(set) var newTabPrepared = false
    /// The binary on the socket when the last handshake was refused by a replaceable daemon:
    /// `acpmux.restart` stops it only while that same binary holds the socket.
    @ObservationIgnored var acpmuxRestartOffered: AcpmuxSocketOwner?
    /// Runs a git read on the session host and returns JSON. Throws ``AgentPaneGitFailure``
    /// naming who failed; other errors reach the page as `native.failed`.
    @ObservationIgnored public var onGit: (@MainActor (AgentPaneGitRequest) async throws -> Data)?
    /// Runs a commit or push on the session host and returns its `MutationResult` JSON; throws like ``onGit``.
    @ObservationIgnored public var onGitWrite: (@MainActor (AgentPaneGitWrite, String) async throws -> Data)?
    /// Whether the Changes view's git writes may run here: only a chat on this Mac. Unset: never.
    @ObservationIgnored public var gitWritesHere: (@MainActor () -> Bool)?
    /// Whether a Cloud or SSH chat's git writes reach that chat's machine (New Worktree makes it there). Unset: never.
    @ObservationIgnored public var gitWritesOnChatMachine: (@MainActor () -> Bool)?
    /// Moves a file the turn created to the Trash (`turn.undo`); tests replace it.
    @ObservationIgnored public var trashFile: @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }

    /// Whether this pane's tab may turn into a terminal or browser tab: a local tab's, including an adopted spare.
    @ObservationIgnored public package(set) var allowsTabConversion: Bool
    /// The host's acpmux socket for this pane (in the app the page never holds one).
    @ObservationIgnored public let transport: AgentPaneTransport
    @ObservationIgnored public let shell = AgentPaneShell() // shell mode: shell.run, shell.read, shell.stop
    /// The App's side of reply chips, images and the preview card's browsers.
    @ObservationIgnored public let replyLinks = AgentPaneReplyLinks()
    /// The last handshake's connection, until the page opens it: used once, so the LocalApp token is never kept beyond one handshake.
    @ObservationIgnored var pendingConnection: AcpmuxConnection?
    /// This workspace's folders the App knows. With the handshake's cwd and the New Tab folders,
    /// every `cwd` or `path` the page sends must be under one (``AcpmuxPathPolicy``).
    @ObservationIgnored public var workspaceRoots: (@MainActor () -> [String])?
    /// The workspace's agent-home folder: a root once it exists, and where a new chat starts when
    /// the workspace has no folder.
    @ObservationIgnored public var workspaceAgentHome: (@MainActor () -> AgentHomeFill?)?
    /// Where this pane's new chat starts: the store's answer and its rules.
    @ObservationIgnored public let startFolders = AgentPaneStartFolders()
    /// The shared part of the New Tab context's JSON (``AgentPaneNewTabText``), shared across pages.
    @ObservationIgnored public var newTabText = AgentPaneNewTabText() { didSet { newTabSharedGeneration = nil } }
    /// The generation of the shared text that this page's document has; nil for none (a new document).
    @ObservationIgnored var newTabSharedGeneration: Int?
    /// Shows the folder sheet for "Choose Folder…" and saves the pick as the workspace's agent
    /// folder; a refusal carries its localized text.
    @ObservationIgnored public var onChooseFolder: (@MainActor () async -> AgentPaneFolderChoice)?
    /// Choose Folder… for a chat whose folder is missing: the folder sheet, then acpmux's `chat_open` with the pick.
    @ObservationIgnored public var onChooseChatFolder: (@MainActor (_ chat: String) async -> AgentPaneChatFolderResult)?
    /// Share with Me: grants the signed-in person chats on this remote chat's Cloud machine.
    @ObservationIgnored public var onShareMachineWithMe: (@MainActor () async -> AgentPaneMachineShare)?
    /// The Share dialog's ops on this pane's chat; the app answers for the tab it shows (``AgentPaneShareOp``).
    @ObservationIgnored public var onShareOp: (@MainActor (AgentPaneShareOp, _ session: String?) async -> AgentPaneShareReply?)?
    /// A native notice's button (`pane.noticeAction`); false when no such notice with an enabled button shows.
    @ObservationIgnored var onPaneNoticeAction: (@MainActor (_ id: String) -> Bool)?
    /// The folder chosen with "Choose Folder…": new chats start there until ``workspaceRoots`` carries it.
    @ObservationIgnored public internal(set) var chosenFolder: String?
    @ObservationIgnored internal(set) var handshakeCwd: String?
    /// The project picked on the New Tab page before the first send: where a terminal from this
    /// pane starts until the session names its own.
    @ObservationIgnored internal(set) var pickedFolder: String?
    /// Counts `workspace.useFolder` picks and folder choices, so a pick that finishes after a
    /// later one never replaces it (``notePicked(_:_:)``).
    @ObservationIgnored var pickSequence = 0

    /// Saves an exported log or side panel document where the user picks; false when cancelled.
    /// Nil leaves the page to copy the text instead.
    @ObservationIgnored public var onSaveFile: (@MainActor (AgentPaneSave) async throws -> Bool)?
    /// Add Files to Project's open panel: the files the user picked, none when they cancelled.
    @ObservationIgnored public var onChooseFiles: (@MainActor () async -> [URL])?
    /// Attach files or folders' open panel: what the user picked, none when they cancelled.
    @ObservationIgnored public var onChooseAttachments: (@MainActor () async -> [URL])?
    /// Whether this chat's folder is on this Mac (not moved to Cloud): dropped or pasted files then
    /// go as their own paths. Nil: never.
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
    /// The Debug Settings baseline for the sidebar's reply preview; the page's
    /// `layout.sidebarPreviewVariant` may override it.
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
    /// The chat's tool cards and the App's answer to a click: card id, button, and the field's text if the button sends it.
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
    /// Runs the Cloud machine + transcript fork and opens its sibling. Uses the session shown when
    /// the click arrived, so a pane that switched meanwhile never forks the new chat.
    @ObservationIgnored public var onTryAnotherApproach: (@MainActor (_ throughSeq: Int, _ session: String) async throws -> [String: Any])?
    /// Runs a Cloud chat's turn checkpoint or rewind for the session shown when the call arrived;
    /// nil unless offered (signed in, Cloud chat, `cloud.turnCheckpoints` on).
    @ObservationIgnored public var onCloudTurnRewind: (@MainActor (_ request: AgentPaneCloudTurnRewind, _ session: String) async throws -> [String: Any])?
    /// Sources > Add Folder: a read-only copy of a picked Mac folder joins the Cloud chat's folders;
    /// answers `{applied, path, from}` ("cancelled" with no pick). Nil unless `cloud.addFolderLive` is on.
    @ObservationIgnored public var onCloudFolderAdd: (@MainActor (_ session: String) async throws -> [String: Any])?
    public static let cloudFolderAddMethod = "cloud.folder.add"
    /// The application-owned marked-tab list shared by this page and the palette.
    @ObservationIgnored public let attentionTabs: AgentPaneAttentionTabs?

    /// The page's host; a Cloud start in place re-homes it onto the Cloud machine's (``rehome(onto:seed:)``).
    @ObservationIgnored private(set) var host: any AgentPaneHostProviding
    /// Writes `pane.copyText` and says whether it took: the clipboard in the app, a recorder in
    /// tests (which must never touch the runner's clipboard, and may have no pasteboard server).
    @ObservationIgnored let writeClipboard: @MainActor (String) -> Bool

    /// `newTab.cloudPick`'s answer: Cloud's last folder and agent pick, each when present.
    nonisolated static func cloudPickReply(folder: String?, agent: AgentPaneLastPicks.Pick?) -> [String: Any] {
        var reply: [String: Any] = [:]
        if let folder { reply["cloudStarted"] = folder }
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
    /// The page's host is another machine's: it never becomes this Mac's prewarmed spare.
    @ObservationIgnored public var neverPooled = false
    /// Its page was closed (``AgentPaneView/close()``): it is no longer a live page (``AgentPageLiveness``).
    @ObservationIgnored public internal(set) var pageClosed = false
    /// When this tab's page got each step of opening (``AgentPageStamps``), reported by `agent.chat.perf` as `page_stamps`.
    public var pageStamps = AgentPageStamps()
    /// What a new chat inherits from the tab it was opened from.
    @ObservationIgnored private(set) var seed: AgentPaneSeedSource?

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
    @ObservationIgnored public var onIMessage: (@MainActor (AgentPaneIMessageAction) async -> [String: Any])?
    /// Asks the user to confirm a config option that is not free (the view's native sheet).
    @ObservationIgnored public var onConfirmMode: (@MainActor (_ asked: AgentPaneModeConfirmation, _ answer: @escaping @MainActor (Bool) -> Void) -> Void)?

    /// Asks the user to enable a folder harness profile (the view's native Enable harness sheet).
    @ObservationIgnored public var onConfirmHarness: (@MainActor (_ prompt: AgentPaneHarnessEnablePrompt, _ answer: @escaping @MainActor (Bool) -> Void) -> Void)?

    /// Cmd-T adopted this prewarmed New Tab page: `page` is its tab's context. A page that already
    /// became a chat keeps it.
    /// User input reached the page (``hostTouch`` marks it first) or it ran any op beyond boot.
    /// A touched page is never recycled into the prewarm pool.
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

    /// A tab bound to `session` adopted this prewarmed, connected New Tab page, as if its handshake
    /// named the session. The pane keeps its cover until the page draws the chat. False, changing
    /// nothing, unless the page is an untouched, connected New Tab page.
    @discardableResult
    public func adoptSpareSession(_ session: String) -> Bool {
        guard sessionId == nil, newTab != nil, hasHandshake, !userTouched, !remoteChat, !neverPooled else { return false }
        sessionId = session
        transport.sessions.add(session)
        newTab = nil
        // The spare's start folder was no tab's; the chat's folder comes with its session.
        handshakeCwd = nil
        (hasPainted, paintedFromKeptTail, paintedSettled, pageReportedPaint) = (false, false, false, false)
        // The chat's open starts here: the page's own load and connection ran before any tab asked.
        openWaits = AgentPaneOpenWaits()
        return true
    }

    /// A new workspace's first tab, made before the store named it a New Tab page: a chat with no
    /// session becomes the page; one with a session keeps it.
    public func becomeNewTab(_ page: AgentPaneNewTab) {
        guard sessionId == nil else { return }
        newTab = page
    }
    /// The reply for one page request.
    public func respond(to request: AgentPaneRequest, userGesture: Bool = false) async -> [String: Any] {
        switch request {
        // Boot traffic, and a request the host refused (it changed nothing), leave it untouched.
        case .ready, .reconnect, .uiPointerReport, .framePacing, .renderRate, .checkpointAvailability, .commandAvailability, .composerFilled, .painted, .renderFailed, .launchSettle, .inputEchoed, .clientReady, .newTabInputReady, .newTabContext, .newTabCloudPick, .newTabWarm, .unsupported,
             .transportOpen, .transportSend, .transportClose, .transportAck, .transportGesture, .transportGestureRelease, .chatsPage, .quickFloatingState, .quickContext,
             .tabRowTools, .tabRowToolsSet, .tabRowToolsOpenMenu, .sessionInfo, .sessionInfoOverlays, .sessionInfoPinch, .hostGlass, .toastAvoidance, .toast, .projectIcon, .completeFolder, .agentAvatar, .miniSubject, .chiefFace, .harnessSymbol, .attachmentSourceIcon, .environment(.list), .cloudMachine(.list), .cloudMachine(.freshList), .cloudMachine(.recoveryList), .cloudMachine(.prewarm),
             .sandboxState, .subagentShown, .dictationSources: break
        // The composer, header, project notice and New Tab list read their state on mount: boot traffic.
        case .dictation(.recordAudio), .tabState, .projectInstructions, .listProjects, .gitHub(.status), .gitHub(.repos): break
        // Every page reads tip records on mount; counting that as a touch made every page cold.
        case .featureTips(.read): break
        // A claim (may this install see the tip) and a tip's X change only app records, nothing the page
        // keeps, so they are not touches; counting them evicted every closed New Tab page from the
        // spare pool. `used` still touches: the page holds that pick.
        case .featureTips(.claim), .featureTips(.keep(id: _, state: "closed")): break
        case .reply(let reply) where reply.isPassive: break
        case .cloudReservation: break
        case .cloudEnvironment(let request) where request.action != "update": break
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
        case .painted(let fromKeptTail, let settled, let copy, let live, let newTabDrawn):
            // A context arrives before the lazy screen: never release or capture the preserved composer
            // on that empty frame; the page reports again after mount.
            if newTab != nil, newTabDrawn == false { return AgentPaneReply.success() }
            AgentPaneLaunchTimings.shared.mark(newTab != nil ? "agent_pane.newtab_painted" : "agent_pane.painted")
            if newTab == nil { pageStamps.mark("first_frame") }
            if settled, newTab == nil { AgentPaneLaunchTimings.shared.mark("agent_pane.painted_settled") }
            // The live page drew the chat (not the saved copy): the relaunch bench's `page_painted_ms`.
            if !copy, newTab == nil { AgentPaneLaunchTimings.shared.mark("agent_pane.page_painted") }
            // The first report only, before `markPainted`: what that frame drew decides whether the page fades in.
            if !hasPainted {
                paintedFromKeptTail = fromKeptTail
                paintedSettled = settled
                pageReportedPaint = true
            }
            markPainted()
            onPaintReport?()
            let reloadWaiters = reloadPaintWaiters
            for waiter in reloadWaiters { waiter(fromKeptTail || settled) }
            // The live chat is on screen (settled view, or a first open's attach answered): a remote
            // chat's `agent.chat.live_paint`, once per chat.
            if settled || live, let events = machineLink?.events { livePaintedSession = events.livePainted(session: sessionId, last: livePaintedSession) }
            return AgentPaneReply.success()
        case .openTab(let request): return request.open(in: self)
        case .runAttach(let request): return await request.attach(in: self)
        case .invalidRunAttach: return AgentPaneRunAttach.invalidReply
        case .typeAhead(let text): return AgentPaneOpenTab.typeAhead(text, in: self)
        case .touched: return AgentPaneReply.success()
        // A chat on another machine runs its commands there, never on this Mac.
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
        case .newTabCloudPick: return AgentPaneReply.success(remoteChat ? [:] : Self.cloudPickReply(folder: cloudPick(), agent: cloudAgentPick()))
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
        case .runAction(let id, let session, let environment, let handoff, let app, let repo, let returnTo, let org, let mode, let queued, let hasDraft, let sessions, let priority):
            return runAction(id, session: session, environment: environment, handoff: handoff, app: app, repo: repo, returnTo: returnTo, org: org,
                             mode: mode, queued: queued, hasDraft: hasDraft, sessions: sessions, priority: priority)
        case .editorsList: return onEditorsList.map { AgentPaneReply.success($0()) } ?? Self.unsupported("editors.list")
        case .jump(let target, let id): guard newTab != nil, let onJump else { return Self.unsupported("tab.jump") }; onJump(target, id); return AgentPaneReply.success()
        case .chooseFolder where remoteChat: return Self.unsupported("workspace.chooseFolder")
        case .chooseFolder: return await chooseFolder()
        case .chooseChatFolder: return await chooseChatFolder()
        case .shareMachineWithMe: return await shareMachineWithMe(userGesture: userGesture)
        case .shareOp(let op, let session): return await shareOp(op, session: session, userGesture: userGesture)
        // The panel picks this Mac's files: never for a chat on another machine.
        case .chooseAttachments where remoteChat: return Self.unsupported("chat.attach.choose")
        case .chooseAttachments: return await chooseAttachments()
        // Nor the paths of files dropped or pasted from this Mac. A remote page reads
        // `remoteChat == false` before its handshake, so refuse it too.
        case .attachDropped where remoteChat || !hasHandshake: return Self.unsupported("chat.attach.dropped")
        case .attachDropped(let kind, let names, let gestureAt): return await attachDropped(kind, names: names, gestureAt: gestureAt)
        // A remote chat, or a page before its handshake, gets only the pasteboard's claim, never this Mac's file metadata.
        case .attachSource(let kind, let names, let gestureAt): return await attachSource(kind, names: names, gestureAt: gestureAt)
        case .attachExternal: return await takeExternalAttachments()
        case .attachmentSourceIcon(let bundleId):
            return AgentPaneReply.success(sourceIcons.dataURL(bundleId).map { ["src": $0] } ?? [:])
        // A GitHub repository with no folder (`github:owner/name`): only a Cloud start clones one (``AgentPaneCloudStart/repository``).
        case .useFolder(let cwd, _) where AgentPaneGitHubFolder.isRepository(cwd):
            return AgentPaneReply.failure(code: AgentPaneGitHubFolder.cloudOnlyReason, message: Self.gitHubFolderCloudOnlyMessage)
        case .useFolder(let cwd, let confirm) where remoteChat:
            // A folder of that machine: its store and acpmux answer; this Mac's disk is never read.
            guard cwd.hasPrefix("/") else { return Self.transportFailure(.pathInvalid) }
            return await startFolders.useRemote(cwd, confirm: confirm, transport: transport)
        case .useFolder(let cwd, let confirm):
            let pick = beginPick()
            return await notePicked(pick, startFolders.use(cwd, confirm: confirm, transport: transport))
        case .browseProject where remoteChat: return Self.unsupported("project.browse")
        case .listProjects(let query) where remoteChat:
            // `machine`: the folders are the chat machine's; a pick goes through `workspace.useFolder`.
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
            // A chat on another machine: its folders are there, and this Mac's disk is never read.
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
        // A start's question in its card: only this pane's, and a yes only on the person's own click.
        case .cloudAnswerStart(let answer):
            guard cloudAsks.declines(answer) || transport.gestures.consumeAnswerClick() else { return Self.transportFailure(.gestureRequired) }
            return cloudAsks.answer(answer) ? AgentPaneReply.success() : AgentPaneReply.failure(code: "cloud_ask_gone", message: "cloud_ask_gone")
        case .sandboxState(let wait):
            return await sandboxRuns.state(wait: wait)
        case .cloudHandoffTurn(let session):
            // Only this pane's own remote chat: its chat or the one it is starting. A pane with no chat yet
            // is held to the first session it asks for.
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
            // Consume the Cloud-pick gesture before the await so concurrent calls cannot both authorize a paid reservation.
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
            // The person's own click, or a posted click when a managed profile forces "Computer use can act
            // as me" (``AgentPaneActAsMe/managedCovers``).
            if request.action == "update" || request.action == "create", !transport.gestures.consume(),
               !transport.gestures.consumePosted(for: "cloud.environment.\(request.action)") {
                return Self.transportFailure(.gestureRequired)
            }
            return await onCloudEnvironment(request)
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
            // A Cloud snapshot plus a durable sibling chat: only the person's click starts one.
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
            // A checkpoint needs no click (the setting is consent); a rewind replaces the machine, so it needs one.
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
        case .paneAction, .moveToMachine, .diffTurn, .diffPatch, .preview, .setQuickActions, .tabState, .tabRowTools, .tabRowToolsSet, .tabRowToolsOpenMenu, .customizationsMenu, .sessionInfo, .sessionInfoOverlays, .sessionInfoPinch, .hostGlass, .toastAvoidance, .toast, .copyText, .sideChat, .subagentBack, .subagentPane, .subagentShown, .processTerminal, .chatTab, .offerOpen, .asksOpen, .asksAnswer, .newChatHere: return await respondToHeader(request)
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
            // It posts keys into the frontmost app: only for the person's own fresh click on the mic
            // (``AgentPaneUserGestures/answerWindow``), spent once. Not `userGesture` (counts posted clicks)
            // nor the generic credit (any key press leaves it, so page script could spend it).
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
            // A native drop on another machine names a host-side path token instead of streaming bytes:
            // consume it before the staged uploader, which rejects unknown tokens.
            switch stage {
            case .begin(let name, _, let batchToken?, _)
                where AgentPaneDroppedPaths.isPutToken(batchToken):
                return await putDropped(token: batchToken, name: name)
            case .cancel(let token) where AgentPaneDroppedPaths.isPutToken(token):
                return cancelDroppedPut(token)
            default:
                break
            }
            // A chat with no session yet stages too. Refusing it as unsupported made the page think the
            // host could not stream, so long recordings failed.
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
    /// switches over when you're in cloud"): its host becomes the Cloud machine's, and its next handshake
    /// starts the chat there from `seed`. Only the connection goes (``AgentPaneView/rehome(onto:seed:)``).
    func rehome(onto host: any AgentPaneHostProviding, seed: AgentPaneSeedSource?) {
        self.host = host
        self.seed = seed
        if sessionId != nil { droppedPaths.clearForSessionChange() }
        sessionId = nil
        newTab = nil
        (remoteChat, neverPooled, miniUnreachable) = (true, true, true)
        handshakeCwd = nil
        // The start's hold kept this pane from starting a chat here; now the page's own `session/new`
        // starts the Cloud chat on its new host, so the hold ends.
        transport.replacements.endSandbox()
    }

    /// The page's chat became session `id` (it started, or the quick panel moved it); no longer a new tab page.
    func adoptSession(_ id: String) {
        guard id != sessionId else { return }
        if sessionId != nil { droppedPaths.clearForSessionChange() }
        sessionId = id
        // The reservation stays this pane's only for the empty chat it was made for; otherwise the page releases it.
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
