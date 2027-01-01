#if os(iOS)
import CmuxAgentQuestion
import CmuxMobileArtifacts
import CmuxAgentBrands
import CmuxMobileDesign
import CmuxMobileDiff
import CmuxMobileMarkdown
import CmuxMobileModel
import CmuxMobileSupport
import CmuxSpinner
import SwiftUI
import UIKit

/// A workspace tab's composer stack at rest: its height and its bottom's distance from the
/// page's bottom (TabsKit rests it 8 pt above the toolbar capsule).
struct ChatRestingStack: Codable, Equatable {
    var height: CGFloat
    var bottomGap: CGFloat

    /// Before any tab measured its stack: the transcript's long-standing defaults (a 96 pt
    /// stack resting 80 pt above the page's bottom).
    static let fallback = ChatRestingStack(height: 96, bottomGap: 80)
}

/// The resting stack a tab placed last (`AgentChatSurface.lastRestingStack`): in memory while the
/// app runs, in defaults across launches.
///
/// A measurement never writes defaults. Every `UserDefaults` write posts
/// `didChangeNotification`, and SwiftUI's `@AppStorage` (the tabs screen's dotted `devswitch.*`
/// keys among them) invalidates its view on that notification. With horizontal tabs the pages
/// beside the active one are live, so two agent chats of one pane measured in the same update,
/// each with its own stack (one with a question card, one empty), and each wrote its own value
/// from `updateUIViewController`: every write re-ran the tabs screen, whose update measured both
/// chats again. The app spun at full CPU on a black screen until the watchdog killed it
/// (cmux#74455). The value is saved when the app goes to the background, and only when it
/// differs from the saved one.
@MainActor
final class RestingStackMemory {
    static let shared = RestingStackMemory(defaults: .standard, savingOnBackgroundOf: .default)
    static let defaultsKey = "cmux.chat.restingStack.v1"

    private let defaults: UserDefaults
    /// The value in defaults, as last read or written here.
    private var saved: ChatRestingStack?
    private(set) var value: ChatRestingStack?
    private var observer: (any NSObjectProtocol)?

    /// `center`: saves on its `didEnterBackgroundNotification` (nil: only `save()` writes).
    init(defaults: UserDefaults, savingOnBackgroundOf center: NotificationCenter? = nil) {
        self.defaults = defaults
        saved = defaults.data(forKey: Self.defaultsKey).flatMap { try? JSONDecoder().decode(ChatRestingStack.self, from: $0) }
        value = saved
        observer = center?.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                                       queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.save() }
        }
    }

    /// A page measured its stack: kept in memory only.
    func remember(_ stack: ChatRestingStack?) {
        value = stack
    }

    /// Writes the value to defaults when it differs from what they hold.
    func save() {
        guard value != saved else { return }
        saved = value
        defaults.set(value.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.defaultsKey)
    }
}

/// View state of one open agent chat, shared by its transcript and its
/// bottom stack. The pushed `AgentChatScreen` owns one; a workspace tab
/// (CmuxTabsKit) keeps one per tab so the transcript (the tab's page) and
/// the composer (the tab's accessory row above the toolbar) are separate
/// views that act as one screen.
@MainActor
@Observable
public final class AgentChatSurface {
    public var text = "" {
        didSet { if text != oldValue { onTextChange?(text) } }
    }
    /// Told when the draft changes: a workspace tab keeps it on disk (`ComposerDraftStore`).
    @ObservationIgnored public var onTextChange: (@MainActor (String) -> Void)?
    /// The transcript holds its rows as they are (the page is shown as a
    /// small card on the tab grid): streamed changes wait and apply in one
    /// reload when this goes back to false, or on `refreshHeldTranscript()`.
    public var holdsTranscript = false {
        // A release reloads with everything: nothing held is left to show.
        didSet { if !holdsTranscript { heldChangePending = false } }
    }
    /// The transcript's page is mounted beside the tab on screen and no part of it shows
    /// (`TabsKitContentContext.isOffScreen`): its list does not follow the stream change by change.
    /// The list does nothing there (no reload, no cell, no measure); the store goes on taking the
    /// stream and keeps its own window (`AgentChatStore.rests`). When this goes back to false (a
    /// swipe starts toward it, the dock opens, or its tab becomes the active one) the list takes in
    /// everything at once, in the same update, so the page's first frame is the chat as it is.
    /// A streaming chat in a tab beside the one on screen reloaded its list 20 times a second,
    /// drew its cells and measured its rows for nobody (Aziz's iPhone 16 Plus, 2026-12-08: 40 to
    /// 50% of a core with another chat on screen, thermal state serious ten minutes in).
    public var pageOffScreen = false {
        didSet {
            guard oldValue, !pageOffScreen else { return }
            pageShownAt = CACurrentMediaTime()
            // In this same update, before the page's next frame: it slides in as it is now.
            onPageShown?()
        }
    }
    /// When the page last came back from off screen: what its list takes in then is drawn where
    /// it rests, not risen to (`ChatTranscriptController.follow`).
    @ObservationIgnored private(set) var pageShownAt: CFTimeInterval = 0
    /// The transcript's list takes in what it skipped while off screen.
    @ObservationIgnored var onPageShown: (@MainActor () -> Void)?
    /// The grid card the held page zooms into, as a fraction of the page's width: the transcript's
    /// bottom inset follows that zoom (`TranscriptZoomHold`).
    @ObservationIgnored public var zoomCardScale: CGFloat?
    /// Bumped to apply what arrived while held, in one reload (the grid's
    /// card refresh, at most once a second after a change).
    private(set) var heldRefresh = 0
    public func refreshHeldTranscript() {
        heldChangePending = false
        heldRefresh &+= 1
    }
    /// A change arrived while held and is not shown yet.
    @ObservationIgnored public private(set) var heldChangePending = false
    /// Told once per held change (the grid schedules a refresh then, not on a timer).
    @ObservationIgnored public var onHeldChange: (@MainActor () -> Void)?
    func noteHeldChange() {
        guard !heldChangePending else { return }
        heldChangePending = true
        onHeldChange?()
    }
    public var attachments: [AgentAttachment] = []
    /// The transcript's scroll position. Writes that change nothing are
    /// dropped: SwiftUI writes the resolved position back through the
    /// binding, and an unconditional invalidation there can feed back into
    /// another scroll request without end (seen with live sessions).
    var position: ScrollPosition {
        get {
            access(keyPath: \.position)
            return storedPosition
        }
        set {
            guard newValue != storedPosition else { return }
            withMutation(keyPath: \.position) { storedPosition = newValue }
        }
    }
    @ObservationIgnored private var storedPosition = ScrollPosition(edge: .bottom)
    /// Whether the transcript follows its newest turn. The transcript sets it as it lays out,
    /// which can be inside SwiftUI's graph update (`ChatGraphUpdate`): the value is stored at
    /// once, so the same pass reads it, and SwiftUI is told when the update has ended. A write
    /// that changes nothing tells nobody.
    public internal(set) var following: Bool {
        get {
            access(keyPath: \.following)
            return storedFollowing
        }
        set {
            guard newValue != storedFollowing else { return }
            guard ChatGraphUpdate.isRunning else {
                withMutation(keyPath: \.following) { storedFollowing = newValue }
                return
            }
            storedFollowing = newValue
            ChatGraphUpdate.afterUpdate { [weak self] in self?.withMutation(keyPath: \.following) {} }
        }
    }
    @ObservationIgnored private var storedFollowing = true
    var showJump = false
    /// Jump to top was asked and holds while the store moves another page (`ChatTranscriptController.holdForTop`):
    /// the jump circle shows the wait.
    var topHolds = false
    var diffRoute: DiffRoute?
    /// Subagents, a subagent, checkpoints or the handoff, pushed over the chat.
    public var parityRoute: AgentParityRoute?
    /// The session's artifacts browser (a sheet).
    public var showArtifacts = false
    /// `/status`'s sheet while it is up.
    var showStatus = false
    /// The Copy rows' sheet (the Mac's AgentChatCopyActionCatalog).
    public var showCopyChoices = false
    /// Text and Width's sheet.
    public var showDisplaySettings = false
    /// The turn bar (Previous/Next Turn and bookmarked prompts) while it is up.
    public var turnNavigator: ChatTurnNavigator?

    /// Jump to Turn: opens the turn bar (Find in Chat's bar closes: they share the place).
    public func openTurnNavigator() {
        closeFind()
        if turnNavigator == nil { turnNavigator = ChatTurnNavigator() }
        composerFocused = false
    }
    /// The earlier prompt in Edit and Resend's sheet (nil: closed).
    var editingEarlier: EarlierPromptEdit?
    /// What the chat's workspace tab does with it (fork into a new tab); nil for a chat
    /// outside a workspace tab, which then offers neither `/fork` nor an earlier prompt's edit.
    public var tabActions: AgentChatTabActions?

    /// Edit and Resend on an earlier prompt: its sheet, when the chat can fork before it.
    func editEarlier(_ turn: AgentTurn, store: AgentChatStore) {
        guard tabActions != nil, let seq = store.editForkSeq(for: turn) else { return }
        composerFocused = false
        editingEarlier = EarlierPromptEdit(turnID: turn.id, throughSeq: seq, original: turn.prompt)
    }

    /// The pick held for the chat's next message (``HeldAgentPick``).
    private var heldPick: HeldAgentPick?
    /// The message that switches the chat is on its way: the composer keeps it until the fork took it.
    private(set) var switchingAgent = false

    /// The picker's other agents and what a pick of one does: before the first message it becomes
    /// the chat's agent (the first message starts it); in a started chat it is held, and the next
    /// message takes the chat there in this same tab, when the tab can (a pushed chat outside a
    /// workspace lists only its own).
    func agentSwitch(_ store: AgentChatStore) -> ChatAgentSwitch? {
        if store.newChatHarness != nil, !store.hasTurns {
            return ChatAgentSwitch(agents: store.harnessChoices) { [store] harness, model in
                store.setHarness(harness, model: model)
            }
        }
        guard let switchAgent = tabActions?.switchAgent else { return nil }
        // A pick made in the chat this tab showed before is not this one's.
        let held = heldPick.flatMap { $0.chatID == store.source.boundSessionID ? $0 : nil }
        return ChatAgentSwitch(
            agents: store.harnessChoices, held: held, switching: switchingAgent,
            pick: { [weak self, store] harness, model in
                guard let self, !switchingAgent, let agent = store.harnessChoices.first(where: { $0.id == harness }) else { return }
                heldPick = HeldAgentPick(chatID: store.source.boundSessionID, agent: agent, model: model, effort: store.effortOption?.currentValue)
            },
            drop: { [weak self] in if self?.switchingAgent == false { self?.heldPick = nil } },
            setEffort: { [weak self] level in if self?.switchingAgent == false { self?.heldPick?.effort = level } },
            send: { [weak self, store] attachments in
                guard let self, var held, !switchingAgent else { return }
                held.sending(at: .init(turn: store.turns.last?.id, running: store.turns.last?.status == .running))
                heldPick = held
                send(on: held, attachments: attachments, through: switchAgent)
            })
    }

    /// Sends the draft on `held`. The draft and the pick stay until the fork took the message, and
    /// stay after a refusal, as the Mac's composer keeps both.
    private func send(on held: HeldAgentPick, attachments sending: [AgentAttachment],
                      through switchAgent: @escaping @MainActor (AgentChatStart, String, String, [AgentAttachment]) async -> Bool) {
        let sent = text
        switchingAgent = true
        Task { @MainActor in
            defer { switchingAgent = false }
            guard await switchAgent(held.start, held.request, sent, sending) else { return }
            heldPick = nil
            // Typed meanwhile: that stays as the next draft.
            text = text.hasPrefix(sent) ? String(text.dropFirst(sent.count)) : text
            attachments.removeAll { own in sending.contains { $0.id == own.id } }
        }
    }

    /// Reads the Mac's agents into `store` while the chat shows (``AgentChatTabActions/agents``).
    func readAgents(into store: AgentChatStore) async {
        guard let agents = tabActions?.agents else { return }
        for await list in agents() where !list.isEmpty {
            if store.harnessChoices != list { store.harnessChoices = list }
        }
    }

    /// A cmux command typed in the composer (`/status`, `/fork`, `/continue [harness]`): run
    /// here; nil when it ran (or opened its screen), else the refusal to show (the draft stays).
    func run(_ command: CmuxSlashCommand, args: String, store: AgentChatStore) async -> String? {
        let canFork = tabActions != nil
        switch command {
        case .status:
            showStatus = true
            return nil
        case .fork:
            if let refusal = command.refusal(args: args, canFork: canFork, isRunning: store.isRunning, targets: nil) { return refusal }
            await tabActions?.fork()
            return nil
        case .continue:
            if let refusal = command.refusal(args: args, canFork: canFork, isRunning: store.isRunning, targets: nil) { return refusal }
            guard !args.isEmpty else {
                parityRoute = .handoff
                return nil
            }
            let targets: [AgentHandoffTarget]
            do {
                targets = try await store.source.handoffTargets()
            } catch {
                return UserFacingError.message(error)
            }
            if let refusal = command.refusal(args: args, canFork: canFork, isRunning: store.isRunning, targets: targets) { return refusal }
            guard let target = CmuxSlashCommand.target(args, in: targets) else { return nil }
            if let reason = target.unavailableReason { return reason }
            parityRoute = .handoffTo(target)
            return nil
        }
    }
    /// Find in Chat while its bar is up (nil: closed).
    public var find: AgentChatFind?
    /// Asks the find bar's field for the keyboard (it takes it when the bar opens).
    var findFieldFocused = false

    /// Find in Chat: opens the bar with its field focused (the composer gives the keyboard up).
    public func openFind() {
        turnNavigator = nil
        if find == nil { find = AgentChatFind() }
        composerFocused = false
        findFieldFocused = true
    }

    /// Done: the bar closes and the marks go.
    public func closeFind() {
        find = nil
        findFieldFocused = false
    }

    /// Scrolls the transcript to the find bar's current match: the top of the rendered block
    /// that holds it (a prompt bubble, or one paragraph, list, code card or table of an answer).
    func revealFindMatch() {
        guard let match = find?.currentMatch else { return }
        scroller?.revealFindBlock(match.block, position: match.position, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    public let artifacts = ArtifactsBrowserState()
    // DEBUG demo hooks for the parity screens (the screens act on them through their own paths).
    var demoCheckpointRestore: String?
    var demoConfirmRestore = 0
    var demoHandoffTarget: String?
    var demoHandoffFill: String?
    var demoHandoffStart = 0
    @ObservationIgnored private var lastDemoSerial = -1
    var replyInsteadOfPermission = false
    /// A permission arrived while the person was typing: the composer stays
    /// (the draft is a follow-up, not an answer) and the card offers the choices.
    var permissionDeferred = false
    /// Whether the permission bar is out of the composer's place.
    var permissionBarHidden: Bool { replyInsteadOfPermission || permissionDeferred }

    /// Brings the permission choices back in the composer's place.
    func showPermissionChoices() {
        replyInsteadOfPermission = false
        permissionDeferred = false
        composerFocused = false
    }
    /// Mirrors the composer's focus (the composer's `@FocusState` follows it).
    public var composerFocused = false

    /// Edit and Resend from a user bubble: the message goes into the composer to edit and
    /// is sent from there. Returns false, changing nothing, while the composer holds a
    /// draft (the bubble asks before replacing it).
    func editAndResend(_ turn: AgentTurn, store: AgentChatStore) -> Bool {
        guard let prompt = store.editAndResend(turn, draft: text) else { return false }
        loadForEditing(prompt, permissionPending: store.pendingPermission != nil)
        return true
    }

    /// Puts a message in the composer, focused. With permission choices up, the composer
    /// takes their place as a follow-up, as for a draft typed before the permission arrived,
    /// never as "Reply instead", which would answer the request (an open "Reply instead" ends).
    func loadForEditing(_ prompt: String, permissionPending: Bool) {
        text = prompt
        replyInsteadOfPermission = false
        if permissionPending { permissionDeferred = true }
        composerFocused = true
    }
    /// Screen y of the top of the floating bottom stack (tab mode). Not observed, as `stackMaxY`.
    @ObservationIgnored public internal(set) var bottomStackTop: CGFloat?
    /// The bottom stack's height and bottom edge in screen space, so a
    /// transcript whose stack is drawn elsewhere (a workspace tab) can place
    /// it from the keyboard layout guide in the keyboard's own animation.
    public internal(set) var stackHeight: CGFloat?
    /// Not observed: it changes in every frame the keyboard or a finger moves the stack, and SwiftUI
    /// updated the whole transcript for each one, on every live tab. The transcript hears it from
    /// `stackMoved`, and reads it only where the stack rests.
    @ObservationIgnored public internal(set) var stackMaxY: CGFloat? {
        didSet { if stackMaxY != oldValue { stackMoved?() } }
    }
    /// The stack's bottom edge moved (`stackMaxY`); set by the transcript.
    @ObservationIgnored var stackMoved: (() -> Void)?
    /// A workspace tab's composer stack at rest (the keyboard down), as its transcript placed it
    /// last. The tab's grid card and its page both place the newest turn from this one value
    /// (`restingTranscriptBottomInset`), so a card opens into its page without a jump.
    /// Set by the transcript as it lays out, like `following`: stored at once, and SwiftUI is told
    /// after its graph update when the write comes from inside one (`ChatGraphUpdate`).
    var restingStack: ChatRestingStack? {
        get {
            access(keyPath: \.restingStack)
            return storedRestingStack
        }
        set {
            guard newValue != storedRestingStack else { return }
            guard ChatGraphUpdate.isRunning else {
                withMutation(keyPath: \.restingStack) { storedRestingStack = newValue }
                return
            }
            storedRestingStack = newValue
            ChatGraphUpdate.afterUpdate { [weak self] in self?.withMutation(keyPath: \.restingStack) {} }
        }
    }
    @ObservationIgnored private var storedRestingStack: ChatRestingStack?
    /// The resting stack a tab placed last on this phone, for a tab whose own stack is not
    /// measured yet (not shown in this launch): every tab's resting composer is the same
    /// capsule over the same toolbar, so its card and its page's first frames use this. Kept
    /// in defaults (saved when the app leaves the foreground, never while a page measures), so a
    /// workspace opened on a terminal tab after a relaunch has it too (`RestingStackMemory`).
    static var lastRestingStack: ChatRestingStack? {
        get { RestingStackMemory.shared.value }
        set { RestingStackMemory.shared.remember(newValue) }
    }

    /// The resting stack this tab's card and page are placed from: its own, else the last one
    /// measured, else `ChatRestingStack.fallback`.
    var placementStack: ChatRestingStack { restingStack ?? Self.lastRestingStack ?? .fallback }

    /// The transcript's bottom content inset at rest: the space from the stack's top to the
    /// page's bottom, plus the transcript's gap above the stack. The live transcript's
    /// (`ChatTranscriptController.bottomInset`) and the grid card's (`AgentChatPreview`).
    public var restingTranscriptBottomInset: CGFloat {
        let stack = placementStack
        return max(0, stack.height + stack.bottomGap) + ChatTranscriptController.contentGap
    }
    /// The height the bottom stack may take: from where the dock puts its bottom (over the
    /// keyboard, or at its resting place) up to the transcript's header and, for the pushed
    /// chat, the dock host's top. The transcript sets it as it lays out, from the keyboard,
    /// the header and the resting place alone, so nothing the stack draws moves it. The stack
    /// offers the composer this less what shows over it, as a proposed height
    /// (`BottomStackColumn`); its slash-command list scrolls inside what that leaves over the card.
    var stackRoom: CGFloat?
    /// The live transcript's scroll view (jump to bottom, demos).
    @ObservationIgnored weak var scroller: (any ChatTranscriptScrolling)?
    /// The bottom stack's height as drawn, once per frame while it animates
    /// (the transcript's inset follows it in the same frame).
    @ObservationIgnored var stackHeightFrame: ((CGFloat) -> Void)?
    @ObservationIgnored var drawnStackHeight: CGFloat?
    /// Rows the person opened or closed (the transcript's cells are reused).
    let disclosures = ChatDisclosures()

    public init() {}

    struct DiffRoute: Identifiable, Hashable {
        let changes: DiffChangeSet
        let fileID: String?
        var id: String { changes.id + (fileID ?? "") }
    }

    /// Opens the edits this agent made in the loaded chat history (title menu
    /// "Agent edits"). Not the working tree: other changes on the Mac, and
    /// edits older than the loaded history, are not included.
    public func openAllChanges(of store: AgentChatStore) {
        guard let changes = Self.agentEdits(of: store) else { return }
        diffRoute = DiffRoute(changes: changes, fileID: nil)
    }

    /// Each file the agent edited, once, in first-edit order, built from every edit to it
    /// across the loaded turns; nil when there are none.
    static func agentEdits(of store: AgentChatStore) -> DiffChangeSet? {
        let files = AgentTurn.diffFiles(store.turns.flatMap(\.edits))
        guard !files.isEmpty else { return nil }
        return DiffChangeSet(id: "session", title: "Agent Edits", subtitle: "Edits in this chat", files: files)
    }

    /// Whether the chat has agent edits to open.
    public static func hasAgentEdits(_ store: AgentChatStore) -> Bool {
        store.hasAgentEdits
    }

    /// The jump circle was tapped while a jump to the top holds for the chat's first page: the hold ends.
    func cancelTopHold() {
        scroller?.cancelTopHold()
    }

    public func scrollToBottom(animated: Bool = true) {
        if let scroller {
            // The transcript resumes the follow itself, after laying out where the reader is.
            scroller.scrollTranscript(toTop: false, animated: animated)
            return
        }
        following = true
        if animated, !UIAccessibility.isReduceMotionEnabled {
            withAnimation(.smooth(duration: 0.35).unlessReduceMotion) { position.scrollTo(edge: .bottom) }
        } else {
            position.scrollTo(edge: .bottom)
        }
    }

    /// A prompt was sent from the composer: a reader scrolled up is brought to it with Jump to
    /// bottom's motion (the Mac's `scrollToBottomOnSend`, on by default); a following reader's
    /// transcript rises to it on the follow (I57).
    ///
    /// The message itself shows at once, before the Mac has it: it leaves the field and lands where
    /// it rests, the top of the view for one that starts a turn (`ChatSendMotion`; Aziz, 2026-12-11).
    func sentPrompt(_ sent: ChatSentPrompt? = nil) {
        // Room for its answer is kept under the turn it starts (`ChatTranscriptLayout.sentRow`).
        if let sent, sent.opensTurn { sentPromptID = sent.promptID }
        if let sent, let scroller {
            scroller.promptSent(sent)
            return
        }
        guard !following else { return }
        scrollToBottom()
    }

    /// The message the person sent last from this chat's composer, while the transcript keeps room
    /// under its turn (`ChatTranscriptList.keepSentRoom` clears it once a later turn starts).
    @ObservationIgnored var sentPromptID: String?

    /// The transcript as Markdown (Share transcript).
    public static func transcriptText(_ store: AgentChatStore) -> String {
        store.turns.map { "> \($0.prompt)\n\n\($0.answerMarkdown)" }.joined(separator: "\n\n---\n\n")
    }

    // MARK: Demo

    #if DEBUG
    /// DEBUG demo commands (`DemoDirector`) run through the same state the
    /// user's input changes.
    func run(_ command: DemoDirector.Command, store: AgentChatStore) {
        // Pushed screens stop updating under the one on top, so every chat
        // screen listens and the first to see a command runs it.
        let serial = DemoDirector.shared.serial
        guard serial != lastDemoSerial else { return }
        lastDemoSerial = serial
        switch command {
        case .chatSend(let prompt):
            Task {
                // Text goes into the composer without focusing it: a raised keyboard on a
                // fresh simulator shows the system's swipe-typing tip over the composer.
                // The composer expands because it has content.
                for character in prompt {
                    text.append(character)
                    try? await Task.sleep(for: .milliseconds(28))
                }
                try? await Task.sleep(for: .milliseconds(400))
                store.send(prompt: text)
                text = ""
            }
        case .chatScroll(let toTop):
            if let scroller {
                // The transcript sets the follow itself, after laying out where the reader is (I57).
                scroller.scrollTranscript(toTop: toTop, animated: true)
            } else {
                following = !toTop
                withAnimation(.smooth(duration: 0.9).unlessReduceMotion) { position.scrollTo(edge: toTop ? .top : .bottom) }
            }
        case .chatPermission(let kind):
            if let permission = store.pendingPermission,
               let option = permission.request.options.first(where: { $0.kind.rawValue == kind }) {
                withAnimation(.cmuxMobileSmooth.unlessReduceMotion) { store.respond(to: permission.request, option: option) }
            }
        case .chatOpenChanges, .chatOpenFirstFile:
            // The diff is awaited (cached, computing, or computed off the main thread), never run here.
            guard let turn = store.turns.last(where: \.hasEdits) else { break }
            let firstFile = command == .chatOpenFirstFile
            Task { @MainActor [weak self] in
                guard let changes = await store.diffs.changeSetReady(for: turn) else { return }
                if firstFile {
                    guard let file = changes.files.dropFirst().first ?? changes.files.first else { return }
                    self?.diffRoute = DiffRoute(changes: changes, fileID: file.id)
                } else {
                    self?.diffRoute = DiffRoute(changes: changes, fileID: nil)
                }
            }
        case .navigateBack:
            if diffRoute != nil { diffRoute = nil }
        case .chatOpenArtifacts:
            artifacts.path = []
            showArtifacts = true
        case .artifactsFilter(let name):
            if let filter = ArtifactFilter(rawValue: name) { withAnimation(.snappy.unlessReduceMotion) { artifacts.filter = filter } }
        case .artifactsLayout(let grid):
            artifacts.grid = grid
        case .artifactsOpen(let reference):
            let collected = SessionArtifacts.collect(turns: store.turns, subagents: store.subagents, cwd: store.summary.cwd,
                                                   limit: TerminalArtifact.heldLimit)
            if let artifact = collected.artifacts.first(where: { $0.reference == reference }) { artifacts.path = [artifact] }
        case .artifactsSource(let on):
            artifacts.showSource = on
        case .artifactsBack:
            if !artifacts.path.isEmpty { artifacts.path.removeLast() }
        case .artifactsClose:
            showArtifacts = false
        case .chatOpenParity(let route):
            switch route {
            case "subagents": parityRoute = .subagents
            case "checkpoints": parityRoute = .checkpoints
            case "handoff": parityRoute = .handoff
            default: parityRoute = store.subagents.first(where: { $0.name == route }).map { .subagent($0.id) }
            }
        case .parityClose:
            parityRoute = nil
        case .checkpointRestore(let id):
            demoCheckpointRestore = id
        case .checkpointConfirm:
            demoConfirmRestore += 1
        case .handoffPick(let id):
            demoHandoffTarget = id
        case .handoffFill(let reference):
            demoHandoffFill = reference
        case .handoffStart:
            demoHandoffStart += 1
        default:
            break
        }
    }
    #endif
}

/// SPEC 6: the agent chat. Transcript with follow mode and jump-to-bottom,
/// composer (or the permission action bar), toolbar title menu and actions.
public struct AgentChatScreen: View {
    let store: AgentChatStore
    @State private var surface = AgentChatSurface()

    public init(store: AgentChatStore) {
        self.store = store
    }

    /// A chat on a surface its host prepared (the DEBUG gallery's draft, attachments and open rows).
    init(store: AgentChatStore, surface: AgentChatSurface) {
        self.store = store
        _surface = State(initialValue: surface)
    }

    public var body: some View {
        // The transcript hosts the composer itself, docked to the keyboard
        // (ChatTranscriptController), instead of a SwiftUI safe-area inset.
        AgentChatTranscript(store: store, surface: surface, placement: .owned)
            .background(CmuxMobileChatBackdrop())
            // A failed send and the connection's line: the top toast, under the bar (a workspace
            // tab's chat shows them in the workspace's toast, `WorkspaceScreen`).
            .overlay(alignment: .top) { AgentChatPageNotice(store: store) }
            .navigationBarTitleDisplayMode(.inline)
            // The bar's title menu and More, from a snapshot of what they show (`MenuSnapshot`):
            // read here, the turns (every streamed token), the title and the status re-ran this
            // view, and SwiftUI re-hosts a bar's items on each run of the view that declares them,
            // so both menus were rebuilt, and re-laid out under the finger while open (Aziz,
            // 2026-12-18: menus make him "chase" their options).
            .background {
                let store = store
                let surface = surface
                MenuSnapshotHost(read: { AgentChatBarModel(store) }) { model, _ in
                    AgentChatBar(store: store, surface: surface, model: model)
                }
            }
    }
}

/// What the chat's bar shows (`AgentChatBar`): plain values the store keeps without a change per
/// streamed token.
struct AgentChatBarModel: Equatable {
    /// The status dot's color: running and waiting share one.
    enum Tone: Equatable { case busy, gone, idle }

    var title: String
    var agentName: String
    var workspaceTitle: String
    var tone: Tone
    var hasTurns: Bool
    var hasAgentEdits: Bool
    /// Stop Agent's: ``AgentChatStore/isRunningSteady``, so turns run back to back do not flip it.
    var isRunning: Bool
    var modes: [ACPMode]
    var currentModeID: String?

    @MainActor init(_ store: AgentChatStore) {
        title = store.displayTitle
        agentName = store.summary.agentName
        workspaceTitle = store.summary.workspaceTitle
        tone = switch store.summary.status {
        case .running, .waiting: .busy
        case .disconnected, .closed: .gone
        default: .idle
        }
        hasTurns = store.hasTurns
        hasAgentEdits = AgentChatSurface.hasAgentEdits(store)
        isRunning = store.isRunningSteady
        modes = store.modes
        currentModeID = store.currentModeID
    }
}

/// The pushed chat's bar: the title menu and More, drawn from `model` (`AgentChatScreen`).
struct AgentChatBar: View {
    let store: AgentChatStore
    let surface: AgentChatSurface
    let model: AgentChatBarModel

    var body: some View {
        Color.clear
            .accessibilityHidden(true)
            .toolbar { toolbar }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Menu {
                #if DEBUG
                let _ = MenuBuildProbe.built("chat.title")
                #endif
                Button("Files and Artifacts", systemImage: "folder") { surface.showArtifacts = true }
                Button("Agent Edits", systemImage: "plus.forwardslash.minus") { surface.openAllChanges(of: store) }
                    .disabled(!model.hasAgentEdits)
                AgentParityMenuItems(store: store, surface: surface)
                Button("Session Info", systemImage: "info.circle") { surface.parityRoute = .sessionInfo }
                Button("Copy…", systemImage: "doc.on.doc") { surface.showCopyChoices = true }
                Button("Find in Chat…", systemImage: "magnifyingglass") { surface.openFind() }
                    .disabled(!model.hasTurns)
                Button("Jump to Turn…", systemImage: "arrow.up.arrow.down") { surface.openTurnNavigator() }
                    .disabled(!model.hasTurns)
                Button("Text and Width…", systemImage: "textformat.size") { surface.showDisplaySettings = true }
                if !model.modes.isEmpty {
                    Section("Mode") {
                        Picker("Mode", selection: Binding(get: { model.currentModeID ?? "" }, set: { store.setMode($0) })) {
                            ForEach(model.modes) { Text($0.name).tag($0.id) }
                        }
                    }
                }
            } label: {
                VStack(spacing: 1) {
                    Text(model.title).font(.headline).lineLimit(1).truncationMode(.tail)
                        .contentTransition(.opacity)
                    HStack(spacing: 5) {
                        Circle().fill(statusColor).frame(width: 6, height: 6)
                        Text("\(model.agentName) · \(model.workspaceTitle)").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .foregroundStyle(.primary)
                .frame(maxWidth: 240)
            }
            .menuOrder(.fixed)
            .accessibilityLabel(Text("\(model.title), \(model.agentName) in \(model.workspaceTitle)"))
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            Menu {
                #if DEBUG
                let _ = MenuBuildProbe.built("chat.more")
                #endif
                Button("Files and Artifacts", systemImage: "folder") { surface.showArtifacts = true }
                // Built when chosen: a ShareLink took the whole transcript on every streamed token.
                Button("Share Transcript", systemImage: "square.and.arrow.up") { ChatShare.present(AgentChatSurface.transcriptText(store)) }
                Button("Stop Agent", systemImage: "stop.circle", role: .destructive) { store.cancel() }
                    .disabled(!model.isRunning)
            } label: {
                // A Label, not a sized Image: the bar hosts a native button whose touch area
                // covers the whole 44 pt glass circle (a custom label view was cut to 36 pt).
                Label("More", systemImage: "ellipsis")
            }
            .accessibilityLabel("More")
        }
    }

    private var statusColor: Color {
        switch model.tone {
        case .busy: .cmuxMobileWarning
        case .gone: Color(uiColor: .tertiaryLabel)
        case .idle: .cmuxMobileSuccess
        }
    }
}

/// The transcript of an agent chat (follow mode, jump detection, diff
/// pushes, demo commands). Pushed: under the system toolbar with the bottom
/// stack in its safe area inset. In a workspace tab: full screen under the
/// tab toolbar, with `topInset` / `bottomInset` for the chrome and
/// `leadingInset` / `trailingInset` for the screen's side bar.
public struct AgentChatTranscript: View {
    let store: AgentChatStore
    @Bindable var surface: AgentChatSurface
    var topInset: CGFloat?
    /// The screen's side safe-area insets in a workspace tab (iPhone Duo's vertical bar on one
    /// side; 0 elsewhere): the rows, the find bar and the jump button keep between them.
    var leadingInset: CGFloat = 0
    var trailingInset: CGFloat = 0
    /// The bottom edge of the chrome over the transcript when `topInset` adds spacing under it:
    /// where the scroll indicator starts (`ScrollIndicatorEdges`).
    var chromeBottom: CGFloat?
    var placement: ChatDockPlacement
    var onUserScroll: ((CGFloat) -> Void)?
    @State private var warningTrigger = 0
    /// The transcript is on screen (not left, nor under a page pushed over it).
    @State private var onScreen = false
    /// This view's part in ``AgentChatStore/reading``.
    @State private var reader = ChatReader()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.chatFaceHidden) private var faceHidden
    @Environment(\.chatPageAway) private var pageAway
    @AppStorage(DevSwitch.chatTelegram.key) private var chatTelegram = "off"
    /// A file the agent named (a link in an answer, a tool call's path, a diff's
    /// file), previewed full screen from the Mac.
    @State private var filePreview: FilePreviewRequest?
    #if DEBUG
    private let director = DemoDirector.shared
    #endif

    /// A workspace tab's transcript: full screen under the tab chrome, with
    /// `topInset` for the status bar. The tab's accessory draws the bottom
    /// stack; the transcript places itself above it from the keyboard
    /// layout guide and the stack's reported size. `bottomInset` is unused
    /// (kept for source compatibility). `chromeBottom`: the tab chrome's bottom edge, where the
    /// scroll indicator starts, when `topInset` adds spacing under it. `leadingInset` and
    /// `trailingInset` are the screen's side safe-area insets (`TabsKitContentContext`), each its
    /// own. `onUserScroll` receives finger travel while the user drags (positive = finger down).
    public init(store: AgentChatStore, surface: AgentChatSurface, topInset: CGFloat? = nil, bottomInset: CGFloat? = nil,
                chromeBottom: CGFloat? = nil, leadingInset: CGFloat = 0, trailingInset: CGFloat = 0,
                onUserScroll: ((CGFloat) -> Void)? = nil) {
        self.init(store: store, surface: surface, placement: .external, topInset: topInset, onUserScroll: onUserScroll)
        self.chromeBottom = chromeBottom
        self.leadingInset = leadingInset
        self.trailingInset = trailingInset
    }

    init(store: AgentChatStore, surface: AgentChatSurface, placement: ChatDockPlacement, topInset: CGFloat? = nil,
         onUserScroll: ((CGFloat) -> Void)? = nil) {
        self.store = store
        self.surface = surface
        self.placement = placement
        self.topInset = topInset
        self.onUserScroll = onUserScroll
    }

    /// Tells the store whether the person reads the chat in this view now.
    private func updateReading(onScreen: Bool) {
        reader.show(store, reading: ChatReader.reads(onScreen: onScreen, active: scenePhase == .active,
                                                     following: surface.following, faceHidden: faceHidden,
                                                     pageAway: pageAway, covered: covered))
    }

    /// A sheet or a full-screen preview this transcript presents covers it.
    private var covered: Bool {
        filePreview != nil || surface.showArtifacts || surface.showStatus || surface.showCopyChoices
            || surface.showDisplaySettings || surface.editingEarlier != nil
    }

    public var body: some View {
        // The chat in the light or dark style of the Mac's theme while it follows the Mac.
        transcript.cmuxMobileChatLookStyle(CmuxMobileChatLook.current)
    }

    /// The transcript's list: the collection view, or the Telegram-style list while the
    /// `chat.telegram` developer switch is on (builds with the Developer page only).
    @ViewBuilder
    private var transcriptList: some View {
        let surface = surface
        let openFile = openFile
        let configureRows: (ChatRowContext) -> Void = { context in
            context.openDiff = OpenDiffAction { changes, file in surface.diffRoute = AgentChatSurface.DiffRoute(changes: changes, fileID: file) }
            context.openFile = openFile
            context.attachmentLoader = AttachmentLoader(load: { [weak source = store.source] attachment in
                await source?.attachmentData(attachment)
            }, files: store.source.artifactSource)
        }
        let empty = AnyView(AgentChatEmptyState(store: store))
        let dock = placement == .owned ? AnyView(AgentChatBottomStack(store: store, surface: surface, bottomPadding: 0)) : nil
        // Both placements: the controller hosts the circle at a fixed
        // size, 4 pt above the stack's top (verify/jump-button.md).
        let jump = AnyView(AgentChatJumpButton(surface: surface))
        if chatTelegram == "on" {
            TGChatRepresentable(
                placement: placement, surface: surface, topInset: topInset, onUserScroll: onUserScroll,
                isEmpty: !store.hasTurns, store: store, configureRows: configureRows, empty: empty, dock: dock, jump: jump)
        } else {
            ChatTranscriptRepresentable(
                placement: placement, surface: surface, topInset: topInset, leadingInset: leadingInset,
                trailingInset: trailingInset, chromeBottom: chromeBottom, onUserScroll: onUserScroll,
                isEmpty: !store.hasTurns, store: store, configureRows: configureRows, empty: empty, dock: dock, jump: jump)
        }
    }

    private var transcript: some View {
        transcriptList
        // UIKit owns the safe areas and the keyboard (the controller docks
        // the stack to the keyboard layout guide).
        .ignoresSafeArea()
        // Find in Chat's bar, under the header (a tab's status bar inset, or the pushed bar).
        .overlay(alignment: .top) {
            if let find = surface.find {
                AgentChatFindBar(find: find, surface: surface, store: store)
                    .padding(.top, (topInset ?? 0) + 4)
                    .padding(.leading, leadingInset)
                    .padding(.trailing, trailingInset)
                    .transition(.opacity)
            } else if let navigator = surface.turnNavigator {
                ChatTurnBar(navigator: navigator, store: store, surface: surface)
                    .padding(.top, (topInset ?? 0) + 4)
                    .padding(.leading, leadingInset)
                    .padding(.trailing, trailingInset)
                    .transition(.opacity)
            }
        }
        // UIKit owns the native top edge and the workspace's iOS 26 gradient fallback.
        .navigationDestination(item: $surface.diffRoute) { route in
            Group {
                if let file = route.fileID {
                    DiffFileScreen(changeSet: route.changes, fileID: file)
                } else {
                    DiffChangesScreen(changeSet: route.changes)
                }
            }
            .environment(\.openSessionFile, openFile)
        }
        .filePreview($filePreview)
        .navigationDestination(item: $surface.parityRoute) { route in
            AgentParityDestination(route: route, store: store, surface: surface)
        }
        .sheet(isPresented: $surface.showArtifacts) {
            SessionArtifactsSheet(store: store, surface: surface)
        }
        .sheet(isPresented: $surface.showStatus) {
            SessionStatusSheet(store: store)
        }
        .sheet(isPresented: $surface.showCopyChoices) {
            ChatCopyChoicesSheet(store: store)
        }
        .sheet(isPresented: $surface.showDisplaySettings) {
            ChatDisplaySettingsSheet(summary: store.summary)
        }
        // The chat's bookmarks and pins, read once it shows; a chat that closes stops reading aloud.
        .task { store.showBookmarks() }
        // The Mac's agents for the picker of a started chat (an empty tab's picker reports them).
        .task { await surface.readAgents(into: store) }
        // The chat left the screen (not a page pushed over it, such as Session Info): what it
        // was reading stops.
        .onDisappear { if surface.parityRoute == nil { ChatReadAloud.shared.stopIfReading(chat: store.summary.id) } }
        // The person reads the chat while it shows, the app is active and the view is at its
        // newest row: the Mac hears it was seen (`AgentChatStore.reading`), as from its own page.
        .onAppear { onScreen = true; updateReading(onScreen: true) }
        .onDisappear { onScreen = false; updateReading(onScreen: false) }
        .onChange(of: scenePhase) { updateReading(onScreen: onScreen) }
        .onChange(of: surface.following) { updateReading(onScreen: onScreen) }
        .onChange(of: faceHidden) { updateReading(onScreen: onScreen) }
        .onChange(of: pageAway) { updateReading(onScreen: onScreen) }
        .onChange(of: covered) { updateReading(onScreen: onScreen) }
        // A chat that started here is rebuilt on its session's own store (StartOnSendAgentSource),
        // and a terminal's chat face can move to another session: the old store stops reading.
        .onChange(of: ObjectIdentifier(store)) { updateReading(onScreen: onScreen) }
        .sheet(item: $surface.editingEarlier) { edit in
            if let actions = surface.tabActions {
                EarlierPromptEditSheet(edit: edit, actions: actions)
            }
        }
        .cmuxMobileSensoryFeedback(.warning, trigger: warningTrigger)
        // A live ask buzzes, and so does one a reattach caught up on (raised while the link
        // was down); one that was already waiting when the chat opened does not.
        .onChange(of: store.pendingPermission?.request.id) { _, new in
            if new != nil, let record = store.pendingPermission, !store.wasOpenOnArrival(TurnRow.permission(record).id) { warningTrigger += 1 }
        }
        .onChange(of: store.pendingQuestion?.id) { _, new in
            if let new, !store.wasOpenOnArrival(TurnRow.question(new).id) { warningTrigger += 1 }
        }
        #if DEBUG
        .onChange(of: director.serial) {
            if let command = director.command { surface.run(command, store: store) }
        }
        #endif
    }
}

extension AgentChatTranscript {
    /// Reads the file from the Mac over the link (`artifactSource`: the `file`
    /// service, confined to the folders the Mac shares; relative paths resolve
    /// against the session's folder).
    var openFile: OpenFileAction {
        let source = store.source.artifactSource
        return OpenFileAction { path, line in
            filePreview = FilePreviewRequest(reference: path, source: source, line: line)
        }
    }
}

/// Centered in the space between the header and the composer: the title and the subtitle only,
/// no glyph above them (Aziz, I51: the terminal mark "doesn't fit here"). The host centers it on
/// the open area by its own height (``ChatEmptyStateFit``).
struct AgentChatEmptyState: View {
    let store: AgentChatStore

    var body: some View {
        if store.isLoadingHistory && !store.hasTurns || store.awaitsFirstPrompt {
            // An existing chat whose history is on its way, or a new one whose first message
            // (New Task's) is on its way: never the new-chat prompt.
            AgentChatLoadingState(store: store)
        } else if store.isNewChat {
            VStack(spacing: 12) {
                Text("What should \(store.summary.agentName) do?").font(.title3.weight(.semibold))
                Text("\(store.summary.workspaceTitle) on \(store.summary.macName)").font(.subheadline).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("agentChat.emptyState")
        }
    }
}

/// An existing chat's history is on its way and none is kept on this phone yet: a spinner
/// with what it waits for (the Mac's link, or its reply), in the empty state's place.
struct AgentChatLoadingState: View {
    let store: AgentChatStore

    static func text(_ store: AgentChatStore) -> String { store.loadingText }

    var body: some View {
        VStack(spacing: 12) {
            CmuxSpinner(role: .page)
            Text(Self.text(store))
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("agentChat.loadingHistory")
    }
}

/// The jump-to-bottom circle (SPEC 6.5): the arrow alone, whatever the agent is doing. The
/// transcript's own working row already shows a running turn, so a spinner badge on the circle
/// said it twice (Aziz, 2026-12-04: "Jump to bottom buttons should never have these spinners as
/// they're redundant").
struct AgentChatJumpButton: View {
    let surface: AgentChatSurface
    private let metrics = CmuxMobileTheme.standard.metrics

    var body: some View {
        ZStack {
            if surface.topHolds {
                // The reader asked for the chat's top and its first page is still coming: the wait shows here,
                // where the jump's own control is, and nothing covers the rows. A tap ends the wait.
                Button {
                    surface.cancelTopHold()
                } label: {
                    // placeholder-ok: the chat's first turns are not on this phone yet; nothing stands in for them
                    CmuxSpinner(role: .thinking)
                        .controlSize(.small)
                        .frame(width: metrics.smallCircle, height: metrics.smallCircle)
                        .background(Color.cmuxMobileBackground.opacity(0.72), in: .circle)
                        .cmuxMobileGlassEffect(.regular.tint(Color.cmuxMobileBackground.opacity(0.35)).interactive(), in: .circle)
                        .frame(width: metrics.glassButton, height: metrics.glassButton)
                        .contentShape(.circle)
                }
                .buttonStyle(.cmuxPressGlass)
                .transition(.scale(scale: 0.85).combined(with: .opacity))
                .accessibilityLabel("Jump to top")
                .accessibilityValue("Loading")
            } else if surface.showJump {
                Button {
                    surface.scrollToBottom()
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: metrics.smallCircle, height: metrics.smallCircle)
                        .background(Color.cmuxMobileBackground.opacity(0.72), in: .circle)
                        // A tinted glass disc, so transcript text under it never reads through the arrow.
                        .cmuxMobileGlassEffect(.regular.tint(Color.cmuxMobileBackground.opacity(0.35)).interactive(), in: .circle)
                        // The 36 pt disc in a 44 pt target.
                        .frame(width: metrics.glassButton, height: metrics.glassButton)
                        .contentShape(.circle)
                }
                // The interactive glass disc is the press; a wash here drew a square around it.
                .buttonStyle(.cmuxPressGlass)
                .transition(.scale(scale: 0.85).combined(with: .opacity))
                .accessibilityLabel("Jump to bottom")
            }
        }
        // The host's fixed size (`ChatTranscriptController.jumpHostSize`):
        // the circle appears in place, centered, from its first frame.
        .frame(width: metrics.glassButton, height: metrics.glassButton)
    }
}

/// The composer, or the permission action bar in its place (SPEC 6.9). The
/// jump-to-bottom circle (SPEC 6.5) is the transcript's
/// (`ChatTranscriptController`), so it never changes this stack's height.
public struct AgentChatBottomStack: View {
    let store: AgentChatStore
    @Bindable var surface: AgentChatSurface
    var bottomPadding: CGFloat = 8
    @State private var reportedHeight: CGFloat = 0
    /// The composer field's focus (a UITextView that follows it both ways).
    @State private var composerFocused = false

    public init(store: AgentChatStore, surface: AgentChatSurface) {
        self.store = store
        self.surface = surface
    }

    init(store: AgentChatStore, surface: AgentChatSurface, bottomPadding: CGFloat) {
        self.store = store
        self.surface = surface
        self.bottomPadding = bottomPadding
    }

    public var body: some View {
        VStack(spacing: 12) {
            // The composer is offered the stack's room less what shows over it, as a height
            // (`BottomStackColumn`); nothing the stack draws comes back into its own layout.
            BottomStackColumn(room: surface.stackRoom, spacing: 12) {
                // A failed send and the connection's line are the page's top toast
                // (``AgentChatStore/pageNotice``), never here: the composer keeps its height.
                if !store.queue.isEmpty {
                    QueuedPromptsView(store: store, text: $surface.text)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
                if let ask = store.pendingElevation {
                    // The sudo card (acpmux hub/elevation.rs) takes the composer's place until answered.
                    ElevationCard(ask: ask, agentName: store.summary.agentName, sending: store.sendingElevation) { password in
                        withAnimation(.cmuxMobileSmooth.unlessReduceMotion) { store.answerElevation(ask, password: password) }
                    }
                    // A new card is a new view: a password typed for one command never stays for the next.
                    .id(ask.id)
                    .padding(16)
                    .cmuxMobileGlassEffect(.regular, in: .rect(cornerRadius: 28, style: .continuous))
                    .padding(.horizontal, 12)
                    .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 16)), removal: .opacity))
                } else if let permission = store.pendingPermission, !surface.permissionBarHidden {
                    PermissionActionBar(request: permission.request, approvingOptionID: store.approvingOptionID) { option in
                        withAnimation(.cmuxMobileSmooth.unlessReduceMotion) { store.respond(to: permission.request, option: option) }
                    } replyInstead: {
                        withAnimation(.cmuxMobileSmooth.unlessReduceMotion) { surface.replyInsteadOfPermission = true }

                    }
                    .padding(12)
                    .cmuxMobileGlassEffect(.regular, in: .rect(cornerRadius: 28, style: .continuous))
                    .padding(.horizontal, 12)
                    .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 16)), removal: .opacity))
                } else {
                    let replying = store.pendingPermission != nil && surface.replyInsteadOfPermission
                    ChatComposer(store: store, text: $surface.text, attachments: $surface.attachments, focus: $composerFocused, collapsible: store.hasTurns,
                                 expandOnAppear: surface.replyInsteadOfPermission,
                                 placeholderOverride: replying ? "Tell \(store.summary.agentName) what to do instead" : nil,
                                 denyingPermission: replying,
                                 cmuxCommands: CmuxSlashCommand.allCases.filter { $0 != .fork || surface.tabActions != nil },
                                 runCmuxCommand: { [surface, store] command, args in
                                     await surface.run(command, args: args, store: store)
                                 },
                                 agentSwitch: surface.agentSwitch(store),
                                 fork: store.hasTurns ? surface.tabActions?.forkTo : nil)
                        .layoutValue(key: TakesStackRoom.self, value: true)
                        .transition(.opacity)
                }
            }
            // The transcript's bottom margin follows this top. The jump
            // button is not in this stack: counting it moved the margin,
            // which moved the distance, which toggled the button (a layout
            // loop that flickered and could hang after a tab zoom).
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { frame in
                surface.bottomStackTop = frame.minY
                // The height is a difference of window coordinates: a stack that only moves reads 93 and
                // 92.99999999999994 in turn. Taken as new heights, each step of a drag updated the chat and
                // sprang the composer (`reportedHeight`), so a rounding error is the same height.
                let height = frame.height, same = 0.01
                if surface.stackHeight.map({ abs($0 - height) > same }) ?? true { surface.stackHeight = height }
                if surface.stackMaxY != frame.maxY { surface.stackMaxY = frame.maxY }
                if abs(reportedHeight - height) > same || (reportedHeight == 0) != (height == 0) {
                    // Interpolated on the composer's spring (`.cmuxMobileSmooth`):
                    // the reporter below hands the transcript every frame.
                    let spring = Animation.cmuxMobileSmooth.unlessReduceMotion
                    if reportedHeight == 0 || store.placeBottomStackInstantly || spring == nil {
                        store.placeBottomStackInstantly = false
                        // Without an animation of its own, whatever the update around it animates:
                        // a page pushed or shown on an animation (a workspace page slid in again)
                        // made the reporter spring from its old height, and a chat on its newest
                        // row rode that spring 32 pt down and back after its rows had stood.
                        var still = Transaction()
                        still.disablesAnimations = true
                        withTransaction(still) { reportedHeight = frame.height }
                        // Not animated (the first height, an instant placement, or Reduce
                        // Motion), so `DrawnHeightReporter` gets no frame for it and its onAppear
                        // ran at 0: hand the height over here. Without it a tab's jump-to-bottom
                        // circle stayed on the dock guide's 96 pt default, 40 pt above a 56 pt
                        // composer, until some later animated change (CMUX-10).
                        if frame.height > 0 {
                            surface.drawnStackHeight = frame.height
                            surface.stackHeightFrame?(frame.height)
                        }
                    } else {
                        withAnimation(spring) { reportedHeight = frame.height }
                    }
                }
            }
            .modifier(DrawnHeightReporter(height: reportedHeight) { height in
                surface.drawnStackHeight = height
                surface.stackHeightFrame?(height)
            })
            // A pull down on the composer takes the keyboard with the finger: the transcript
            // controller gives this stack UIKit's interactive dismissal (`MobileComposerPull`).
            // A drag here used to drop the focus past 14 pt, and the keyboard hid on its own curve.
        }
        .padding(.bottom, bottomPadding)
        // History (the chat opening, a reattach) brings its open ask and queue in place.
        .animation(store.lastChangeWasReplay ? nil : Animation.cmuxMobileSmooth.unlessReduceMotion, value: store.pendingPermission?.request.id)
        .animation(store.lastChangeWasReplay ? nil : Animation.cmuxMobileSmooth.unlessReduceMotion, value: store.queue)
        .onChange(of: store.pendingPermission?.request.id) { _, new in
            surface.replyInsteadOfPermission = false
            // Never pull the composer out from under someone typing.
            let drafting = composerFocused || !surface.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !surface.attachments.isEmpty
            surface.permissionDeferred = new != nil && drafting
        }
        .onChange(of: surface.composerFocused) { _, focused in if composerFocused != focused { composerFocused = focused } }
        .task {
            // Opened focused (a new chat): the field exists once this appears.
            if surface.composerFocused, !composerFocused { composerFocused = true }
        }
        .onChange(of: composerFocused) { _, focused in
            if surface.composerFocused != focused { surface.composerFocused = focused }
            // Leaving "Reply instead" without typing brings the permission choices back.
            if !focused, surface.permissionBarHidden, surface.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, surface.attachments.isEmpty {
                withAnimation(.cmuxMobileSmooth.unlessReduceMotion) { surface.showPermissionChoices() }
            }
        }
        // A prompt sent from the composer brings a reader who scrolled up down to it (I57).
        .environment(\.chatPromptSent, ChatPromptSentAction { [surface] sent in surface.sentPrompt(sent) })
    }
}

/// Hands its animated height to `report` on every frame it is drawn (an
/// animatable modifier's body runs once per animation frame with the
/// interpolated value).
///
/// `report` runs inside SwiftUI's graph update (`ChatGraphUpdate.isRunning`). It may set
/// UIKit values and mark views for layout. It must never do either of these:
///
/// - lay a view out, or commit or flush a `CATransaction`: on a display-link frame no
///   transaction is open there, so a commit is the outermost one, lays the window out at once,
///   and a hosting view rendered mid-update aborts (`AG::precondition_failure`,
///   `DrawnStackHeightCommitTests`);
/// - tell SwiftUI of a change (an `@Observable` property a view reads, `@State`): that
///   invalidates the graph that is updating, and under `withAnimation` SwiftUI flushes it at
///   once and aborts (`AG::Graph::value_set`, TestFlight 1.2.0 (20261210194441),
///   `ChatGraphUpdateWriteTests`). Such a change waits for `ChatGraphUpdate.afterUpdate`.
nonisolated struct DrawnHeightReporter: ViewModifier, Animatable {
    var height: CGFloat
    let report: @MainActor (CGFloat) -> Void

    var animatableData: CGFloat {
        get { height }
        set {
            height = newValue
            // SwiftUI sets the interpolated value here once per frame, on
            // the main thread, or on its asynchronous render thread (seen
            // during an interactive keyboard dismissal on iOS 27), which
            // hands the value to the main thread.
            guard newValue > 0 else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated { ChatGraphUpdate.run { report(newValue) } }
            } else {
                let report = report
                DispatchQueue.main.async { report(newValue) }
            }
        }
    }

    @MainActor func body(content: Content) -> some View {
        content.onAppear { if height > 0 { report(height) } }
    }
}

/// The parts of SwiftUI's graph update in which the chat's UIKit transcript runs: a
/// `DrawnHeightReporter` handing its frame's height over from its `animatableData` setter, and
/// the transcript's `updateUIViewController`.
///
/// SwiftUI must not be told of a change there. The crash this guards (Aziz's iPhone, TestFlight
/// 1.2.0 (20261210194441), 2026-12-10): Send, with the reader scrolled up, hid the jump button
/// inside `withAnimation`; SwiftUI flushed that transaction at once, which drew the composer's
/// next animated frame; that frame's report reached `ChatTranscriptController.updateJump`, which
/// still read the old value (the first write had only announced itself) and wrote the button's
/// state again, inside the update. SwiftUI flushed that write too and AttributeGraph aborted.
@MainActor
enum ChatGraphUpdate {
    /// True inside one of those parts.
    private(set) static var isRunning = false
    private static var changes: [@MainActor () -> Void] = []

    static func run(_ body: () -> Void) {
        let outer = isRunning
        isRunning = true
        defer { isRunning = outer }
        body()
    }

    /// Runs `change` now, or, inside a graph update, on the main queue's next turn: after the
    /// update and before the next frame is drawn. `change` reads what it needs when it runs, so
    /// a value written meanwhile is not written over with a stale one.
    static func afterUpdate(_ change: @escaping @MainActor () -> Void) {
        guard isRunning else { return change() }
        changes.append(change)
        guard changes.count == 1 else { return }
        DispatchQueue.main.async {
            let due = changes
            changes = []
            for change in due { change() }
        }
    }
}

/// Title-menu entries for the parity screens (pushed chat and workspace tab).
public struct AgentParityMenuItems: View {
    let store: AgentChatStore
    let surface: AgentChatSurface

    public init(store: AgentChatStore, surface: AgentChatSurface) {
        self.store = store
        self.surface = surface
    }

    public var body: some View {
        Section {
            Button(store.subagents.isEmpty ? "Subagents" : "Subagents (\(store.subagents.count))", systemImage: "person.2.wave.2") {
                surface.parityRoute = .subagents
            }
            // Only where the session can list and restore them: the phone
            // link does not carry checkpoints yet.
            if store.source.supportsCheckpoints {
                Button("Checkpoints", systemImage: "clock.arrow.circlepath") { surface.parityRoute = .checkpoints }
            }
            Button("Continue in…", systemImage: "arrow.triangle.branch") { surface.parityRoute = .handoff }
        }
    }
}

/// Committed blocks render once; only the tail block re-renders each tick (SPEC 6.3).
struct StreamingMarkdown: View {
    let markdown: String
    let isStreaming: Bool
    var animatesBlocks = true
    /// Find in Chat's marks on this message's blocks.
    var findMarks: (any MarkdownBlockMarks)?

    /// The parse, kept across bodies: a streamed token re-parses the message's tail only.
    @State private var parse = StreamParseBox()

    var body: some View {
        // While streaming, an emphasis or code marker that has not closed yet is hidden (the
        // blocks keep their ids: only the last block's inline markers change).
        MarkdownView(MarkdownDocument(blocks: parse.blocks(markdown, isStreaming: isStreaming)), isStreaming: isStreaming,
                     animatesBlocks: animatesBlocks, marks: findMarks)
            // A hold selects text; no transcript row has a long-press menu (Aziz, 2026-12-03).
            .textSelection(.enabled)
    }
}

/// Holds a message's incremental parse for a view (not observed: it changes only with its input).
final class StreamParseBox {
    private var parse = MarkdownStreamParse()

    func blocks(_ markdown: String, isStreaming: Bool) -> [MarkdownBlock] {
        parse.update(markdown, isStreaming: isStreaming)
        return parse.displayed
    }
}

/// SPEC 4.4 user bubble. A hold selects its text; its Edit and Resend, Bookmark and Read Aloud
/// are in its answer's More menu (no transcript row has a long-press menu, Aziz 2026-12-03).
struct UserBubble: View {
    let prompt: String
    let attachments: [AgentAttachment]
    /// The transcript's key for Show more (`PromptFold`); nil never folds.
    var foldKey: String?
    /// The bubble's menu on a hold (the person's own message in a transcript, Aziz 2026-12-10);
    /// nil: a hold selects its text.
    var menu: UserBubbleMenu?
    @State private var localOpen = false
    @Environment(\.chatDisclosures) private var disclosures
    @Environment(\.transcriptFoldHold) private var holdFold
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if !attachments.isEmpty {
                SentAttachments(attachments: attachments)
            }
            VStack(alignment: .leading, spacing: 4) {
                bubbleText
                    .lineLimit(folds && !open ? PromptFold.lines : nil)
                if folds { moreButton }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .foregroundStyle(Color.cmuxMobileChatBubbleText.map(AnyShapeStyle.init) ?? AnyShapeStyle(.primary))
            .background(Color.cmuxMobileChatBubble, in: .rect(cornerRadius: 20, style: .continuous))
            .modifier(UserBubbleHold(menu: menu))
        }
        .horizontalContainerRelativeFrame(alignment: .trailing) { Self.maxWidth(in: $0) }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var open: Bool { foldKey.flatMap { disclosures?.isOpen($0) } ?? localOpen }

    /// Past twenty lines (a guess from its length at this text size; the native bubble measures).
    private var folds: Bool {
        guard foldKey != nil else { return false }
        let chars = typeSize.isAccessibilitySize ? 14 : 34
        return PromptFold.roughLines(prompt, chars: chars) > PromptFold.lines
    }

    private var moreButton: some View {
        Button {
            guard let key = foldKey else { return }
            toggleDisclosure(holdFold, key: key, in: disclosures) {
                if let disclosures { disclosures.set(key, !open) } else { localOpen.toggle() }
            }
        } label: {
            Text(PromptFold.label(open: open))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("chat.prompt.more")
    }

    /// 80% of the column, at most 560 pt: on an unfolded foldable's wide screen 80% would
    /// run a prompt's lines across most of it. The native row measures with the same rule.
    nonisolated static func maxWidth(in column: CGFloat) -> CGFloat { min(column * 0.8, 560) }
}

/// A hold on the bubble: its menu when it has one (the bubble lifts as the preview), else the
/// system's text selection.
private struct UserBubbleHold: ViewModifier {
    let menu: UserBubbleMenu?

    func body(content: Content) -> some View {
        if let menu {
            // The menu's rows from a snapshot (`UserBubbleMenu.reading()`): what they are worked
            // out from, the chat's turns, changes with every token another turn streams.
            MenuSnapshotHost(read: { menu.reading() }) { facts, _ in
                content
                    .contentShape(.contextMenuPreview, .rect(cornerRadius: 20, style: .continuous))
                    .contextMenu { UserBubbleMenuItems(menu: menu, facts: facts) }
            }
        } else {
            content.textSelection(.enabled)
        }
    }
}

/// The person's message's menu as the SwiftUI bubble shows it (every bubble at accessibility
/// sizes, one with attachments or a reply's quote): the native row's rows
/// (`ChatNativeRowActions.messageMenu`). Select Text opens the text in a sheet here; the native
/// bubble selects it in place.
struct UserBubbleMenu {
    let text: String
    let at: Date
    /// The prompt's turn (Edit and Resend, Bookmark, Read Aloud); nil for a steered message.
    var turnID: String?
    var isLast = false
    let context: ChatRowContext

    /// What the menu shows beyond its text: an earlier prompt's Edit and Resend, Bookmark and
    /// Read Aloud.
    struct Facts: Equatable {
        var editsEarlier = false
        var polish: ChatPolishMenuButtons.Facts?
    }

    /// The facts as the store has them now (in the menu's snapshot reader).
    @MainActor func reading() -> Facts {
        guard let turnID else { return Facts() }
        return Facts(editsEarlier: !isLast && context.canEditEarlier(turnID: turnID),
                     polish: ChatPolishMenuButtons(store: context.store, turnID: turnID, prompt: text).reading())
    }
}

private struct UserBubbleMenuItems: View {
    let menu: UserBubbleMenu
    let facts: UserBubbleMenu.Facts

    var body: some View {
        #if DEBUG
        let _ = MenuBuildProbe.built("chat.bubble.menu")
        #endif
        Section(AgentTurn.menuTimestamp(menu.at)) {
            Button(PromptMenuText.copy, systemImage: "doc.on.doc") { UIPasteboard.general.string = menu.text }
            Button(PromptMenuText.selectText, systemImage: "selection.pin.in.out") {
                SelectableTextView(menu.text, identifier: "chat.selectText.sheet").present()
            }
        }
        Section {
            if let turnID = menu.turnID {
                if menu.isLast {
                    Button(PromptMenuText.editAndResend, systemImage: "pencil") { menu.context.editAndResend(turnID: turnID) }
                } else if facts.editsEarlier {
                    Button(PromptMenuText.editAndResend, systemImage: "pencil") { menu.context.editEarlier(turnID: turnID) }
                }
            }
            Button(PromptMenuText.share, systemImage: "square.and.arrow.up") { ChatShare.present(menu.text) }
        }
        if let turnID = menu.turnID {
            Section { ChatPolishMenuButtons(store: menu.context.store, turnID: turnID, prompt: menu.text, facts: facts.polish) }
        }
    }
}

extension UserBubble {
    /// The prompt, its leading quote drawn as the Mac draws one: muted, behind a bar.
    @ViewBuilder var bubbleText: some View {
        if let split = NextStepAsk.replyQuote(prompt) {
            VStack(alignment: .leading, spacing: 6) {
                Text(split.quote)
                    .font(.body).lineSpacing(4).foregroundStyle(.secondary)
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) { Capsule().fill(.tertiary).frame(width: 2) }
                Text(split.body).font(.body).lineSpacing(4)
            }
        } else {
            Text(prompt).font(.body).lineSpacing(4)
        }
    }
}

/// Sent attachments above the user bubble (SPEC 4.4 "images above text as
/// a stacked strip, radius 16"): a lone image shows large like ChatGPT and
/// Messages; several share a row of squares; files stay chips. A video is a
/// tile among the images: its poster (first frame), a play glyph and its length;
/// a tap plays it full screen. Trailing edges line up with the bubble (no
/// remove-badge room).
struct SentAttachments: View {
    let attachments: [AgentAttachment]
    /// A tapped attachment: every attachment of the message opens full screen, to swipe between.
    @State private var preview: FilePreviewRequest?
    /// Bytes read for recorded images and video posters (a prompt this launch did not send), by picture id.
    @State private var fetched: [String: Data] = [:]
    /// Thumbnails decoded off the main thread, by picture id (never decoded in a body).
    @State private var decoded: [String: UIImage] = [:]
    private let thumbnails = SentAttachmentThumbnails.shared
    @Environment(\.attachmentLoader) private var loader

    /// Drawn as a picture (an image, or a video's tile), not a file chip.
    nonisolated static func isVisual(_ attachment: AgentAttachment) -> Bool {
        attachment.kind == .image || attachment.video != nil
    }

    var body: some View {
        let images = attachments.filter(Self.isVisual)
        let files = attachments.filter { !Self.isVisual($0) }
        VStack(alignment: .trailing, spacing: 6) {
            if images.count == 1, let image = images.first {
                thumbnail(image, size: SentAttachmentThumbnails.size(images: 1))
            } else if !images.isEmpty {
                HStack(spacing: 6) {
                    ForEach(images.prefix(3)) { image in
                        thumbnail(image, size: SentAttachmentThumbnails.size(images: images.count))
                            .overlay {
                                if image.id == images.prefix(3).last?.id, images.count > 3 {
                                    Text("+\(images.count - 3)").font(.headline).foregroundStyle(.white)
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                        .background(.black.opacity(0.45), in: .rect(cornerRadius: 16, style: .continuous))
                                        .allowsHitTesting(false)
                                }
                            }
                    }
                }
            }
            ForEach(files) { file in
                // The composer's file chip (kind tile, name over kind and size), without its remove button.
                AttachmentThumb(attachment: file, open: { open(file) })
            }
        }
        .filePreview($preview)
    }

    /// Pictures first, then files: the order they show in. A recorded image's bytes come from the
    /// session (read once here, or by the preview when it opens first); a video this phone does not
    /// hold is read from the Mac over the link (`AttachmentLoader.files`: the `file-preview` service).
    private func open(_ attachment: AgentAttachment) {
        let ordered = attachments.filter(Self.isVisual) + attachments.filter { !Self.isVisual($0) }
        var local: [LocalFile] = []
        var artifacts: [TerminalArtifact] = []
        for item in ordered {
            if item.data == nil, item.fileURL == nil, item.recordedImageID == nil, let path = item.macPath {
                artifacts.append(FilePreviewRequest.artifact(for: path))
                continue
            }
            var file = item.localFile
            if file.data == nil { file.data = fetched[item.id] }
            local.append(file)
            artifacts.append(file.artifact)
        }
        let load = loader.load
        let source = LocalFileArtifactSource(files: local, fallback: loader.files) { file in
            await load(AgentAttachment(id: file.id, kind: file.isImage ? .image : .file, name: file.name))
        }
        preview = FilePreviewRequest(artifacts: artifacts, source: source, start: ordered.firstIndex { $0.id == attachment.id } ?? 0)
    }

    @ViewBuilder
    private func thumbnail(_ attachment: AgentAttachment, size: CGSize) -> some View {
        let side = SentAttachmentThumbnails.side(size)
        // An image is its own picture; a video's is its first frame.
        let picture = attachment.picture
        Group {
            // Decoded by this view's `.task`, or already (a tab card's picture runs no `.task`:
            // its key waits for the thumbnail, `SentAttachmentThumbnails.ready`).
            if let picture, let image = decoded[picture.id]
                ?? (picture.data ?? fetched[picture.id]).flatMap({ thumbnails.image(picture, data: $0, side: side) }) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Color.cmuxMobileFill.overlay {
                    Image(systemName: attachment.video == nil ? "photo" : "film").font(.title3).foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .overlay { if let video = attachment.video { SentVideoBadge(video: video, compact: size.width < 120) } }
        .clipShape(.rect(cornerRadius: 16, style: .continuous))
        .contentShape(.rect(cornerRadius: 16, style: .continuous))
        // Tap opens it full screen (swipe to the message's other attachments); a video plays there.
        .onTapGesture { open(attachment) }
        .task(id: picture?.id) {
            guard let picture else { return }
            var data = picture.data ?? fetched[picture.id]
            if data == nil, let loaded = await loader.load(picture) {
                fetched[picture.id] = loaded
                data = loaded
            }
            guard let data, decoded[picture.id] == nil else { return }
            if let image = await thumbnails.decode(picture, data: data, side: side) { decoded[picture.id] = image }
        }
        .accessibilityElement()
        .accessibilityLabel(Text(attachment.video.map { "Video, \(attachment.name), \(AgentVideo.length($0.durationMs))" }
            ?? "Image, \(attachment.name)"))
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(attachment.video == nil ? "Opens full screen" : "Plays full screen")
        .accessibilityIdentifier(attachment.video == nil ? "attachment.sentImage" : "attachment.sentVideo")
    }
}

/// A sent video tile's marks over its poster: a play glyph in the middle and its length in the
/// corner (the Mac's SentVideoTile).
struct SentVideoBadge: View {
    let video: AgentVideo
    /// A square in a row of several: a smaller glyph.
    var compact = false

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Image(systemName: "play.fill")
                .font(compact ? .footnote : .title3)
                .foregroundStyle(.white)
                .frame(width: compact ? 30 : 44, height: compact ? 30 : 44)
                .background(.black.opacity(0.45), in: .circle)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if video.durationMs > 0 {
                Text(AgentVideo.length(video.durationMs))
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.55), in: .capsule)
                    .padding(6)
            }
        }
        .allowsHitTesting(false)
    }
}

extension SentAttachments {
    /// The image's size scaled so its short side is `side` (a fill thumbnail).
    nonisolated static func fill(_ size: CGSize, side: CGFloat) -> CGSize {
        guard size.width > 0, size.height > 0 else { return CGSize(width: side, height: side) }
        let scale = min(1, side / min(size.width, size.height))
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    /// The most a thumbnail keeps of its long side, in multiples of `side`. Its bubble fills a 4:3
    /// or square frame (`scaledToFill`) and shows only the image's middle, which a 2:1 crop holds
    /// whole: a 1290 x 20000 scrolling screenshot keeps 600 x 1200 px (2.9 MB), not 600 x 9300 (22 MB).
    nonisolated static let longSideLimit: CGFloat = 2

    /// `size` cut to its middle `longSideLimit * side` along its long side.
    nonisolated static func crop(_ size: CGSize, side: CGFloat) -> CGSize {
        let limit = side * longSideLimit
        return CGSize(width: min(size.width, limit), height: min(size.height, limit))
    }

    /// The thumbnail of `image` its bubble draws: its short side scaled to `side`, then its long
    /// side cut to the middle the bubble shows. Runs off the main thread.
    nonisolated static func thumbnail(of image: UIImage, side: CGFloat) -> UIImage {
        let size = fill(image.size, side: side)
        let crop = crop(size, side: side)
        let scaled = image.preparingThumbnail(of: size)
        guard crop.width < size.width - 0.5 || crop.height < size.height - 0.5 else { return scaled ?? image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        // 4 bytes per pixel, as the cache's cost counts them (not an extended-range 8).
        format.preferredRange = .standard
        // The scaled image (or, when it could not be made, the image scaled as it draws), centered.
        let frame = CGRect(x: (crop.width - size.width) / 2, y: (crop.height - size.height) / 2, width: size.width, height: size.height)
        return UIGraphicsImageRenderer(size: crop, format: format).image { _ in (scaled ?? image).draw(in: frame) }
    }
}

/// Reads the bytes of an attachment a recorded prompt names (`AgentSessionSource.attachmentData`).
struct AttachmentLoader: Sendable {
    let load: @MainActor @Sendable (AgentAttachment) async -> Data?
    /// The session's files on the Mac (`AgentSessionSource.artifactSource`): a sent video this
    /// phone does not hold opens from here.
    var files: any ArtifactSource = UnavailableArtifactSource()
}

extension EnvironmentValues {
    @Entry var attachmentLoader = AttachmentLoader { _ in nil }
}

/// Retry with another model (the Mac's turn menu, cx-ncc.62): the chat harness's models, the
/// one it runs checked. Shown with two or more models; a pick moves the chat and sends the
/// prompt again, and a model the Mac refuses (a Claude chat the Mac started) says why in the
/// chat with the Mac's words, sending nothing.
@MainActor
struct RetryModelChoice {
    let store: AgentChatStore
    let turn: AgentTurn

    init?(store: AgentChatStore, turn: AgentTurn) {
        guard !store.retryModels.isEmpty else { return nil }
        self.store = store
        self.turn = turn
    }

    /// The Mac's title (`turn.retryWith`).
    static let title = "Retry with another model"

    var menu: some View {
        StillMenu {
            ForEach(store.retryModels) { model in
                Button {
                    store.retry(turn, model: model.id)
                } label: {
                    if model.id == store.currentModelID {
                        Label(model.name, systemImage: "checkmark")
                    } else {
                        Text(model.name)
                    }
                }
            }
        } label: {
            Label(Self.title, systemImage: "arrow.triangle.2.circlepath")
        }
        .accessibilityIdentifier("chat.retryWithModel")
    }
}

/// What an answer's More shows beyond its turn (`AnswerActionRow`).
struct AnswerMenuFacts: Equatable {
    var polish: ChatPolishMenuButtons.Facts?
    var prompt: PromptMenuButtons.Facts?
}

/// SPEC 4.4 action row: copy, share, retry, more; trailing duration.
struct AnswerActionRow: View {
    let turn: AgentTurn
    let isLast: Bool
    /// The 44 pt targets reach into the stack's spacing (a turn's stack); a transcript
    /// cell places the row with that gap itself.
    var insetsTargets = true
    var retryWith: RetryModelChoice?
    /// Pin and Read Aloud.
    var polish: ChatPolishMenuButtons?
    /// The prompt's Edit and Resend, Bookmark and Read Aloud (its bubble has no long-press menu).
    var prompt: PromptMenuButtons?
    let retry: () -> Void
    @State private var copied = false

    var body: some View {
        HStack(spacing: 0) {
            IconAction(copied ? "checkmark" : "doc.on.doc", label: "Copy") {
                UIPasteboard.general.string = turn.answerMarkdown
                // The glyph morphs to a checkmark and back (a crossfade under Reduce Motion).
                withAnimation(.cmuxMobileSnap.crossfadeUnderReduceMotion) { copied = true }
                Task {
                    try? await Task.sleep(for: CopyMorph.hold)
                    withAnimation(.cmuxMobileSnap.crossfadeUnderReduceMotion) { copied = false }
                }
            }
            .sensoryFeedback(.impact(weight: .light, intensity: 0.7), trigger: copied) { _, new in
                new && CmuxMobileTheme.standard.haptics.isEnabled
            }
            ShareLink(item: turn.answerMarkdown) {
                IconActionLabel("square.and.arrow.up")
            }
            .accessibilityLabel("Share")
            if isLast {
                IconAction("arrow.clockwise", label: "Retry", action: retry)
            }
            // A card's picture draws its label (`StillMenu`). Its Pin, Bookmark, Read Aloud and
            // Edit and Resend rows from a snapshot (`AnswerMenuFacts`): the chat's turns they are
            // worked out from change with every token another turn streams.
            let polish = polish
            let prompt = prompt
            MenuSnapshotHost(read: { AnswerMenuFacts(polish: polish?.reading(), prompt: prompt?.reading()) }) { facts, _ in
                StillMenu {
                    #if DEBUG
                    let _ = MenuBuildProbe.built("chat.answer.more")
                    #endif
                    Section(AgentTurn.menuTimestamp(turn.endedAt ?? turn.promptAt)) {
                        Button("Copy as Markdown", systemImage: "text.document") { UIPasteboard.general.string = turn.answerMarkdown }
                        Button("Retry", systemImage: "arrow.clockwise", action: retry)
                        retryWith?.menu
                        polish?.with(facts.polish)
                    }
                    if let prompt, prompt.hasRows {
                        Section(AgentTurn.menuTimestamp(turn.promptAt)) { prompt.with(facts.prompt ?? .init()) }
                    }
                } label: {
                    IconActionLabel("ellipsis")
                }
                .accessibilityLabel("More")
            }
            Spacer()
            if let duration = ToolWording().shown(turn.duration) {
                Text(ToolWording().duration(duration)).font(.footnote.monospacedDigit()).foregroundStyle(.tertiary)
                    .lineLimit(1).fixedSize()
            }
        }
        // At accessibility sizes the glyphs stop growing at AX1 (90 pt targets made the
        // row wider than the column).
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        // 44 pt targets on a 32 pt visual row: the extra height overlaps the row's margins.
        .padding(.vertical, insetsTargets ? -6 : 0)
        .padding(.top, insetsTargets ? 2 : 0)
        .padding(.leading, -14)
    }
}

#if DEBUG
/// `-cmux-mobile-row-heights`: logs every size a transcript row is asked for and where it is
/// placed, to `Documents/row-heights.txt` (round 3: measured vs drawn heights at AX5).
struct RowHeightProbe: Layout {
    let name: String
    static let isEnabled = CommandLine.arguments.contains("-cmux-mobile-row-heights")
    nonisolated(unsafe) static var handle: FileHandle? = {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("row-heights.txt")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        return try? FileHandle(forWritingTo: url)
    }()

    static func log(_ line: String) { handle?.write(Data((line + "\n").utf8)) }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(proposal) ?? .zero
        Self.log("fit \(name) w=\(proposal.width.map { "\($0)" } ?? "nil") h=\(proposal.height.map { "\($0)" } ?? "nil") -> \(size.width)x\(size.height)")
        return size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        Self.log("place \(name) \(bounds.width)x\(bounds.height) at y=\(bounds.minY)")
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}
#endif

extension View {
    @ViewBuilder
    func rowHeightProbe(_ name: String) -> some View {
        #if DEBUG
        if RowHeightProbe.isEnabled {
            RowHeightProbe(name: name) { self }
        } else {
            self
        }
        #else
        self
        #endif
    }
}
#endif
