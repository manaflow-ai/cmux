public import AppKit
import CmuxNextCompat
public import CmuxHomeCore
public import CmuxHomeRender
public import CmuxNextDesign
public import CmuxNextHomeModel
public import MessagesLabHome

/// The Home transcript (plans/cmux-next/home-mac.md): MessagesLabAppKitNative's
/// own code and motion (`MessagesLabHome`, vendored at the MessagesLab
/// commit in Packages/Shared/CmuxMessagesLab/vendor.tsv),
/// hosted in the pane over the shared HomeStore. The rows, springs, send
/// morph, Liquid Glass field and its render-server field animation, the
/// blurred header and native scrolling are MessagesLab's; this view adds the
/// cmux parts around it: the theme, the first-run panel, focus,
/// availability, and lane 16's attachment intake (the file picker, paste
/// and drop checks, preparing through HomeStore, the notice above the
/// field). Data reaches it only from HomeStore (the single writer); sends
/// and tapbacks leave as HomeIntents. The view owns its conversation's
/// `HomeStoreBinding` (refusals, unanswered ops, attachment fetches, Cancel
/// Upload), so no host can leave those unwired.
public final class HomeNativeTranscriptView: NSView {
    public var isPersonApprovalEvent: (NSEvent) -> Bool {
        get { transcript.isPersonApprovalEvent }
        set { transcript.isPersonApprovalEvent = newValue }
    }
    public var approvals: (any HomeApprovalDeciding)? {
        get { transcript.approvals }
        set { transcript.approvals = newValue }
    }
    let transcript: MessagesLabHomeView
    let firstRun = HomeFirstRunView()
    /// Meet Chief on the empty Chief chat (HomeNativeTranscriptView+ChiefOnboarding.swift); hidden while none shows.
    let chiefOnboarding = HomeChiefOnboardingCard()
    /// A click on Meet Chief's card; the host runs it on the app's ``ChiefOnboarding``.
    public var onChiefOnboarding: (HomeChiefOnboardingAction) -> Void = { _ in }
    var starterSent = false
    var starterIntakes = 0 { didSet { updateStarterAvailability() } }
    let me: ParticipantID
    /// This conversation's part of the store: chained refusal and
    /// unanswered callbacks, attachment bytes, Cancel Upload.
    public let binding: HomeStoreBinding
    /// The notice above the field (an attachment refused, a send refused in
    /// the background, an op that may not have gone through).
    let noticeLabel = ChromeLabel(wrappingLabelWithString: "")
    private(set) var notice: String?
    /// The notice's one action under it (Open System Settings for a denied microphone).
    let noticeButton = NSButton(title: "", target: nil, action: nil)
    private(set) var noticeAction: HomeNoticeAction?
    /// The message box's mic (Debug Settings > Home > Mic button in the message box).
    let voice = HomeVoiceDictation()
    /// Prepares dropped, pasted and picked files (the data side; the store
    /// by default, a recorder in tests). Nil: the composer takes none.
    public var attachmentPreparer: (any HomeAttachmentPreparing)?
    /// The "+" file picker over the app's made-ahead panel; nil when the app passed none (tests).
    let attachmentPanel: HomeAttachmentPanel?
    /// Whether photos and videos keep their location (Settings > Home,
    /// `home.attachments.keepLocation`; false strips it, the default).
    public var keepLocation: () -> Bool = { false }
    /// The app's clipboard history for the + menu's Clipboard rows (`home.clipboardHistory`); nil: none.
    public var clipboardHistory: HomeClipboardHistory?
    /// Builds a + menu row from the app's registered action, when the host supplies one.
    public var plusMenuRow: ((Int, Int, String) -> NSMenuItem?)?
    var plusMenuItems: [[HomePlusMenuItem]] = []
    /// The chain of attachment preparations, in the order they arrived.
    // task-owner: replaced by the next intake; awaited by attachmentsReady
    var intake: Task<Void, Never>?
    /// Follows `app.language` (followLanguage).
    // task-owner: this view; cancelled by stop(), ends at the first change after the view is gone
    var languageWatch: Task<Void, Never>?
    /// The pane's drop target state: its highlight, the current drag's answer, drops on their way.
    let drop = HomeDropState()
    private(set) var stopped = false
    /// The composer rect toasts last moved clear of (posted on change).
    private var lastToastAvoidance = NSRect.zero
    /// Where the window's toasts rest (window coordinates), nil when none shows (+ToastRoom.swift).
    var toastsRect: NSRect?
    /// False while the owner is unreachable (H17: offline Send is off; the
    /// text stays a draft). The wiring sets it from `HomeStore.connection`.
    public var isSendEnabled = true {
        didSet { transcript.isSendEnabled = isSendEnabled; updateStarterAvailability() }
    }
    /// The Chief works: the compose bar offers Stop (the button, Esc, Cmd-.).
    public var isWorking = false {
        didSet { if isWorking != oldValue { transcript.isWorking = isWorking } }
    }
    /// A click on a Chief subagent's link in agent text (the host's `link.open`).
    public var onAppLink: ((URL) -> Void)? {
        get { transcript.onAppLink }
        set { transcript.onAppLink = newValue }
    }
    /// Start now on a queued agent's pill card: the host asks this chat's Chief to start it past the cap; true
    /// when it did. Nil: no Start now, on the card or in the pill's menu.
    public var onStartAgent: ((String) async -> Bool)?
    /// The pill's menu row Start now for queued agent `peer`: the host's registry builds it from the
    /// `home.startQueuedAgent` action, so the menu runs the palette's and the CLI's path. Nil: no row.
    public var startAgentMenuItem: ((String) -> NSMenuItem?)?
    /// The card a click on a pill with no workspace showed (``openAgent(_:at:)``).
    var agentCard: HomeAgentPillCard?
    /// The last Start now request of its card, while it runs and after.
    var pendingAgentStart: Task<Void, Never>?
    /// Forward… on a bubble: the host routes its text to another chat (nil: no Forward…).
    public var onForward: ((String) -> Void)? {
        get { transcript.onForward }
        set { transcript.onForward = newValue }
    }
    /// A click on any other link in the transcript (`otherTarget`: Shift-Command held).
    public var onOpenLink: (_ url: URL, _ otherTarget: Bool) -> Void {
        get { transcript.onOpenLink }
        set { transcript.onOpenLink = newValue }
    }
    /// A press on a link that moved past the drag slop (the pointer's screen point): true when the
    /// host took it as a link drag (a split or pane drop zone opens it). Nil: the press selects text.
    public var onDragLink: ((_ url: URL, _ screenPoint: CGPoint) -> Bool)? {
        get { transcript.onDragLink }
        set { transcript.onDragLink = newValue }
    }

    /// Where an attachment opens and what its right-click menu offers (held weakly; the host
    /// keeps it). Nil: the system opens it.
    public var fileHost: HomeFileHost? {
        get { transcript.fileHost }
        set { transcript.fileHost = newValue }
    }
    /// The host's shared stop action.
    public var onStop: () -> Void = {} {
        didSet { transcript.onStop = { [weak self] in self?.onStop() } }
    }
    /// The stop button's Continue action after an accepted Chief stop.
    public var onContinue: () -> Void = {} {
        didSet { transcript.onContinue = { [weak self] in self?.onContinue() } }
    }
    /// True while the stopped Chief can be continued from the stop button.
    public var continueAvailable: Bool {
        get { transcript.continueAvailable }
        set { transcript.continueAvailable = newValue }
    }
    /// A committed person message in a Chief conversation asks its Chief to
    /// answer again. The host supplies the daemon's `chief.retry` bridge.
    public var onChiefRetry: ((MessageID) -> Void)? {
        get { transcript.onChiefRetry }
        set { transcript.onChiefRetry = newValue }
    }
    /// Sign in on a signed-out Chief's failed-turn card; the host runs the agent's own login.
    public var onChiefSignIn: ((String) -> Void)? {
        get { transcript.onChiefSignIn }
        set { transcript.onChiefSignIn = newValue }
    }
    /// A chosen sent-bubble colour (opt in); nil keeps the style's (iMessage blue, or the theme's accent).
    public var accentOverride: NSColor? { didSet { applyTheme() } }
    /// Whether the chat leaves its background clear (the floating Chief's see-through styles): the theme's
    /// background goes to no alpha, so the window behind shows between the bubbles.
    public var clearsBackground = false { didSet { if clearsBackground != oldValue { applyTheme() } } }
    /// The bubbles' look: iMessage's (the default) or the theme's colours; follows
    /// `home.chiefBubbleStyle` (`DesignSettings.homeChiefBubblesThemed`, `followBubbleStyle`).
    public var bubbleStyle: HomePalette.BubbleStyle = .iMessage { didSet { if bubbleStyle != oldValue { applyTheme() } } }
    /// This chat's chosen bubble colours over the default for every chat (Chat Colors…,
    /// `home.bubbleColors.*`); empty keeps the bubble style's colours.
    public var bubbleColors = HomeBubbleColors() { didSet { if bubbleColors != oldValue { applyTheme() } } }
    var follows: [String: CancellableTracking.Held] = [:] // each live setting's armed tracking, by name; they end with the view
    /// The chats' own colours (Chat Colors…): set, the view follows this conversation's, live, over the
    /// default for every chat (`home.bubbleColors.*`, ``bubbleColors``). Nil keeps ``bubbleColors`` as set.
    public var chatColors: HomeChatColorStore? { didSet { if chatColors !== oldValue { followChatColors() } } }
    /// The conversation this view shows (the key of its ``chatColors``).
    public let conversationID: ConversationID
    /// The first-run panel's open-a-terminal or start-an-agent row was
    /// picked (the host runs the matching registry action).
    public var onFirstRunAction: (HomeFirstRunAction) -> Void = { _ in }
    /// An agent row of the first-run panel was picked: the host opens that
    /// tab (its daemon tab id).
    public var onFirstRunAgent: (String) -> Void = { _ in }
    /// The Switching card's Hide: the host records it, then clears the card.
    public var onHideSwitchKeys: () -> Void = {}
    /// The Switching card's Keyboard Shortcuts… button (the Mission Control note).
    public var onOpenKeyboardShortcutSettings: () -> Void = {}
    /// The host is still loading the conversation's first page: the
    /// first-run panel waits, so a Chief conversation with history never
    /// flashes it before its messages arrive (stability rule).
    public var holdsFirstRun = false { didSet { if holdsFirstRun != oldValue { updateFirstRun() } } }
    /// A launch holds this Home behind its still (``LaunchReveal``) until the host marks it ready: Meet Chief, placed
    /// meanwhile, is already in its place when the still drops, so it shows at once rather than rising in from clear
    /// under a revealed window (RFD 0082: an update relaunch drew an empty Home for the card's fade).
    public private(set) var holdsLaunchReveal = false
    /// What a held launch still waits for before this Home may show, and what shows it (``holdLaunchReveal``).
    private var launchWaits: Set<HomeLaunchWait> = [], launchReady: () -> Void = {}

    /// A launch holds a Home still being made (WorkspaceContentController) until its first page is in
    /// (``launchArrived(_:)`` `.page`, from the host) and Meet Chief settled (`.chief`, from ``ChiefOnboarding``'s
    /// follow: the card placed, or known not to show, once the launch decided; that comes at the end of restore,
    /// after the first page). Then `ready` runs once, the host's ``LaunchReveal`` mark, bounded by its cap.
    /// - Parameters:
    ///   - held: Whether a launch still holds this Home; false (a Home made after launch): `ready` runs at the page.
    ///   - ready: Marks this Home ready.
    public func holdLaunchReveal(_ held: Bool, ready: @escaping () -> Void) {
        holdsLaunchReveal = held
        launchWaits = held ? [.page, .chief] : [.page]
        launchReady = ready
    }

    /// One of ``holdLaunchReveal(_:ready:)``'s waits came; the last one shows this Home.
    public func launchArrived(_ wait: HomeLaunchWait) {
        guard launchWaits.remove(wait) != nil, launchWaits.isEmpty else { return }
        holdsLaunchReveal = false
        launchReady()
        launchReady = {}
    }
    /// Chief welcomes the person in the chat itself (`ChiefWelcome`: its typing dots, then its
    /// messages as iMessage bubbles), so the first-run panel (hero, rows and starter buttons) stays
    /// hidden on that empty conversation (user, 2026-10-30: reuse the iMessage code).
    public var welcomesInChat = false { didSet { if welcomesInChat != oldValue { updateFirstRun() } } }
    /// Automation (DEBUG socket): the transcript sits this far from this view's origin, with no size change
    /// (a pane on a fraction of a point; MessagesLab b6760b6's typing snap). Zero in the product.
    public var debugTranscriptOffset = CGPoint.zero { didSet { needsLayout = true } }
    /// Automation (DEBUG socket): the transcript is this much narrower than this view (a pane's width
    /// change, as a divider drag or a live resize makes it). Zero in the product.
    public var debugTranscriptWidthTrim: CGFloat = 0 { didSet { needsLayout = true } }
    /// A click on a header panel toggle (``setHeaderPanels(_:)``), by its id.
    public var onHeaderPanel: (String) -> Void = { _ in }
    /// The header's top-right panel toggles (HomeNativeTranscriptView+HeaderPanels.swift).
    let headerPanels = HomeHeaderPanelBar()
    /// The section pinned under the header (HomeNativeTranscriptView+PinnedSection.swift) and its measured height.
    var pinned: (view: NSView, height: CGFloat?)?
    /// The Set Up cmux card under the pinned section (HomeNativeTranscriptView+PinnedSection.swift) and its height.
    var setupCard: (view: NSView, height: CGFloat)?
    /// The window's key and occlusion observers; each token removes itself when released (on any thread).
    private var observers: [MainActorObservation] = []
    /// The window's typing hold for the compose field's cursor rects (HomeCursorRectHold).
    private var cursorHold: HomeCursorRectHold?
    /// Debug Settings > Home > Avatar and name over the chat, when this conversation opened (off: no header).
    let showsHeader = HomeTunables.chatHeader.value
    /// Find in this chat's pill, made on the first Cmd-F (HomeNativeTranscriptView+Find.swift).
    var findPill: FindPillView?

    /// - Parameter diagrams: draws Mermaid fences as diagrams (the app's ``OndineMermaidRenderer``); nil keeps them as text.
    /// - Parameter openPanel: the app's made-ahead file picker (`AppServices.openPanel`) for the "+"; nil (tests) opens none.
    /// - Parameter composerFocused: the message box took the keyboard, with its text view (the app's `window_usable` mark).
    public init(store: HomeStore, conversation: ConversationID, me: ParticipantID, diagrams: (any HomeDiagramRendering)? = nil,
                openPanel: MadeAheadOpenPanel? = nil, composerFocused: ((NSView) -> Void)? = nil) {
        attachmentPanel = openPanel.map { HomeAttachmentPanel(openPanel: $0) }
        HomeReduceMotion.install()
        self.me = me
        conversationID = conversation
        // One binding per shown conversation; it opens the conversation on
        // the store now and `stop()` closes exactly that open, once. Before the
        // transcript: the open brings back a kept transcript, so the transcript's
        // first pass installs it at the newest message, as it does a chat another
        // view holds open (https://github.com/manaflow-ai/cmux/issues/26397).
        binding = HomeStoreBinding(store: store, conversation: conversation)
        transcript = MessagesLabHomeView(store: store, conversation: conversation, me: me, wake: HomeDemandWake(), diagrams: diagrams)
        transcript.onComposerFocused = composerFocused
        // The running indicator's look (Debug Settings > Home), read at each of its ticks.
        transcript.turnProgressStyle = { HomeTunables.turnProgress.value.style }
        attachmentPreparer = store
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(transcript)
        addSubview(firstRun)
        chiefOnboarding.isHidden = true
        chiefOnboarding.onAction = { [weak self] action in self?.chiefOnboardingClicked(action) }
        // While Meet Chief shows, a message typed in the box answers its step (Lucas 2026-12-08: "more interactable
        // via text messages"); it is not sent to the Chief.
        transcript.onTakeSend = { [weak self] text in self?.chiefOnboardingAnswered(text) ?? false }
        addSubview(chiefOnboarding)
        noticeLabel.isHidden = true
        noticeLabel.font = Typography.caption
        noticeLabel.alignment = .center
        noticeLabel.maximumNumberOfLines = 2
        noticeLabel.isSelectable = false
        addSubview(noticeLabel)
        noticeButton.isBordered = false
        noticeButton.font = Typography.caption
        noticeButton.isHidden = true
        noticeButton.target = self
        noticeButton.action = #selector(noticeButtonClicked)
        addSubview(noticeButton)
        connectAttachments()
        connectPlusMenu()
        connectVoice()
        firstRun.isHidden = true
        firstRun.onAction = { [weak self] action in self?.onFirstRunAction(action) }
        firstRun.onAgent = { [weak self] id in self?.onFirstRunAgent(id) }
        firstRun.starters.onSend = { [weak self] prompt in self?.sendStarter(prompt) }
        firstRun.switchCard.onHide = { [weak self] in
            self?.firstRun.switchCard.apply(nil)
            self?.firstRun.needsLayout = true
            self?.onHideSwitchKeys()
        }
        firstRun.switchCard.onOpenSettings = { [weak self] in self?.onOpenKeyboardShortcutSettings() }
        transcript.onAgentPill = { [weak self] peer, pill in
            guard let self else { return }
            self.openAgent(peer, at: self.convert(pill, from: nil))
        }
        transcript.agentPillMenu = { [weak self] peer in self?.agentPillMenuItems(peer) ?? [] }
        transcript.onSummaryChange = { [weak self] _ in self?.updateFirstRun() }
        transcript.onRowsChange = { [weak self] in self?.updateFirstRun(); self?.findRowsChanged() }
        // A long draft grows the field with no size change: refit the panel and the notice above it.
        transcript.onFieldTopChange = { [weak self] in self?.needsLayout = true }
        followTextSize()
        followZoom()
        followBubbleStyle()
        followLanguage()
        followPresence()
        applyTheme()
        followTopFadeStyle()
        updateFirstRun()
    }

    required init?(coder: NSCoder) { nil }

    /// The hover cards of link chips (``enableLinkPreviews(coordinator:previewer:)``), nil until the host enables them.
    private(set) var linkPreviews: HomeLinkChipHoverSource?

    /// Link chips get hover cards from the app's one `coordinator`, filled by `previewer`
    /// (plans/cmux-next/home-link-chips-DESIGN.md). Call once; the source registers while the
    /// transcript is in a window.
    public func enableLinkPreviews(coordinator: HoverCardCoordinator, previewer: any HomeLinkPreviewing) {
        guard linkPreviews == nil else { return }
        let source = HomeLinkChipHoverSource(transcript: transcript, coordinator: coordinator, previewer: previewer)
        linkPreviews = source
        transcript.onPointerMoved = { [weak coordinator] point in coordinator?.pointerMoved(to: point) }
        if window != nil { coordinator.register(source) }
    }

    /// Stops forwarding (the conversation closed). Once.
    public func stop() {
        guard !stopped else { return }
        stopped = true
        if let linkPreviews { linkPreviews.coordinator.unregister(linkPreviews) }
        intake?.cancel()
        languageWatch?.cancel()
        closeAgentCard()
        voice.close()
        transcript.stop()
        binding.stop()
    }

    nonisolated public override var isFlipped: Bool { true }
    public override var acceptsFirstResponder: Bool { true }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// The first-run panel is on screen (capture scenes settle on it).
    public var debugFirstRunShown: Bool { !firstRun.isHiddenOrHasHiddenAncestor && firstRun.window != nil }
    /// The first-run panel's listed agents, most urgent first.
    public var debugFirstRunAgents: [HomeDebugAgentRow] { firstRun.debugAgents }
    /// Clicks the panel's agent row `index` (`HomeFirstRunView.debugClickAgent`).
    public func debugClickFirstRunAgent(_ index: Int, pointer: Bool) -> String? { firstRun.debugClickAgent(index, pointer: pointer) }
    /// How far the first-run panel's lowest shown part sits above the field's top (negative:
    /// it runs under the field); nil when the panel shows nothing.
    public var debugFirstRunFieldGap: CGFloat? {
        firstRun.debugShownBottom.map { transcript.fieldTop - (firstRun.frame.minY + $0) }
    }
    /// Which parts of the first-run panel show (hero, switch_card, action_rows).
    public var debugFirstRunParts: [String: Bool] { firstRun.debugShownParts }
    /// The field's top in this view.
    public var debugFieldTop: CGFloat { transcript.fieldTop }
    /// Puts `text` in the field, as typing would (`home-chief-long-draft`).
    public func debugSetDraft(_ text: String) { transcript.setDraft(text) }
    #endif

    /// A click on the header's name pill (the Chief's settings popover).
    public var onNamePill: () -> Void {
        get { transcript.onNamePill }
        set { transcript.onNamePill = newValue }
    }

    /// The header's name pill, which the Chief's settings popover opens under.
    public var namePill: NSView { transcript.namePill }
    /// The header views that run ``onNamePill`` (the pill and the avatar).
    public var namePillToggles: [NSView] { transcript.namePillToggles }

    /// The header avatar's text; nil shows the monogram of the header's name (`MonogramAvatar`).
    public var avatarText: String? {
        get { transcript.avatarText }
        set { transcript.avatarText = newValue }
    }

    /// The header's name (a Chief's own name, its record's); nil shows the conversation's title.
    public var headerTitle: String? {
        get { transcript.headerTitle }
        set {
            transcript.headerTitle = newValue
            applyHeroFace()  // the hero's monogram follows a rename
        }
    }

    /// The header avatar's picture, over its text; nil shows the text.
    public var avatarPicture: NSImage? {
        get { transcript.avatarPicture }
        set { transcript.avatarPicture = newValue }
    }

    /// Each Chief's avatar by participant id (``HomeChiefAvatar/bubbleAvatars(for:own:fallback:)``),
    /// beside a group's bubbles; a new value redraws them.
    public func setChiefBubbleAvatars(_ avatars: [String: HomeChiefAvatar]) {
        transcript.setSenderAvatars(avatars.mapValues {
            switch $0 {
            case .picture(let url): .picture(url)
            case .text(let text): .text(text)
            }
        })
    }

    /// The name pill's VoiceOver help.
    public func setNamePillHelp(_ help: String) { transcript.setNamePillHelp(help) }

    /// The header band's height (avatar and name pill), from the top: a control placed under it never covers the name.
    public var headerHeight: CGFloat { transcript.headerHeight }

    /// The primary input (spec/app-screens.md section 3): the message box's
    /// text view. Hosts focus this view, not the transcript.
    public var primaryInput: NSView { transcript.primaryInput }

    /// Where the keyboard goes when Home gets focus or a key typed elsewhere in it: the picture viewer while it is
    /// open over the chat (its Esc, arrows and letters are its own), else ``primaryInput``.
    public var keyboardTarget: NSView { transcript.keyboardTarget }

    /// The home (`$MUX_HOME`) of the Chief that answers here, when its host runs on this Mac: `/` in the
    /// message box then lists its skills, the person's Claude Code skills and their plugins' skills (the
    /// folders its host reads, slash_skills.rs). Nil: no `/` menu.
    public var slashSkillsHome: URL? {
        didSet {
            guard slashSkillsHome != oldValue else { return }
            let configured = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] ?? ""
            let claude = configured.isEmpty
                ? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude") : URL(fileURLWithPath: configured)
            transcript.slashSkillCatalog = slashSkillsHome.map { SlashSkillCatalog(chiefHome: $0, claudeHome: claude) }
        }
    }

    /// The host's opt-in system spell checking preference for the native composer.
    public var composerSpellCheckingEnabled: Bool {
        get { transcript.composerSpellCheckingEnabled }
        set { transcript.composerSpellCheckingEnabled = newValue }
    }

    public override func becomeFirstResponder() -> Bool {
        window?.makeFirstResponder(primaryInput) ?? false
    }

    /// The person opened this conversation: the message box takes the keyboard now, or once the
    /// first page installs it if nothing else took the keyboard in between.
    public func takeKeyboardOnOpen() { transcript.takeKeyboardOnOpen() }
    /// Shows `text` in the message box (Send Message… from elsewhere already wrote it to the
    /// store's draft; an open view takes it here, a new one restores it from the store).
    public func showDraft(_ text: String) { transcript.setDraft(text) }

    /// Whether Home getting focus should move the keyboard from `responder`
    /// to ``primaryInput``: yes, unless a text view or field has it, the
    /// transcript holds or makes a text selection, or the person moves
    /// through the first-run panel's rows with the keyboard.
    /// - Parameter responder: The window's first responder now.
    /// - Returns: True when the host should focus ``primaryInput``.
    public func primaryInputShouldTakeKeyboard(from responder: NSResponder?) -> Bool {
        if let view = responder as? NSView, view.isDescendant(of: firstRun), !firstRun.isHiddenOrHasHiddenAncestor {
            return false
        }
        return transcript.primaryInputShouldTakeKeyboard(from: responder)
    }

    /// Whether a plain Up or Down from `responder` recalls sent messages in
    /// the message box: no while the person moves through the first-run
    /// panel's rows, a text input has the keyboard, or the transcript holds a
    /// text selection.
    /// - Parameter responder: The window's first responder now.
    /// - Returns: True when the host should call ``recallPrimaryInputHistory(older:)``.
    public func primaryInputHistoryTakesArrowKeys(from responder: NSResponder?) -> Bool {
        if let view = responder as? NSView, view.isDescendant(of: firstRun), !firstRun.isHiddenOrHasHiddenAncestor {
            return false
        }
        return transcript.primaryInputHistoryTakesArrowKeys(from: responder)
    }

    /// Up (`older`) or Down from outside the message box: the box takes the
    /// keyboard and recalls a sent message (the draft is kept for Down).
    /// - Parameter older: True for Up, false for Down.
    /// - Returns: True when the box took the key.
    @discardableResult
    public func recallPrimaryInputHistory(older: Bool) -> Bool {
        transcript.recallPrimaryInputHistory(older: older)
    }

    /// Cmd+V from the first-run panel (the transcript's own pane handles it
    /// below this view): the message box takes the keyboard and the paste.
    @objc public func paste(_ sender: Any?) { transcript.pasteIntoPrimaryInput(sender) }

    /// Whether ``paste(_:)`` has text, files or pictures for the message box.
    public var canPasteIntoPrimaryInput: Bool { transcript.canPasteIntoPrimaryInput }

    /// The Chief chat's size at Agent Chat Zoom 100%: MessagesLab's native text, bubble and field metrics.
    /// The zoom steps from here, and Cmd-0 comes back to it.
    static let defaultChatScale: CGFloat = 1

    /// The Chief chat's scale: its default size times Agent Chat Zoom, times a custom density's Home chat text scale
    /// (``Typography/homeChatDensityScale``, 1 at every built-in).
    static var chatScale: CGFloat { defaultChatScale * DesignSettings.shared.agentPaneZoom * Typography.homeChatDensityScale }

    /// The person's text scale (Text Size, never the density: ``Typography/chatUserScale``) applies to the native
    /// first-run chrome, times the Chief chat's scale
    /// (`followZoom`), so the empty chat's panel grows with the header and field around it. The
    /// MessagesLab transcript owns its own text and field metrics.
    private func followTextSize() {
        follows["textSize"] = CancellableTracking.track {
            applyTextScale(Typography.chatUserScale * Self.chatScale)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.followTextSize() }
        }.registration.held
    }

    /// Agent Chat Zoom (`agentPane.zoom`; Cmd-= / Cmd-- / Cmd-0 on Home, `home.zoomIn`): the Chief chat
    /// is drawn at it over its default size (`defaultChatScale`), live, as an agent chat is.
    private func followZoom() {
        follows["zoom"] = CancellableTracking.track {
            transcript.zoom = Self.chatScale
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.followZoom() }
        }.registration.held
        needsLayout = true
    }

    /// Settings > Chief > Chief Chat > Bubble Style: iMessage's colours or the theme's, live.
    private func followBubbleStyle() {
        follows["bubbleStyle"] = CancellableTracking.track {
            bubbleStyle = DesignSettings.shared.homeChiefBubblesThemed ? .theme : .iMessage
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.followBubbleStyle() }
        }.registration.held
    }

    /// Chat Colors…: this conversation's colours over the default for every chat, live.
    private func followChatColors() {
        guard let store = chatColors else { return }
        let id = conversationID.rawValue
        follows["chatColors"] = CancellableTracking.track {
            bubbleColors = store.colors(for: id).over(HomeChatColorStore.colors(fromHexes: DesignSettings.shared.homeBubbleColors))
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.followChatColors() }
        }.registration.held
    }

    func applyTextScale(_ scale: CGFloat) {
        firstRun.applyScale(scale)
        chiefOnboarding.applyScale(scale)
        // The notice above the field sits outside the magnified transcript: its caption follows the chat's scale.
        // Default's caption at every density (user 2026-11-16: Compact draws the chat as Default does).
        let caption = Typography.caption
        let size = TypeScale.Base.caption * Typography.chatUserScale * Self.chatScale
        let font = NSFont(descriptor: caption.fontDescriptor, size: size) ?? caption
        noticeLabel.font = font
        noticeButton.font = font
        needsLayout = true
    }

    public override func layout() {
        let liveStart = ResizeStepTimes.startIfLive(window?.inLiveResize)
        defer { ResizeStepTimes.recordLive("home_transcript_layout", since: liveStart) }
        super.layout()
        // Showing the tab again re-attaches the same views: the transcript is
        // laid out only when the size changed (no bitmap or backdrop rebuild).
        // A size change lays the transcript out; a move only (debugTranscriptOffset) keeps its size.
        // debugTranscriptWidthTrim narrows it (automation: a pane width change).
        var place = bounds.offsetBy(dx: debugTranscriptOffset.x, dy: debugTranscriptOffset.y)
        place.size.width = max(0, place.width - debugTranscriptWidthTrim)
        if transcript.frame != place {
            let resized = transcript.frame.size != place.size
            transcript.frame = place
            if resized { transcript.layoutSubtreeIfNeeded() }
        }
        // Every pass: the field can grow (a multi-line draft) without a size
        // change (`onFieldTopChange` asks for this pass), and the first-run
        // panel fits what it shows above it, under the header.
        layoutPinnedSection()
        let top = transcript.headerHeight + pinnedSectionClearance
        let panel = CGRect(x: 0, y: top, width: bounds.width, height: max(0, transcript.fieldTop - top))
        if firstRun.frame != panel { firstRun.frame = panel }
        layoutChiefOnboarding(in: panel)
        layoutNotice()
        layoutFind()
        followToasts()
    }

    /// Above the field, inset like it; MessagesLab's field keeps its geometry.
    func layoutNotice() {
        guard notice != nil else { return }
        let inset = 16 * Self.chatScale
        let width = max(0, bounds.width - 2 * inset)
        noticeLabel.preferredMaxLayoutWidth = width
        let height = ceil(noticeLabel.intrinsicContentSize.height)
        let action: CGFloat = noticeAction == nil ? 0 : ceil(noticeButton.intrinsicContentSize.height)
        noticeLabel.frame = CGRect(x: inset, y: transcript.fieldTop - height - action - inset / 2, width: width, height: height)
        if noticeAction != nil {
            let w = min(width, ceil(noticeButton.intrinsicContentSize.width))
            noticeButton.frame = CGRect(x: (bounds.width - w) / 2, y: noticeLabel.frame.maxY, width: w, height: action)
        }
        let avoided = toastAvoidanceRect
        if avoided != lastToastAvoidance {
            lastToastAvoidance = avoided
            if let window { CmuxToastAvoidance.avoidanceChanged(in: window) }
        }
    }

    /// Shows (or with nil clears) the notice; VoiceOver hears it.
    public func showNotice(_ text: String?) { showNotice(text, action: nil) }

    /// Shows the notice with one action under it (a link-styled button).
    func showNotice(_ text: String?, action: HomeNoticeAction?) {
        let hadAction = noticeAction != nil
        noticeAction = text == nil ? nil : action
        noticeButton.isHidden = noticeAction == nil
        if let noticeAction {
            noticeButton.attributedTitle = NSAttributedString(string: noticeAction.title, attributes: [
                .font: Typography.caption, .foregroundColor: performWithTheme { Palette.accent }, .underlineStyle: NSUnderlineStyle.single.rawValue,
            ])
            noticeButton.setAccessibilityLabel(noticeAction.title)
        }
        guard text != notice || hadAction != (noticeAction != nil) else { return }
        notice = text
        noticeLabel.stringValue = text ?? ""
        noticeLabel.isHidden = text == nil
        noticeLabel.setAccessibilityLabel(text)
        if let text {
            NSAccessibility.post(element: noticeLabel, notification: .announcementRequested, userInfo: [.announcement: text])
        }
        layoutNotice()
    }

    /// The first-run panel shows only in an empty Chief conversation.
    func updateFirstRun() {
        // Meet Chief takes the empty Chief chat's front page while it shows.
        firstRun.isHidden = holdsFirstRun || welcomesInChat || chiefOnboarding.state != nil
            || !(transcript.isEmpty && transcript.conversationSummary?.kind(me: me) == .chief)
    }

    /// The typing hold gives back what it holds while the views are still in the old window. The view moves to the new
    /// window's resize-drag followers (`HomeNativeTranscriptView+PaneResize`): one off that list hears no drag.
    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        cursorHold?.remove(self)
        cursorHold = nil
        paneResizeGestureFollowerWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observers = []
        cursorHold = window.flatMap(HomeCursorRectHold.hold(for:))
        cursorHold?.add(self)
        if let linkPreviews {
            if window == nil || stopped { linkPreviews.coordinator.unregister(linkPreviews) } else { linkPreviews.coordinator.register(linkPreviews) }
        }
        guard let window else { return }
        // The toasts may have come or gone while the tab was out of the window.
        CmuxToastAvoidance.reservingViewMoved(self, to: window)
        if attachmentPreparer != nil { attachmentPanel?.warmWhenIdle() }  // the "+" opens without making a panel
        observers = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSWindow.didChangeOcclusionStateNotification].map { name in
            MainActorObservation(name, object: window) { [weak self] in self?.windowStateChanged() }
        }
        windowStateChanged()
        // A theme change while the tab was hidden (equal palettes return early).
        applyTheme()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    /// The theme's palette (the key window's, for every window) for the MessagesLab
    /// Fixture colours, and the first-run panel's colours.
    private func applyTheme() {
        let accent = accentOverride, style = bubbleStyle, chosen = bubbleColors
        var active = performWithTheme { HomeThemePalette.resolveInScope(active: true, style: style, accentOverride: accent) }.applying(chosen)
        if clearsBackground { active.background.alpha = 0 }
        // A chosen sent colour replaces MessagesLab's measured blue (and its white text).
        let measured = chosen.sent == nil && chosen.sentText == nil
            && performWithTheme { HomeThemePalette.usesMessagesBlueInScope(style: style, accentOverride: accent) }
        transcript.applyTheme(active: active, measuredAccent: measured)
        // The header's top fade (Debug Settings > Home > Top of the chat; the glass band by default,
        // HeaderGlass.swift), or no header and the rows' own short fade (HomeNativeTranscriptView+TopFade.swift).
        applyTopFadeStyle()
        performWithTheme {
            firstRun.applyColors(primary: Palette.textPrimary, secondary: Palette.textSecondary, tertiary: Palette.textTertiary, fill: Palette.elevatedBackground,
                                 hover: Palette.hoverFill, border: Palette.separator, attention: Palette.attention,
                                 danger: Palette.danger, done: Palette.highlight)
            chiefOnboarding.applyColors(bubbles: active, primary: Palette.textPrimary, secondary: Palette.textSecondary, tertiary: Palette.textTertiary,
                                        fill: Palette.elevatedBackground, hover: Palette.hoverFill, selection: Palette.selectionFill, inset: Palette.groupFill,
                                        border: Palette.separator, lit: Palette.litGlyph, danger: Palette.danger)
            noticeLabel.textColor = Palette.textSecondary
        }
        drop.highlight.applyTheme()
    }
}

/// Toasts stay clear of the composer and its buttons (the area below the
/// field's top edge).
extension HomeNativeTranscriptView: CmuxToastAvoiding {
    public var toastAvoidanceRect: NSRect {
        let top = transcript.fieldTop
        return NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
    }
}

/// What a launch's Home waits for before it shows (``HomeNativeTranscriptView/holdLaunchReveal(_:ready:)``).
public enum HomeLaunchWait: Hashable, Sendable {
    /// The conversation's first page is in.
    case page
    /// Meet Chief is placed, or known not to show.
    case chief
}
