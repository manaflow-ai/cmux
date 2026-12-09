import CmuxNextWakeups
public import Foundation
public import Observation

// Main-actor mirror records. Each record is a small @Observable final class
// with stable identity (durable ids), patched in place: a field is assigned
// only when its value changed, so Observation invalidates exactly the views
// that read it. A resync after a reconnect or daemon restart updates the same
// objects; numeric handles are refreshed on every snapshot.
//
// Focus, hover, drag, and scroll are not here: the daemon's `active*` fields
// are shared compatibility defaults, and user focus is client-local.

@Observable @MainActor
public final class TabModel: Identifiable {
    public let id: String
    public internal(set) var surface: SurfaceID
    public internal(set) var terminalID: TerminalID?
    public internal(set) var terminalIncarnation: TerminalIncarnation?
    /// Public terminal id (`term_…`) used by `attach-identity-v1`.
    public internal(set) var terminalResourceID: ResourceID?
    public internal(set) var kind: TabKind { didSet { refreshUnread() } }
    public internal(set) var name: String?
    /// The title's text as the daemon split it: a terminal's without its leading status glyphs, a page's as is
    /// (plans/cmux-next/main-thread-scheduling.md, D2). Assigned only when the words change. There is no raw title
    /// here: a spinner frame changes nothing the app holds, and the daemon does not send it.
    public internal(set) var titleText: String
    /// What a terminal title's leading glyph said (a spinner: working); nil for none.
    public internal(set) var titleActivity: TerminalTitle.Activity?
    public internal(set) var size: CellSize?
    public internal(set) var dead: Bool
    /// Whether the terminal's shell runs (R41); nil for browsers and older daemons.
    public internal(set) var terminalState: TerminalTabState?
    /// How a dead terminal ended (R41): the banner names this reason.
    public internal(set) var end: TerminalTabEnd?
    /// A kept tab's keep-layout record (`end-terminals-keep-layout-v1`): its terminal ended at
    /// Quit's End Sessions, Keep Layout and this launch restarts it.
    public internal(set) var relaunch: TabRelaunch?
    public internal(set) var notification: TabNotification? { didSet { refreshUnread() } }
    public internal(set) var url: String?
    public internal(set) var pinned: Bool
    /// The page a pinned browser tab was pinned on (Back to Pinned Page).
    public internal(set) var pinnedURL: String?
    /// The daemon's cwd, else the folder the shell last reported to this
    /// app's surface (`noteTerminalDirectory`): the pinned daemon clears its
    /// own on a `kitty-shell-cwd://` report.
    public internal(set) var cwd: String?
    public internal(set) var gitBranch: String?
    public internal(set) var gitDetached: Bool
    public internal(set) var browserEngine: String?
    /// A frontend browser tab's browser profile (`frontend-browser-tab-profile-v1` moves it in place).
    public internal(set) var browserProfileID: String?
    public internal(set) var faviconURL: String?
    public internal(set) var isFrontendOwned: Bool
    public internal(set) var tabGroup: TabGroupID?
    public internal(set) var agent: AgentStatus?
    /// ``agent``'s state alone, written only when it changes: a reader that needs only the state
    /// (the backdrop's agent glow) is not told of every hook report's time or prompt.
    public private(set) var agentState: AgentState?
    /// What the tab's agent is touching now; nil when it is not acting (`agent-presence-v1`).
    public internal(set) var presence: AgentPresence?
    /// Browser page zoom or terminal font scale saved on the tab record;
    /// nil = 1 (daemon state resources).
    public internal(set) var zoom: Double?
    /// The icon the user set on the tab record (`tab.update {icon}`; the shared icon
    /// wire string: one emoji or an SF Symbol name). Nil shows the tab kind's icon.
    public internal(set) var userIcon: String?
    /// The device a browser tab emulates, as the daemon resolved it
    /// (`extra.emulation`, browser-devices-v1); the engine applies it as is.
    public internal(set) var emulation: JSONValue?
    /// Marked unread by hand (Mark Tab Unread, `tab-mark-unread-v1`): a flag on the tab record
    /// in the daemon, apart from ``notification``. Every client shows it; a client clears it
    /// when the person views the tab. This client's own write shows at once
    /// (``expectMarkedUnread(_:)``) and the record's echo confirms it.
    public private(set) var markedUnread = false { didSet { refreshUnread() } }
    /// The mark as the daemon's tab record says it.
    @ObservationIgnored private var recordMarkedUnread = false
    /// A mark or clear this client sent that the record has not echoed yet.
    @ObservationIgnored private var pendingMarkedUnread: Bool?
    /// Monotonic sequence of local `markedUnread` writes so rapid toggles never let an older
    /// response or unrelated `applyState` clobber a newer toggle.
    @ObservationIgnored private var markedUnreadWriteSeq: UInt64 = 0
    @ObservationIgnored private var pendingMarkedUnreadSeq: UInt64 = 0
    /// True while ``TabReads`` is driving `pendingMarkedUnread` to the daemon.
    @ObservationIgnored private var markedUnreadWriteInFlight = false
    /// The value ``TabReads``'s writer is sending now (nil between sends).
    @ObservationIgnored private var sendingMarkedUnread: Bool?

    /// Shows `marked` now, before the daemon's `tab.update` answers: the
    /// round trip (hundreds of ms on a busy daemon) is never on the visible
    /// path of Mark Tab Read/Unread. The record's echo of `marked` settles it.
    @discardableResult
    public func expectMarkedUnread(_ marked: Bool) -> UInt64 {
        markedUnreadWriteSeq &+= 1
        pendingMarkedUnread = marked
        pendingMarkedUnreadSeq = markedUnreadWriteSeq
        publishMarkedUnread()
        return markedUnreadWriteSeq
    }

    /// Whether this client's write of `marked` still waits for the record's echo (``TabReads``).
    public func expectsMarkedUnread(_ marked: Bool) -> Bool { pendingMarkedUnread == marked }

    /// Current pending `(marked, seq)` for ``TabReads``'s serialized per-tab writer.
    public var currentPendingMarkedUnread: (marked: Bool, seq: UInt64)? {
        pendingMarkedUnread.map { ($0, pendingMarkedUnreadSeq) }
    }

    /// Marks `seq` in flight so an unrelated `applyState` carrying the pre-toggle value cannot settle it early.
    public func beginMarkedUnreadWrite(seq: UInt64) {
        if pendingMarkedUnreadSeq == seq { markedUnreadWriteInFlight = true }
    }

    /// ``TabReads``'s writer sends `marked` now, or (nil) its send ended.
    public func noteMarkedUnreadSending(_ marked: Bool?) { sendingMarkedUnread = marked }

    /// Marks `seq` answered by the daemon; settles `pendingMarkedUnread` when the record already echoes it.
    public func finishMarkedUnreadWrite(seq: UInt64) {
        guard pendingMarkedUnreadSeq == seq else { return }
        markedUnreadWriteInFlight = false
        sendingMarkedUnread = nil
        if pendingMarkedUnread == recordMarkedUnread { pendingMarkedUnread = nil }
    }

    /// Rolls back ``expectMarkedUnread(_:)`` when the write of `marked`
    /// failed. A newer pending value (a second toggle) stays.
    public func dropExpectedMarkedUnread(_ marked: Bool, seq: UInt64? = nil) {
        guard pendingMarkedUnread == marked, seq == nil || pendingMarkedUnreadSeq == seq else { return }
        rollbacks.rolledBack("marked-unread", tab: id)
        holdKeyReads()
        pendingMarkedUnread = nil
        markedUnreadWriteInFlight = false
        sendingMarkedUnread = nil
        publishMarkedUnread()
    }

    /// An agent needs the person to act in this tab (log in, confirm, approve, pick):
    /// `tab.update {attention}`, tab-attention-v1. It shows as the tab's unread dot and the
    /// workspace row's dot like ``markedUnread``, but viewing the tab keeps it: the agent's clear,
    /// a browser tab's navigation to another page, or the tab's close drops it in the daemon.
    public private(set) var attention: TabAttention? { didSet { refreshUnread() } }
    @ObservationIgnored private var recordAttention: TabAttention?
    @ObservationIgnored private var pendingAttentionClear: TabAttention?

    /// Hide the request in the action's own turn. The returned token identifies this clear.
    public func expectAttentionClear() -> TabAttention? {
        guard let attention, let requestID = attention.requestID, TabAttention.validRequestID(requestID) else { return nil }
        pendingAttentionClear = attention
        self.attention = nil
        return attention
    }

    /// Whether this client's clear of `request` still waits for the record (``TabReads``).
    public func expectsAttentionClear(_ request: TabAttention) -> Bool { pendingAttentionClear == request }

    /// A failed old clear never restores over a newer request or a newer clear.
    public func dropExpectedAttentionClear(_ request: TabAttention) {
        guard pendingAttentionClear == request else { return }
        rollbacks.rolledBack("attention-clear", tab: id)
        pendingAttentionClear = nil
        attention = recordAttention
    }
    /// Client-local generation of the request whose ring the person hid. This never stores time.
    public var attentionRingHiddenThrough: UInt64?
    /// A local render identity changes when the owner request changes; TabAttention equality
    /// includes requestID, so identical reason/time replacements are still distinct.
    public private(set) var attentionGeneration: UInt64 = 0

    /// Counts the times ``markedUnread`` turned on: each new mark is a new unread, so a ring
    /// dismissed for an earlier mark shows again. Changes only with ``markedUnread``, which
    /// observers already follow.
    @ObservationIgnored public private(set) var markedUnreadGeneration: UInt64 = 0

    private func publishMarkedUnread() {
        let shown = pendingMarkedUnread ?? recordMarkedUnread
        guard markedUnread != shown else { return }
        if shown { markedUnreadGeneration &+= 1 }
        markedUnread = shown
    }
    /// The tab's fit as given (`extra.emulation.fit.value`: "16:9" or "1280", browser-fit-v1), nil for none.
    public var fitValue: String? { emulation?["mode"]?.stringValue == "fit" ? emulation?["fit"]?["value"]?.stringValue ?? "16:9" : nil }
    /// A browser tab's saved back URLs (oldest first) and forward URLs
    /// (nearest first).
    public internal(set) var backURLs: [String] = []
    public internal(set) var forwardURLs: [String] = []
    /// The terminal's OSC 9;4 progress as the daemon parses it, mounted or
    /// not (`TerminalSnapshot.extra.progress`).
    public internal(set) var progress: TerminalProgressReport?
    /// The terminal's OSC 7501 program status records (`extra.program_status`).
    public internal(set) var programStatus: [ProgramStatusRecord] = []
    /// When the terminal's running shell command started (`extra.busy.since_ms`: the daemon's
    /// OSC 133 C..D fact), nil at a prompt. How long it must run to show is the client's call.
    public internal(set) var commandSinceMs: UInt64?
    /// When the terminal's running shell command that took the terminal for interaction started (`extra.activity`
    /// `in_use`: htop, vim, a REPL). `commandSinceMs` leaves such a command out (it is never work in progress), but the
    /// close's question (`WindowRules.Reads.knownToAsk`) and every reader of `runningCommandSinceMs` must know it runs.
    public internal(set) var inUseSinceMs: UInt64?
    /// This clock's time when `commandSinceMs` arrived: another machine's daemon may run ahead.
    @ObservationIgnored public private(set) var commandSeenAt: Date?
    /// Bumped when `recheckCommand(after:)` fires: whoever read the command's age reads it again.
    public private(set) var commandRecheck = 0
    @ObservationIgnored private var commandTimer: DemandTimer?
    /// Since when the shell sits at its prompt (`extra.prompt.since_ms`: OSC 133 A until C), nil while
    /// a command runs and for a shell without integration.
    public internal(set) var promptSinceMs: UInt64?
    /// This clock's time when `promptSinceMs` arrived: another machine's daemon may run ahead.
    @ObservationIgnored public private(set) var promptSeenAt: Date?
    /// When the terminal last printed (`extra.last_output.at_ms`).
    public internal(set) var lastOutputMs: UInt64?
    /// This clock's time when `lastOutputMs` arrived: another machine's daemon may run ahead.
    @ObservationIgnored public private(set) var lastOutputSeenAt: Date?
    /// The terminal a remote-terminal tab references (on another session).
    public internal(set) var remote: RemoteTerminalRef?
    /// What a `.conversation` tab shows (`TabSnapshot.conversation`). Stored and observed: a
    /// chat picked in an open tab changes only this, and the control snapshot must hear it (cx-sy3w1).
    public internal(set) var conversation: ConversationTabRef? { didSet { refreshUnread() } }
    /// The app an app tab shows (`TabSnapshot.app`), observed like ``conversation``.
    public internal(set) var app: AppTabRef?
    /// Last snapshot, for fields the record does not surface. Views should
    /// read the typed fields; this one changes whenever any field does.
    @ObservationIgnored public private(set) var snapshot: TabSnapshot
    @ObservationIgnored private var observedCwd: String?
    public var displayTitle: String {
        if let name, !name.isEmpty { return name }
        return titleText
    }

    /// A live daemon terminal: a pty that is not dead and not a creation's stand-in (a provisional surface).
    public var isLiveTerminal: Bool { kind == .pty && !dead && !ProvisionalTab.isProvisional(surface: surface) }

    /// Whether the tab holds an unread notification. A notification this
    /// client read (``expectNotificationRead()``) shows read before the
    /// daemon's echo.
    public var hasUnread: Bool {
        guard let notification, notification.unread else { return false }
        return notification.notification != readingNotification
    }

    /// The notification this client acknowledged that the tree still shows
    /// unread (the ack's round trip). A newer notification is not covered.
    public private(set) var readingNotification: NotificationID? { didSet { refreshUnread() } }

    /// Shows the tab's unread notification read now, before the daemon's
    /// `ack-tab-notifications` answers. The tree's echo settles it.
    public func expectNotificationRead() {
        guard let notification, notification.unread else { return }
        readingNotification = notification.notification
    }

    /// This tab's optimistic indicator writes rolled back, against the native budget.
    @ObservationIgnored let rollbacks = IndicatorRollbackBudget()
    /// When keys may read this tab's dot again after a read of theirs rolled back (Leo, 2026-11-09:
    /// "when im typing in the composer the tab and workspace flicker"). Each key's read hid the dot
    /// at once; a refused one (a daemon that is not connected) brought it back a round trip later
    /// and the next key hid it again, so the tab's and the workspace row's dot blinked once per key.
    /// A rollback holds key reads off for ``keyReadBackoff`` (2 s, doubling to 30 s); the daemon's
    /// record changing the dot resets it. No marker id is cached: ids restart with the daemon.
    @ObservationIgnored private var keyReadsResumeAt: ContinuousClock.Instant?
    @ObservationIgnored private var keyReadBackoff: Duration = .seconds(2)
    /// The clock key reads are timed by; tests set it.
    @ObservationIgnored var keyReadClock: () -> ContinuousClock.Instant = { .now }

    /// Whether a key may read the tab's unread notification or Mark as Unread now.
    public func keyMayRead() -> Bool {
        keyReadsResumeAt.map { keyReadClock() >= $0 } ?? true
    }

    /// A read rolled back: keys wait before the next one, longer each time in a row.
    private func holdKeyReads() {
        keyReadsResumeAt = keyReadClock() + keyReadBackoff
        keyReadBackoff = min(keyReadBackoff * 2, .seconds(30))
    }

    /// The daemon's record changed the dot: the next key reads at once again.
    private func resumeKeyReads() {
        keyReadsResumeAt = nil
        keyReadBackoff = .seconds(2)
    }

    /// Rolls back ``expectNotificationRead()`` when the acknowledge failed.
    public func dropExpectedNotificationRead() {
        guard readingNotification != nil else { return }
        rollbacks.rolledBack("notification-read", tab: id)
        holdKeyReads()
        readingNotification = nil
    }

    /// The tree's notification marker arrived: a read or replaced
    /// notification settles a pending read.
    private func settleReadingNotification() {
        guard let reading = readingNotification else { return }
        if notification?.notification != reading || notification?.unread != true { readingNotification = nil }
    }

    /// What this tab adds to its pane's unread count (``UnreadTally``), as last counted.
    @ObservationIgnored private(set) var unreadMark: UnreadTally.Mark = .none
    /// The pane that counts this tab (the last one whose tabs held it).
    @ObservationIgnored weak var unreadPane: PaneModel?

    private func currentUnreadMark() -> UnreadTally.Mark {
        let chat = hasUnread && kind == .conversation ? conversation?.conversation : nil
        return UnreadTally.Mark(unread: hasUnread, conversation: chat, flagged: markedUnread || attention != nil)
    }

    /// A field the unread count reads changed: recounts the pane when what the tab adds changed.
    private func refreshUnread() {
        let mark = currentUnreadMark()
        guard mark != unreadMark else { return }
        unreadMark = mark
        unreadPane?.recountUnread()
    }

    /// Whether the tab shows as unread: an unread notification or the manual mark.
    /// Acknowledging reads only ``hasUnread``; this is for dots and badges.
    public var showsUnread: Bool { hasUnread || markedUnread || attention != nil }

    /// Public tab id (`tab_…`) on registry daemons. Stored and observed: a
    /// tab can get its id in a later snapshot of the same surface, and an
    /// observer that found no tab by this id must hear it.
    public internal(set) var resourceID: ResourceID?

    /// The acpmux session record of an agent chat tab (a conversation tab with an agent session
    /// source, `agent-session-tabs-v1`); nil for every other tab. Its host as this Mac names it now
    /// when its store is this Mac's own and it was saved under a former one (``formerLocalHosts``).
    public var agentSession: AgentSessionRef? {
        guard kind == .conversation, var record = conversation?.agentSession else { return nil }
        if let host = formerLocalHosts[record.host] { record.host = host }
        return record
    }
    /// Its store's ``DaemonStore/formerLocalHosts`` (written on a change only): observed, so a reader
    /// of ``agentSession`` hears ids read after the tree arrived.
    var formerLocalHosts: [String: String] = [:]

    /// The app an app tab shows (a frontend tab of an app workspace, `app-screens-v1`).
    public var appTab: AppTabRef? {
        kind == .browser ? app : nil
    }

    /// The page id of a page tab (a conversation tab with a page source, `page-tabs-v1`: the
    /// App Store, Settings); nil for every other tab.
    public var page: String? {
        kind == .conversation ? conversation?.page : nil
    }

    /// Home's docked chat page tab (`WorkspaceModel.homeDockPage`), where a Chief's turns post.
    public var isHomeDockPage: Bool { page == WorkspaceModel.homeDockPage }

    /// What a page tab shows (`page-tab-route-v1`); nil for none or any other tab.
    public var pageRoute: String? {
        kind == .conversation ? conversation?.route : nil
    }

    init(_ s: TabSnapshot) {
        id = Self.identity(s)
        snapshot = s
        resourceID = s.tabResourceID
        surface = s.surface
        terminalID = s.terminalID
        terminalIncarnation = s.terminalIncarnation
        terminalResourceID = s.terminalResourceID
        kind = s.kind
        name = s.name
        titleText = s.title
        titleActivity = s.titleActivity
        size = s.size
        dead = s.dead
        terminalState = s.terminalState
        end = s.end
        relaunch = s.relaunch
        notification = s.notification
        url = s.url
        pinned = s.pinned
        pinnedURL = s.pinnedURL
        cwd = s.cwd
        gitBranch = s.gitBranch
        gitDetached = s.gitDetached
        browserEngine = s.browserEngine
        browserProfileID = s.browserProfileID
        faviconURL = s.faviconURL
        isFrontendOwned = s.isFrontendOwned
        tabGroup = s.tabGroup
        remote = s.remote
        conversation = s.conversation
        app = s.app
        unreadMark = currentUnreadMark()
        #if DEBUG || CMUX_BENCH_HOOKS
        // A traced new terminal's tab reached the store (its `tab-added`, or a resync's snapshot).
        if NewTerminalTrace.shared.isArmed, let terminal = s.terminalID {
            NewTerminalTrace.shared.tabAdded(terminal: terminal.rawValue, surface: s.surface.rawValue,
                                             terminalResourceID: s.terminalResourceID?.rawValue)
        }
        #endif
    }

    static func identity(_ s: TabSnapshot) -> String {
        s.tabResourceID?.rawValue ?? s.terminalID.map { "terminal:\($0.rawValue)" } ?? "surface:\(s.surface.rawValue)"
    }

    func update(_ s: TabSnapshot) {
        guard s != snapshot else { return }
        snapshot = s
        if resourceID != s.tabResourceID { resourceID = s.tabResourceID }
        if surface != s.surface { surface = s.surface }
        if terminalID != s.terminalID { terminalID = s.terminalID }
        if terminalIncarnation != s.terminalIncarnation { terminalIncarnation = s.terminalIncarnation }
        if terminalResourceID != s.terminalResourceID { terminalResourceID = s.terminalResourceID }
        if kind != s.kind { kind = s.kind }
        if name != s.name { name = s.name }
        applyTitle(s.title, activity: s.titleActivity)
        if size != s.size { size = s.size }
        if dead != s.dead { dead = s.dead }
        if terminalState != s.terminalState { terminalState = s.terminalState }
        if end != s.end { end = s.end }
        if relaunch != s.relaunch { relaunch = s.relaunch }
        if notification != s.notification { notification = s.notification; resumeKeyReads() }
        settleReadingNotification()
        if url != s.url { url = s.url }
        if pinned != s.pinned { pinned = s.pinned }
        if pinnedURL != s.pinnedURL { pinnedURL = s.pinnedURL }
        refreshCwd()
        if gitBranch != s.gitBranch { gitBranch = s.gitBranch }
        if gitDetached != s.gitDetached { gitDetached = s.gitDetached }
        if browserEngine != s.browserEngine { browserEngine = s.browserEngine }
        if browserProfileID != s.browserProfileID { browserProfileID = s.browserProfileID }
        if faviconURL != s.faviconURL { faviconURL = s.faviconURL }
        if isFrontendOwned != s.isFrontendOwned { isFrontendOwned = s.isFrontendOwned }
        if tabGroup != s.tabGroup { tabGroup = s.tabGroup }
        if remote != s.remote { remote = s.remote }
        if conversation != s.conversation { conversation = s.conversation }
        if app != s.app { app = s.app }
        #if DEBUG || CMUX_BENCH_HOOKS
        // A provisional tab is patched in place when the daemon's real surface
        // and resource id arrive. Keep the trace's identity aliases current.
        if NewTerminalTrace.shared.isArmed, let terminal = s.terminalID {
            NewTerminalTrace.shared.tabAdded(terminal: terminal.rawValue, surface: s.surface.rawValue,
                                             terminalResourceID: s.terminalResourceID?.rawValue)
        }
        #endif
    }

    /// Lays the daemon's tab record and terminal progress over the record.
    func applyState(_ record: SessionStateMirror.TabRecord?, progress: TerminalProgressReport?, programStatus: [ProgramStatusRecord] = [],
                    commandSinceMs: UInt64? = nil, promptSinceMs: UInt64? = nil, lastOutputMs: UInt64? = nil,
                    inUseSinceMs: UInt64? = nil) {
        let record = record ?? SessionStateMirror.TabRecord()
        if zoom != record.zoom { zoom = record.zoom }
        if userIcon != record.icon { userIcon = record.icon }
        if emulation != record.emulation { emulation = record.emulation }
        if recordAttention != record.attention { attentionGeneration &+= 1 }
        recordAttention = record.attention
        if pendingAttentionClear != record.attention { pendingAttentionClear = nil }
        let shownAttention = pendingAttentionClear == nil ? record.attention : nil
        if attention != shownAttention { attention = shownAttention }
        let markChanged = recordMarkedUnread != record.markedUnread
        if markChanged { resumeKeyReads() }
        recordMarkedUnread = record.markedUnread
        // While a write is in flight, an unchanged record still carries the pre-toggle value and settles nothing. A record
        // that changes to the pending value settles it, unless the write being sent carries the other value (that older
        // write lands after and the newer pending value must still be sent). A daemon that never answers the write
        // otherwise keeps the pending value forever and hides every later mark of the record.
        if pendingMarkedUnread == record.markedUnread,
           !markedUnreadWriteInFlight || markChanged && (sendingMarkedUnread == nil || sendingMarkedUnread == record.markedUnread) {
            pendingMarkedUnread = nil
            markedUnreadWriteInFlight = false
            sendingMarkedUnread = nil
        }
        publishMarkedUnread()
        if backURLs != record.back { backURLs = record.back }
        if forwardURLs != record.forward { forwardURLs = record.forward }
        if self.progress != progress { self.progress = progress }
        if self.programStatus != programStatus { self.programStatus = programStatus }
        if self.commandSinceMs != commandSinceMs {
            commandSeenAt = commandSinceMs.map { _ in Date() }
            self.commandSinceMs = commandSinceMs
            commandTimer?.cancel()
        }
        if self.inUseSinceMs != inUseSinceMs { self.inUseSinceMs = inUseSinceMs }
        if self.promptSinceMs != promptSinceMs {
            promptSeenAt = promptSinceMs.map { _ in Date() }
            self.promptSinceMs = promptSinceMs
        }
        if self.lastOutputMs != lastOutputMs {
            lastOutputSeenAt = lastOutputMs.map { _ in Date() }
            self.lastOutputMs = lastOutputMs
        }
    }

    /// Reads the running command's age again after `delay`: one one-shot timer per running command,
    /// armed by the status mapping while the command is younger than its threshold.
    public func recheckCommand(after delay: Duration) {
        let timer = commandTimer ?? DemandTimer(owner: "tab.command-busy")
        commandTimer = timer
        // A replace, not scheduleIfIdle: a lowered threshold moves the deadline earlier.
        timer.schedule(after: delay) { @MainActor [weak self] in self?.commandRecheck += 1 }
    }

    /// Point updates from surface events (no full snapshot): the text and activity the daemon split.
    func setTitle(_ text: String, activity: TerminalTitle.Activity?) {
        applyTitle(text, activity: activity)
        snapshot.title = text
        snapshot.titleActivity = activity
    }

    /// Assigns the text and the activity, each only when it changed.
    private func applyTitle(_ text: String, activity: TerminalTitle.Activity?) {
        if titleText != text { titleText = text }
        if titleActivity != activity { titleActivity = activity }
    }

    func setSize(_ value: CellSize) {
        if size != value { size = value }
        snapshot.size = value
    }

    func setAgent(_ value: AgentStatus?) {
        if agent != value { agent = value }
        if agentState != value?.state { agentState = value?.state }
    }

    func setPresence(_ value: AgentPresence?) {
        if presence != value { presence = value }
    }

    func markDead() {
        if !dead { dead = true }
        snapshot.dead = true
    }

    func setPinned(_ value: Bool) {
        if pinned != value { pinned = value }
        snapshot.pinned = value
    }

    func setName(_ value: String?) {
        if name != value { name = value }
        snapshot.name = value
    }

    /// The folder the shell reported, already a path (`path(reported:)`).
    func setObservedCwd(_ value: String?) {
        guard observedCwd != value else { return }
        observedCwd = value
        refreshCwd()
    }

    /// The path of a folder the shell reported (OSC 7): a path, a `file://`
    /// URL, or a `kitty-shell-cwd://host/path` URL, whose path is raw (not
    /// percent-encoded).
    static func path(reported value: String) -> String? {
        var path: String? = value
        if value.hasPrefix("file://") {
            path = URL(string: value)?.path
        } else if value.hasPrefix("kitty-shell-cwd://") {
            let rest = value.dropFirst("kitty-shell-cwd://".count)
            let fromSlash = rest.drop { $0 != "/" }
            path = fromSlash.isEmpty ? nil : String(fromSlash)
        }
        // Only an absolute local path; a relative or `~` report says nothing usable.
        return path?.hasPrefix("/") == true ? path : nil
    }

    private func refreshCwd() {
        let value = snapshot.cwd ?? observedCwd
        if cwd != value { cwd = value }
    }
}
