#if canImport(UIKit)
import CmuxConversationCore
import CmuxConversationGeometry
public import CmuxMobileSupport
import CmuxSpinner
import GameController
import UIKit

/// Host-provided presentation details.
public struct ConversationPresentationOptions {
    public var placeholder: String?
    public var serviceTitle: String
    public var serviceSubtitle: String
    public var unreadCount: Int
    public var trailingSymbol: String
    /// Host customization; the default retains the Messages presentation.
    public var header: ConversationHeaderPresentation
    /// A conversation with no messages yet opens with the keyboard up, as a new message does in
    /// Messages. False for one that is a tab's root (Chief's): the app opens on it, and a keyboard
    /// nobody asked for would cover the tab bar.
    public var focusesComposerWhenEmpty: Bool
    /// Offers the photo or screenshot just taken over the composer ("Send photo?").
    public var suggestsRecentPhoto: Bool

    public init(
        placeholder: String? = nil,
        serviceTitle: String = "iMessage",
        serviceSubtitle: String? = nil,
        unreadCount: Int = 0,
        trailingSymbol: String = "video",
        header: ConversationHeaderPresentation = .init(),
        focusesComposerWhenEmpty: Bool = true,
        suggestsRecentPhoto: Bool = false
    ) {
        self.placeholder = placeholder
        self.serviceTitle = serviceTitle
        self.serviceSubtitle = serviceSubtitle ?? String(localized: "conversation.start.encrypted", defaultValue: "Encrypted", bundle: .module)
        self.unreadCount = unreadCount
        self.trailingSymbol = trailingSymbol
        self.header = header
        self.focusesComposerWhenEmpty = focusesComposerWhenEmpty
        self.suggestsRecentPhoto = suggestsRecentPhoto
    }
}

/// A Messages-style conversation over any `ConversationBackend`.
public final class ConversationViewController: UIViewController {
    public let store: ConversationStore
    public var onBack: (() -> Void)?
    /// Asked before anything the person made is sent: typed text from the Send button,
    /// the keyboard's Return key or the effect picker, a voice message, a poll, a
    /// scheduled message sent now. False holds the send; `retry` sends it after all.
    /// Chief asks for AI sharing consent here (App Review 5.1.2(i), ChiefAIConsent).
    public var sendGate: ((_ retry: @escaping () -> Void) -> Bool)?
    /// A send the store has no room for (``ConversationStore/sendRefusal(mediaBytes:)``): the
    /// message stays in the composer (a recording in its review) and the host says why.
    public var onSendRefused: ((ConversationSendRefusal) -> Void)?
    /// Room a host keeps under the header for its own pinned row (Chief's
    /// question bar, upstream request U8), as Messages pins a business
    /// chat's request under its navigation bar: the transcript starts this
    /// much lower, so no bubble is ever under the row, and the header (its
    /// back button above all) stays where it always is.
    public var headerAccessoryRoom: CGFloat = 0 {
        didSet {
            guard oldValue != headerAccessoryRoom, isViewLoaded else { return }
            view.setNeedsLayout()
        }
    }
    /// How far the message field rests below the bottom safe-area edge with no keyboard
    /// (``ConversationKeyboardPinGeometry/restingFieldDrop``): a host whose bottom safe area ends
    /// at its own bar adds it, and a gap, to keep the field off the bar.
    public static var restingFieldDrop: CGFloat { ConversationKeyboardPinGeometry.restingFieldDrop }
    /// The host says why the conversation is not connected somewhere else (Chief's root shows a
    /// toast for the link to the Mac, no Mac, or Chief not started there): the header's
    /// "Connecting…" line stays off while it does, so the screen says one thing.
    public var connectionStatusHidden = false {
        didSet {
            guard oldValue != connectionStatusHidden, isViewLoaded else { return }
            updateConnectionStatus()
        }
    }
    /// The header's bottom edge in this controller's view, below its
    /// "Connecting…" line while that shows (the line hangs under the name
    /// pill, past the header's frame): a host places its pinned row
    /// (``headerAccessoryRoom``) from here.
    public var headerMaxY: CGFloat {
        guard header.statusLabel.text != nil else { return header.frame.maxY }
        return max(header.frame.maxY, header.convert(header.statusLabel.frame, to: view).maxY + 2)
    }
    /// Where content may start under the header and a host's pinned row:
    /// the reply thread and a full composer field stop here.
    var contentTop: CGFloat { headerAccessoryRoom > 0 ? headerMaxY + headerAccessoryRoom : header.frame.maxY }
    /// Where the scroll indicator starts: under the header and a host's pinned row, or under the
    /// host's own chrome when the header is hidden (New Message's To: field).
    var indicatorChromeBottom: CGFloat { showsHeader ? contentTop : embeddedTopInset }
    /// Where the scroll indicator ends: the field's top edge, which sits 4 pt into the composer's
    /// container (`fieldBottom` below, the 16.71 pt rest in `updateInsets`).
    var indicatorComposerTop: CGFloat { composerContainer.frame.minY + 4 }
    /// Replaces the details page when the name or avatar is activated.
    public var onHeaderInfo: (() -> Void)?
    /// Runs only in the normal header state. Reply/edit/select still dismiss
    /// through their own close action. The view anchors a host's popover.
    public var onHeaderAction: ((UIView) -> Void)?
    /// A page menu on the header's trailing control: set, a tap there opens
    /// it (in the normal state; reply, edit and select still close through
    /// their X) and `onHeaderAction` is not called. For items that change
    /// (a disabled Zoom In), give it a `UIDeferredMenuElement.uncached`.
    public var headerActionMenu: UIMenu? {
        didSet { header.actionMenu = headerActionMenu }
    }
    /// Select mode's Forward button. The host presents New Message prefilled
    /// with the draft; when unset, a minimal placeholder sheet stands in.
    public var onForward: ((ConversationForwardDraft) -> Void)?
    /// A tapped link in a message: return true when the host handled it (a
    /// file preview); false, or unset, opens it with the system.
    public var onOpenLink: ((URL) -> Bool)?
    /// Reply with Selection. When set, the edit menu of a bubble's selected
    /// text offers "Reply with Selection", which ends the selection and hands
    /// the host the message and the selected words; the host usually answers
    /// with `beginReply(toMessageID:prefix:)` and a quote of them. When
    /// unset the menu is the system's alone, as before.
    public var onReplyWithSelection: (@MainActor (ConversationSelectionReply) -> Void)?
    /// The transcript and composer's text size, in place of the person's own
    /// Dynamic Type size (the host's zoom). nil, the default, follows the
    /// system. A change lays every row out again at the new size.
    public var textSize: ConversationTextSize? {
        didSet { if textSize != oldValue { applyTextSize() } }
    }
    /// This conversation's own bubble colours (Chat Colors): my bubbles'
    /// and theirs, fill and text. nil (or empty), the default, keeps
    /// Messages' colours. A change redraws every row.
    public var bubbleColors: ConversationBubbleColors? {
        didSet { if bubbleColors != oldValue { ConversationThemeOwners.changed(self) } }
    }
    let options: ConversationPresentationOptions

    let layout = ConversationTranscriptLayout()
    private(set) lazy var collectionView = TranscriptCollectionView(frame: .zero, collectionViewLayout: layout)
    /// The transcript's own scroll indicator: the reader's place in the conversation reached
    /// since it opened, not in the window of rows held (`ConversationViewController+ScrollKnob`).
    let scrollKnob = ConversationScrollKnobState()
    let header = ConversationHeaderView()
    /// The header's bottom: 92 pt below the safe top, or the compact bar's
    /// bottom in landscape.
    private lazy var headerBottom = header.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: ConversationHeaderView.contentHeight)
    /// The conversation background, behind the transcript (see +Background).
    let backdropView = ConversationBackdropView()
    weak var detailsController: ConversationDetailsViewController?
    let composer = ConversationComposerView()
    let composerContainer = ComposerHostView()
    var composerHeightConstraint: NSLayoutConstraint?
    /// Set while `composerDidTapSend` inserts the optimistic row.
    var pendingFlight: SendFlight?
    /// The rows that send inserts, named by its own change. Only these fly:
    /// what waited (`ConversationLiveChangeGate`) applies first and can
    /// insert another row of mine (one sent from my other device).
    var pendingFlightRowIDs: Set<String> = []
    var composerBottomConstraint: NSLayoutConstraint?
    /// Shown until the newest page arrives (slow links can take seconds).
    let initialSpinner = CmuxSpinnerView(side: 20, role: .page)
    lazy var cameraDelegate: ConversationMediaDelegate = {
        let delegate = ConversationMediaDelegate()
        delegate.controller = self
        return delegate
    }()
    let layoutCache = MessageLayoutCache()
    let audioPlayer = ConversationAudioPlayer()
    lazy var audioComposer = ConversationAudioComposer(controller: self)

    private(set) var rows: [ConversationRow] = []
    private(set) var rowIndex = ConversationRowIndex()
    /// Rows per message from the last build passes (see `ConversationRowMemo`).
    private let rowMemo = ConversationRowMemo()
    /// `rows.map(\.id)`, kept so each update does not walk the old row models.
    private var rowIDs: [String] = []
    /// What `rows` were built from: the store's transcript revision then,
    /// and the message that carried the delivery status. A live change
    /// rebuilds only the rows after what the store left alone since.
    private var rowsBase: RowsBase?
    private struct RowsBase {
        var revision: Int
        var statusMessageID: String?
    }
    /// What a send landing inside an update released, applied when that
    /// update's rebuild is done (see `sendFlightLanded`).
    private var releasedInsideUpdate: ConversationStoreChange?
    /// Height and leading spacing of each row, aligned with `rows` (NaN = not
    /// measured), valid for `rowMetricsKey`. An update re-measures only the
    /// rows it inserts or changes (and their followers' spacing), so a layout
    /// pass over a long transcript is a sum instead of a walk over row models.
    private var rowMetrics: [RowMetrics] = []
    private var rowMetricsKey: (width: CGFloat, margins: ConversationSideInsets, safe: ConversationSideInsets) = (0, .zero, .zero)
    /// When the layout pass in progress began (DEBUG probe; 0 when off).
    private var layoutPrepareStart: CFTimeInterval = 0
    /// Rows whose insertion should use a specific appearance on the next update.
    var appearances: [String: ConversationTranscriptLayout.Appearance] = [:]
    /// Outgoing rows hidden while their send animation flies.
    var flyingRowIDs: Set<String> = []
    /// Overlay views of in-flight sends, keyed by row.
    var activeFlights: [String: UIView] = [:]
    /// Incoming rows inserted by the current update, popped in after it applies.
    var arrivingRowIDs: [String] = []
    /// The incoming message replacing a typing indicator in the current change.
    var typingHandoffRowID: String?
    /// The typer's avatar (frame in the transcript, initials) leaving with the indicator.
    var typingAvatarHandoff: (frame: CGRect, initials: String)?
    private(set) var hasPositionedInitially = false
    /// The open is laying rows out off screen for spare cells (`warmCellPools`).
    private var isWarmingCellPools = false
    /// Rows already prefetched (see +Prefetch); reset when rows change.
    var prefetchedRange: Range<Int> = 0..<0
    /// The reuse class each message row last dequeued its cell with.
    /// A row's cell must be dequeued with the same identifier while UIKit
    /// still holds it (on screen or prefetched): reconfiguring an item with
    /// another identifier raises. See `messageReuseClass(for:height:)`.
    private var messageReuseClasses = ConversationReuseRegistry<ObjectIdentifier>()
    /// The catch-up arrow (see +CatchUp).
    let catchUpButton = UIButton(type: .custom)
    /// Between viewDidAppear and viewWillDisappear.
    var isOnScreen = false
    /// Live back-button count set by the host; overrides `options.unreadCount`.
    var backUnreadCount: Int?
    private var headerUnreadCount: Int { backUnreadCount ?? options.unreadCount }
    private var lastBottomInset: CGFloat = 0
    /// The transcript's size at the last layout pass (``followNewestAfterResize()``).
    private var lastTranscriptSize: CGSize = .zero
    /// Whether the reader is following the bottom. Only the reader's own
    /// scrolling (or a send) changes it; inset changes never do.
    var isPinnedToBottom = true
    #if DEBUG
    /// DEBUG lab: the scripted scroll, when the environment asks for one.
    var autoScrollDriver: ConversationAutoScrollDriver?
    /// DEBUG lab: the per-frame scroll recorder, when the environment asks for one.
    var scrollProbe: ConversationScrollProbe?
    /// DEBUG lab: transcript dynamics or a held 120 Hz, for device A/B runs.
    var transcriptDynamics: ConversationTranscriptDynamicsDriver?
    /// DEBUG bench: told of every transcript update (`benchOnUpdate`, +Bench).
    var benchUpdateObserver: ((ConversationBenchUpdate) -> Void)?
    #endif
    /// Draws the frame UIKit skips when a fling starts.
    private(set) lazy var decelerationFill = ConversationDecelerationFillDriver(collectionView: collectionView)
    /// A status-bar tap's animated scroll to the top (`ConversationScrollToTop`).
    /// Messages loads history only once it comes to rest at the spinner, so a
    /// page never lands under (and is never chased by) that animation.
    var scrollToTop = ConversationScrollToTop()
    var isScrollingToTop: Bool { scrollToTop.isRunning }
    /// Watches a running scroll to the top for the rest nothing reports.
    private let scrollToTopFrames = ConversationLiveFramePacer()
    /// Each side's own layout margin: the system margin plus that side's
    /// safe-area inset. Rows place incoming bubbles on the left one and
    /// outgoing bubbles on the right one; an iPhone Duo's vertical system
    /// bar (about 84 pt) is on one side only, so the two are never assumed
    /// equal. On an iPhone in portrait both are the system margin.
    var transcriptMargins: ConversationSideInsets {
        ConversationSideInsets(left: view.layoutMargins.left, right: view.layoutMargins.right)
    }
    /// The transcript's horizontal safe-area insets, for rows that span it
    /// (dates, notices, select mode's check circles, the swipe-left send times).
    var transcriptSafeSides: ConversationSideInsets {
        ConversationSideInsets(left: view.safeAreaInsets.left, right: view.safeAreaInsets.right)
    }

    // Interaction state (see +Gestures).
    var timestampReveal: CGFloat = 0
    /// How far outgoing bubbles travel at a full swipe-left reveal.
    var timestampRevealDistance: CGFloat = 58
    /// Swipe-left send times (see +TimestampDrawer).
    var timestampDrawer = TimestampDrawerPhysics(maxOffset: 58)
    var timestampDrawerEnabled = false
    var timestampDrawerRelease: TimestampDrawerPhysics.Release?
    /// The drawer pan's last translation change, to tell a resting release.
    var timestampDrawerLastMove: (translation: CGPoint, time: CFTimeInterval) = (.zero, 0)
    var timestampDrawerReleaseStart: CFTimeInterval?
    var timestampDrawerLink: CADisplayLink?
    /// A held bubble growing before its menu opens (`MessagePressTiming`).
    var pressedActions: MessageActionOverlay?
    var pressBeganUptime: TimeInterval = 0
    var pressStart: CGPoint = .zero
    /// When the latest transcript touch went down (system uptime).
    var touchDownUptime: TimeInterval?
    /// The press began on that touch (its bubble started growing).
    var pressClaimedTouch = false
    /// That press opened the menu, which takes the touch.
    var pressOpenedMenu = false
    /// When that press's finger lifted.
    var pressLiftUptime: TimeInterval?
    var replyDragRowID: String?
    var replyDragOffset: CGFloat = 0
    var replyHapticFired = false
    var replyTarget: ConversationMessage?
    var editingMessageID: String?
    /// The in-place editor while a message is being edited.
    var editOverlay: MessageEditOverlay?
    /// A row kept visible above the composer as insets change (the message
    /// being edited stays in view when the keyboard rises).
    var revealRowID: String?
    var isSelecting = false
    var selectedRowIDs: Set<String> = []
    /// The long-press menu's "Select": in-bubble text selection, if active.
    var textSelection: BubbleTextSelectionView?
    var photoDrawer: ConversationPhotoSheetController?
    var photoSheetLink: CADisplayLink?
    var pickedAssets: [String: UUID] = [:]
    /// Photos picked in the drawer that were still loading when it closed: they join the composer
    /// when they arrive (a pick confirmed at once, before its photo had loaded, is still attached).
    var assetsLoadingAfterClose: Set<String> = []
    /// "Send photo?" over the composer (``ConversationPresentationOptions/suggestsRecentPhoto``).
    var recentPhotoOffer: ConversationRecentPhotoOffer?
    /// A received video being read from the owner to play (one at a time).
    var loadingVideoID: String?
    /// The open Quick Look preview's data source (photos and documents).
    var quickLookPresenter: ConversationQuickLookPresenter?
    /// The photo viewer's zoom transition (the presented viewer holds it weakly).
    var photoTransition: ConversationPhotoZoomTransition?
    var drawerHeightConstraint: NSLayoutConstraint?
    /// Keyboard-relative base line of the composer (see `composerBottomConstraint`).
    let composerBase = UILayoutGuide()
    var composerDropConstraint: NSLayoutConstraint?
    /// The docked keyboard's top edge (or the bottom safe-area edge): the
    /// composer's base line hangs from it (see `MobileKeyboardDock`).
    private(set) var keyboardDock: MobileKeyboardDock!
    /// A pull down on the composer bar takes the keyboard with the finger (`MobileComposerPull`).
    var composerPull: MobileComposerPull?
    /// Height of the docked keyboard when fully shown, from its notifications.
    var dockedKeyboardHeight: CGFloat = 0
    /// Top edge of the keyboard's latest end frame, in view coordinates.
    var keyboardEndTop: CGFloat = .greatestFiniteMagnitude
    /// The composer's bottom edge after the last keyboard-following pass.
    var lastComposerBottom: CGFloat = 0
    /// A rotation or resize is under way (iOS 27 hides and reshows the
    /// keyboard around one).
    private var isTransitioningSize = false
    /// The scene left the foreground since the keyboard last showed
    /// (`ConversationKeyboardFocusPolicy.KeyboardHidden.sceneLeftSinceKeyboardShown`).
    private var sceneLeftSinceKeyboardShown = false
    var effects = ConversationEffectsState()

    /// The app's keyboard notifications (`MobileKeyboardDock`).
    private let keyboard: MobileKeyboardFrameTracker

    /// - Parameter keyboard: the app's keyboard tracker; without one the
    ///   conversation keeps its own.
    public init(store: ConversationStore, options: ConversationPresentationOptions = ConversationPresentationOptions(),
                keyboard: MobileKeyboardFrameTracker? = nil) {
        self.store = store
        self.options = options
        self.keyboard = keyboard ?? MobileKeyboardFrameTracker()
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public override func viewDidLoad() {
        #if DEBUG
        let benchOpenStart = ConversationBenchSections.begin()
        defer { ConversationBenchSections.end("open transcript viewDidLoad", since: benchOpenStart) }
        #endif
        super.viewDidLoad()
        ConversationFirstUseWarmUp.start()
        if traitCollection.displayScale > 0 { ConversationTheme.displayScale = traitCollection.displayScale }
        if textSize != nil { applyTextSize() }
        view.backgroundColor = ConversationTheme.background

        layout.dataSource = self
        collectionView.backgroundColor = ConversationTheme.background
        collectionView.contentInsetAdjustmentBehavior = .never
        // The indicator's insets are the whole of its track (`updateInsets`): no safe area on top.
        collectionView.automaticallyAdjustsScrollIndicatorInsets = false
        collectionView.keyboardDismissMode = .interactive
        collectionView.alwaysBounceVertical = true
        collectionView.dataSource = self
        collectionView.delegate = self
        attachScrollKnob()
        for reuseClass in 0..<ConversationReuseClass.count {
            collectionView.register(MessageCell.self, forCellWithReuseIdentifier: MessageCell.reuseID(class: reuseClass))
        }
        collectionView.register(TimestampCell.self, forCellWithReuseIdentifier: TimestampCell.reuseID)
        collectionView.register(LoadingCell.self, forCellWithReuseIdentifier: LoadingCell.reuseID)
        collectionView.register(ConversationStartCell.self, forCellWithReuseIdentifier: ConversationStartCell.reuseID)
        collectionView.register(TypingCell.self, forCellWithReuseIdentifier: TypingCell.reuseID)
        collectionView.register(SendLaterHeaderCell.self, forCellWithReuseIdentifier: SendLaterHeaderCell.reuseID)
        store.onScheduledActionFailed = { [weak self] in self?.presentScheduledActionFailure($0) }
        collectionView.register(SystemEventCell.self, forCellWithReuseIdentifier: SystemEventCell.reuseID)
        collectionView.register(UnavailabilityCell.self, forCellWithReuseIdentifier: UnavailabilityCell.reuseID)
        collectionView.accessibilityIdentifier = "conversation.transcript"
        collectionView.accessibilityLabel = ConversationAccessibilityText.transcript
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)

        composerContainer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(composerContainer)
        composer.translatesAutoresizingMaskIntoConstraints = false
        composer.delegate = self
        composer.onOpenAttachment = { [weak self] id, view in self?.openComposerAttachment(id, from: view) }
        composer.fieldFrameDidChange = { [weak self] in self?.updateComposerBacking() }
        composer.linkPreview.fetch = { [weak store] url in await store?.fetchLinkPreview(for: url) }
        if let placeholder = options.placeholder { composer.placeholderText = placeholder }
        composerContainer.addSubview(composer)

        header.translatesAutoresizingMaskIntoConstraints = false
        header.trailingSymbol = options.trailingSymbol
        header.presentation = options.header
        header.actionMenu = headerActionMenu
        header.setTrailingMode(.action, animated: false)
        header.onBack = { [weak self] in self?.handleBack() }
        header.onInfo = { [weak self] in self?.openInfo() }
        header.onTrailing = { [weak self] in self?.handleHeaderTrailing() }
        view.addSubview(header)
        applyHeaderVisibility()

        let keyboardDock = MobileKeyboardDock(view: view, usesBottomSafeArea: true, keyboard: keyboard)
        keyboardDock.trackInteractiveDismissal(of: collectionView)
        // A back swipe's hold ended with the keyboard gone (the swipe finished, or the keyboard did
        // not come back): as after the hide it held back.
        keyboardDock.onPopHoldReleased = { [weak self] in
            guard let self, !self.keyboard.isShown else { return }
            self.keyboardEndTop = self.view.bounds.maxY
            self.resignComposerIfKeyboardGone()
        }
        self.keyboardDock = keyboardDock
        let composerHeight = composer.heightAnchor.constraint(equalToConstant: composer.preferredHeight)
        composerHeightConstraint = composerHeight
        // `composerBottomConstraint` places a base line 4 pt above the docked keyboard
        // (or the safe area, or a drawer); the composer then sits `composerDrop`
        // below that line, which follows the keyboard's progress.
        view.addLayoutGuide(composerBase)
        let composerBottom = composerBase.bottomAnchor.constraint(equalTo: keyboardDock.guide.topAnchor, constant: -4)
        composerBottomConstraint = composerBottom
        let drop = composerContainer.bottomAnchor.constraint(equalTo: composerBase.bottomAnchor, constant: ConversationKeyboardPinGeometry.restDrop)
        composerDropConstraint = drop
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            header.topAnchor.constraint(equalTo: view.topAnchor),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            headerBottom,
            composerContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            composerContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            composerBottom,
            drop,
            composerBase.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            composerBase.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            composerBase.heightAnchor.constraint(equalToConstant: 0),
            composer.topAnchor.constraint(equalTo: composerContainer.topAnchor),
            // The container (and its scroll edge) spans the screen; the bar
            // stays inside each side's safe area (an iPhone Duo's vertical
            // system bar is on one side only; 0 on an iPhone in portrait).
            composer.leadingAnchor.constraint(equalTo: composerContainer.safeAreaLayoutGuide.leadingAnchor),
            composer.trailingAnchor.constraint(equalTo: composerContainer.safeAreaLayoutGuide.trailingAnchor),
            composer.bottomAnchor.constraint(equalTo: composerContainer.bottomAnchor),
            composerHeight,
        ])

        if #available(iOS 26.0, *) {
            // Both edges are UIKit's: the header is the top edge's container and the composer the
            // bottom's, and the transcript's safe area reaches the header's bottom (`edgeTopInset`),
            // so the pocket covers the whole floating header with or without a background.
            collectionView.topEdgeEffect.isHidden = false
            collectionView.topEdgeEffect.style = .soft
            let top = UIScrollEdgeElementContainerInteraction()
            top.scrollView = collectionView
            top.edge = .top
            header.addInteraction(top)
            collectionView.bottomEdgeEffect.style = .soft
            composer.addBottomEdge(for: collectionView, host: composerContainer)
        }

        installGestures()
        installComposerSwipeDown()
        installTimestampDrawer()
        installMentions()
        installAudio()
        installEffects()
        installBackground()
        initialSpinner.translatesAutoresizingMaskIntoConstraints = false
        initialSpinner.startAnimating()
        initialSpinner.accessibilityIdentifier = "conversation.initialLoading"
        view.insertSubview(initialSpinner, belowSubview: header)
        NSLayoutConstraint.activate([
            initialSpinner.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            initialSpinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismissPhotoDrawer() }
        }
        installCatchUp()
        observeKeyboardFrames()
        installTranslation()
        installRecentPhotoOffer()
        // A conversation opens on its newest message. The store can outlive its screen (a
        // Chief's session keeps it), and a reader who left from far up in history left the
        // window there: the next screen would open on that window's last message as if it were
        // the newest, with the new ones arriving out of sight below it.
        store.showNewest()
        store.claimPrimary(self) { [weak self] change in self?.storeDidChange(change) }
        store.prepareLiveMessage = { [weak self] message in self?.bubbleTextPreparation(for: message) }
        store.start()
        rebuild(change: .reset)
    }

    /// The header's trailing control (the page menu, or the X of reply, edit and select), for a
    /// host whose navigation bar carries it (``ConversationHeaderPresentation/systemBar``): it keeps
    /// its menu, its modes and its actions wherever it is placed.
    public var headerTrailingControl: UIButton { header.trailingButton }

    /// How far the header (and the transcript under it) rises above this controller's top safe
    /// area: a host whose navigation bar shows over the header's row
    /// (``ConversationHeaderPresentation/systemBar``) gives the bar's height, so the avatar sits on
    /// the bar's row as it sat between the header's own circles. A negative top
    /// `additionalSafeAreaInsets` does not do it: UIKit never takes a child's safe area below its
    /// parent's.
    public var headerLift: CGFloat {
        get { header.topLift }
        set {
            guard header.topLift != newValue else { return }
            header.topLift = newValue
            if isViewLoaded { view.setNeedsLayout() }
        }
    }

    /// The avatar's and name's action (the details, or ``onHeaderInfo``), for a host's bar.
    public func openHeaderInfo() { openInfo() }

    /// The conversation draws its own header, so it hides its navigation
    /// controller's bar. False when it is shown inside another screen that
    /// keeps its bar (New Message's existing conversation under To:). Never
    /// with ``ConversationHeaderPresentation/systemBar``: the bar is the host's.
    public var hidesNavigationBar = true
    /// Gives the store's updates back, for a screen shown inside another one and removed before
    /// the next screen over the same store takes them; a newer screen's claim is left alone.
    public func releaseStore() {
        store.releasePrimary(self)
    }
    /// False hides the conversation's own header and its top fade (New
    /// Message shows the conversation under its To: field, which names it).
    public var showsHeader = true {
        didSet { applyHeaderVisibility() }
    }

    private func applyHeaderVisibility() {
        guard isViewLoaded else { return }
        header.isHidden = !showsHeader
        if #available(iOS 26.0, *) {
            // Under its own header: the soft edge the header contains. Shown under another screen's
            // field (New Message's To:): the style New Message's list takes under the same field, as
            // under a navigation bar (ConversationComposeViewController.edgeStyle).
            collectionView.topEdgeEffect.isHidden = false
            collectionView.topEdgeEffect.style = showsHeader ? .soft : ConversationComposeViewController.edgeStyle
        }
        updateInsets()
    }

    /// Where the transcript starts while the header is hidden (``showsHeader``): the bottom of the
    /// host's own top element (New Message's To: field), in this view's coordinates.
    public var embeddedTopInset: CGFloat = 0 {
        didSet { if isViewLoaded, !showsHeader { updateInsets() } }
    }

    /// The transcript's scroll view, for a host that hangs its own element over the top edge
    /// (`UIScrollEdgeElementContainerInteraction`, `setContentScrollView`).
    public var transcriptScrollView: UIScrollView { collectionView }

    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        configureHeaderPlaceholder()
        // The developer switch, and VoiceOver, are read again each time the screen shows.
        scrollKnob.knob.refreshMode()
        // A host whose bar carries the header's items (``ConversationHeaderPresentation/systemBar``)
        // owns that bar: hiding it here as the page comes back in a pop (then the host showing it
        // again) cut the bar loose from the pop, so its items swapped at once on Back and a
        // cancelled back swipe left this page's items over the page that stayed (2026-12-10).
        if hidesNavigationBar, !options.header.systemBar { navigationController?.setNavigationBarHidden(true, animated: animated) }
        // In front: the theme takes this conversation's text size.
        ConversationThemeOwners.appeared(self)
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isOnScreen = true
        ReplySwipeIndicator.prewarm(traits: traitCollection)
        updateViewing()
        recentPhotoOffer?.begin()
        focusComposerIfEmpty()
        #if DEBUG
        if scrollProbe == nil, let probe = ConversationScrollProbe.fromEnvironment(controller: self) {
            scrollProbe = probe
            probe.start()
        }
        if transcriptDynamics == nil, let driver = ConversationTranscriptDynamicsDriver.fromEnvironment(controller: self) {
            transcriptDynamics = driver
            driver.start()
        }
        if autoScrollDriver == nil, let driver = ConversationAutoScrollDriver.fromEnvironment(controller: self) {
            autoScrollDriver = driver
            driver.start()
        }
        #endif
        startDecelerationFill()
    }

    /// DEBUG lab: `CMUX_UITEST_CONVERSATION_FILL=1` draws the frame UIKit
    /// skips at a fling's lift (see `ConversationDecelerationFillDriver`).
    /// Off by default: on the phone a caught fling read as a skipped frame
    /// and flickered; it waits for a device run that shows the skip.
    private func startDecelerationFill() {
        #if DEBUG
        guard transcriptDynamics?.dynamics != true, ProcessInfo.processInfo.environment["CMUX_UITEST_CONVERSATION_FILL"] == "1" else { return }
        decelerationFill.start()
        #endif
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isOnScreen = false
        store.endVisit()
        #if DEBUG
        scrollProbe?.stop()
        scrollProbe = nil
        #endif
    }

    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        ConversationThemeOwners.disappeared(self)
        recentPhotoOffer?.end()
        // A send still in the air when the conversation goes lands now:
        // other people's changes wait for it (`ConversationLiveChangeGate`).
        landAllFlights()
    }

    public override func viewDidLayoutSubviews() {
        #if DEBUG
        let benchOpenStart = ConversationBenchSections.begin()
        defer { ConversationBenchSections.end("transcript viewDidLayoutSubviews", since: benchOpenStart) }
        #endif
        super.viewDidLayoutSubviews()
        keyboardDock.refresh()
        // With the keyboard up Messages insets the composer by the system
        // layout margin (16 pt, 20 pt on Plus/Max-width iPhones).
        composer.keyboardSideInset = systemMinimumLayoutMargins.leading
        // As in Messages, a transcript drag takes the keyboard once the finger
        // reaches the field's top edge.
        // A pull on the bar holds its own padding until the finger lets go (`MobileComposerPull`).
        if composerPull?.isPulling != true {
            view.keyboardLayoutGuide.keyboardDismissPadding = ConversationKeyboardPinGeometry.dismissPadding(fieldHeight: composer.fieldHeight)
        }
        followKeyboardProgress()
        let headerHeight = header.heightBelowSafeTop
        if headerBottom.constant != headerHeight {
            headerBottom.constant = headerHeight
            view.layoutIfNeeded()
        }
        updateInsets()
        followNewestAfterResize()
        // A full field stops 3.3 pt below the header's bottom edge (and below a
        // host's pinned row), just under the name pill (Messages: field top 157.3 pt, pill bottom 148.6 pt).
        let fieldBottom = composerContainer.frame.maxY - 4
        composer.maximumFieldHeight = max(ConversationTheme.composerMinHeight, fieldBottom - contentTop - 3.3)
        restoreSideInsetPin()
        layoutReplyOverlay()
        updateComposerBacking()
    }

    public override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.displayScale > 0, traitCollection.displayScale != ConversationTheme.displayScale {
            ConversationTheme.displayScale = traitCollection.displayScale
            layoutCache.invalidateAll()
            invalidateRowMetrics()
            forgetAllMessageReuseIDs()
            collectionView.reloadData()
        }
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            ReplySwipeIndicator.prewarm(traits: traitCollection)
        }
        if previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle
            || previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            layoutCache.invalidateAll()
            invalidateRowMetrics()
            forgetAllMessageReuseIDs()
            collectionView.reloadData()
        }
        // Bold Text with a host size: the theme takes the new weight first
        // (and re-measures); otherwise rows re-measure here as before.
        if textSize != nil, previousTraitCollection?.legibilityWeight != traitCollection.legibilityWeight {
            ConversationThemeOwners.changed(self)
        }
        if traitCollection.changesTextMetrics(from: previousTraitCollection) {
            relayoutForTextMetrics()
        }
    }

    /// Dynamic Type, Bold Text, the host's text size or colours changed: every row
    /// re-measures at the new size.
    func relayoutForTextMetrics() {
        let followsNewest = isPinnedToBottom && hasPositionedInitially
        layoutCache.invalidateAll()
        invalidateRowMetrics()
        layout.invalidateLayout()
        forgetAllMessageReuseIDs()
        collectionView.reloadData()
        view.setNeedsLayout()
        // Messages keeps the newest message on the composer through a
        // text size change (iOS 27 sim, XS -> L -> AX3 -> AX5); the rows
        // above it grow or shrink. Without this the old offset stayed,
        // landing days back in the history.
        if followsNewest {
            view.layoutIfNeeded()
            collectionView.layoutIfNeeded()
            collectionView.setContentOffset(bottomOffset, animated: false)
        }
    }

    // MARK: Insets

    /// Keeps the last message directly above the composer and the first below
    /// the header. When the bottom inset changes (keyboard, composer growth)
    /// the visible content moves with it, unless the finger is driving.
    func updateInsets() {
        // Messages' transcript starts at its navigation bar's bottom, 157.33
        // pt on a Dynamic Island iPhone: 8 pt under the name pill, 3.33 under
        // the bottom of our header (iOS 26.5 and 27.0).
        // Landscape (compact bar): the transcript starts at the bar's bottom
        // (Messages 27, iPhone 17 Pro Max: content inset 78 = 24 + 54).
        let spacing = options.header.transcriptTopSpacing ?? (header.isCompact ? 0 : 10.0 / 3.0)
        let top = !showsHeader ? embeddedTopInset + max(0, spacing)
            : headerAccessoryRoom > 0 ? headerMaxY + headerAccessoryRoom : header.frame.maxY + max(0, spacing)
        collectionView.edgeTopInset = top
        // The last body rests 16.71 pt above the field (ChatKit's send
        // lands it there on iOS 26 and 27): the field sits 4 pt into the
        // container and the content ends 6 pt below the last row.
        let bottom = max(0, view.bounds.maxY - composerContainer.frame.minY) + 16.71 - 4 - 6 + translationIndicatorReserve + recentPhotoReserve
        // The scroll indicator runs from the header's bottom edge to the field's top edge
        // (`ScrollIndicatorEdges`, T28): the spacing under the header and the 16.71 pt the last
        // body rests above the field are the content's own. Every pass, before the content's
        // guard: the field moves with the keyboard and its own growth.
        collectionView.runVerticalIndicator(chromeBottom: indicatorChromeBottom, composerTop: indicatorComposerTop)
        let old = collectionView.contentInset
        guard old.top != top || old.bottom != bottom else { return }
        // Resting on the newest message counts as following it, whatever the
        // flag says (an interactive keyboard dismissal drags the content away
        // from the bottom mid-gesture, then settles back onto it).
        // (The end of a window that is away from the newest messages is not the bottom.)
        if !collectionView.isTracking, !collectionView.isDecelerating, hasPositionedInitially, store.isAtNewest, isNearBottom(tolerance: 2) {
            isPinnedToBottom = true
        }
        // Wherever the reader is, what sits right above the composer stays
        // right above it as the keyboard, drawer or composer changes the inset
        // (`ChatBottomPin`): pinned to the bottom it stays there, scrolled up
        // the content moves with the composer's top edge.
        collectionView.contentInset = UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
        collectionView.edgeBottomInset = bottom
        if old.top != top { layout.invalidateLayout() }
        let offsetBefore = collectionView.contentOffset.y
        defer { decelerationFill.contentShifted(by: collectionView.contentOffset.y - offsetBefore) }
        // The keyboard's own hide after a finger let go of it (a flick down the transcript, or a
        // release partway): UIKit starts that animation before it ends the pan, so the transcript
        // still reads as tracking in this pass, yet the finger no longer moves the keyboard. The
        // content rides the composer in that animation, from where the finger left it (as the
        // agent chat's `ChatKeyboardDock` does); a drag's own frames come with no animation.
        let keyboardLetGo = collectionView.isTracking && UIView.inheritedAnimationDuration > 0 && bottom != old.bottom
        if !collectionView.isTracking || keyboardLetGo, hasPositionedInitially {
            if isPinnedToBottom, !keyboardLetGo {
                // Inside the keyboard's animation, so the newest message
                // rides the keyboard with the composer, frame by frame.
                collectionView.contentOffset = bottomOffset
            } else {
                // Inside the keyboard's (or the composer's) animation too, so
                // the content rides the composer's top edge frame by frame.
                var offset = collectionView.contentOffset
                offset.y = ChatBottomPin.offset(offset.y, insetDelta: bottom - old.bottom,
                                                minOffset: -top, maxOffset: bottomOffset.y)
                if let id = revealRowID, let index = rowIndex[id], let frame = layout.frame(at: index) {
                    offset.y = min(max(offset.y, frame.maxY + bottom - collectionView.bounds.height), bottomOffset.y)
                }
                collectionView.contentOffset = offset
            }
        }
        lastBottomInset = bottom
    }

    /// The transcript took a new size (its first real one, when it was built off screen at a
    /// zero or interim size; a rotation) while the reader rests on the newest message: it stays
    /// on the newest. ``updateInsets()`` keeps it there only when an inset moves.
    private func followNewestAfterResize() {
        let size = collectionView.bounds.size
        guard size != lastTranscriptSize else { return }
        lastTranscriptSize = size
        guard hasPositionedInitially, isPinnedToBottom, !collectionView.isTracking, !collectionView.isDecelerating else { return }
        collectionView.layoutIfNeeded()
        collectionView.contentOffset = bottomOffset
    }

    /// 0 with the keyboard hidden, 1 when it is fully shown (the share of the
    /// docked keyboard above the bottom safe area); an interactive dismissal
    /// passes through every value in between.
    var keyboardProgress: CGFloat {
        let rest = view.bounds.maxY - view.safeAreaInsets.bottom
        let top = keyboardDock.guide.layoutFrame.minY
        guard top < rest - 0.5 else { return 0 }
        let travel = dockedKeyboardHeight - view.safeAreaInsets.bottom
        guard travel > 1 else { return 1 }
        return min(1, (rest - top) / travel)
    }

    /// The finger's location while it drags the transcript over a shown
    /// keyboard (an interactive dismissal moves the keyboard with it).
    /// A pull on the composer bar counts the same (`MobileComposerPull`).
    private var keyboardDragLocation: CGFloat? {
        let pull = composerPull.flatMap { $0.isPulling ? $0.pan : nil }
        guard pull != nil || collectionView.isTracking,
              keyboardEndTop < view.bounds.maxY - view.safeAreaInsets.bottom - 0.5 else { return nil }
        return (pull ?? collectionView.panGestureRecognizer).location(in: view).y
    }

    /// Applies the keyboard's position to the composer in the same layout
    /// pass (and so the same animation) that moves the keyboard guide; during
    /// an interactive dismissal, on every finger move.
    func followKeyboardProgress() {
        // A drawer in the keyboard's place keeps the composer on its base line.
        let p = photoDrawer == nil ? keyboardProgress : 0
        let restingGuideTop = view.bounds.maxY - view.safeAreaInsets.bottom
        let guideTop = keyboardDock.guide.layoutFrame.minY
        let keyboardTop = ConversationKeyboardPinGeometry.keyboardTop(
            guideTop: guideTop, restingGuideTop: restingGuideTop,
            screenBottom: view.bounds.maxY, dragLocation: keyboardDragLocation,
            dismissPadding: view.keyboardLayoutGuide.keyboardDismissPadding
        )
        let drop: CGFloat
        if photoDrawer != nil {
            drop = 0
        } else if let keyboardTop {
            drop = ConversationKeyboardPinGeometry.drop(keyboardTop: keyboardTop, guideTop: guideTop, restingGuideTop: restingGuideTop)
        } else {
            // The finger let go and UIKit already moved the guide: hold the
            // composer where it was until the keyboard's animation starts.
            drop = lastComposerBottom - (guideTop + (composerBottomConstraint?.constant ?? -4))
        }
        defer { lastComposerBottom = composerContainer.frame.maxY }
        guard composerDropConstraint?.constant != drop || composer.keyboardProgress != p else { return }
        composerDropConstraint?.constant = drop
        composer.keyboardProgress = p
        view.layoutIfNeeded()
    }

    private func observeKeyboardFrames() {
        let center = NotificationCenter.default
        center.addObserver(forName: UIResponder.keyboardDidHideNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                // A back swipe carries the screen and its keyboard away: the composer keeps the keyboard.
                guard self?.keyboardDock.isHoldingForPop == false else { return }
                self?.resignComposerIfKeyboardGone()
            }
        }
        center.addObserver(self, selector: #selector(keyboardShowsAfterSceneTrip), name: UIResponder.keyboardWillShowNotification, object: nil)
        center.addObserver(self, selector: #selector(keyboardShowsAfterSceneTrip), name: UIResponder.keyboardDidShowNotification, object: nil)
        center.addObserver(self, selector: #selector(sceneWillDeactivate(_:)), name: UIScene.willDeactivateNotification, object: nil)
        center.addObserver(self, selector: #selector(sceneDidActivate(_:)), name: UIScene.didActivateNotification, object: nil)
        center.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] note in
            let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            MainActor.assumeIsolated {
                guard let self, let end, !self.keyboardDock.isHoldingForPop else { return }
                // In this app's points (an iPhone app on an iPad gets the iPad's
                // keyboard in iPad points; see `MobileKeyboardDock`).
                let frame = self.keyboardDock.keyboardFrame(notified: end, showing: true)
                if frame.height > 0 { self.dockedKeyboardHeight = frame.height }
                if let window = self.view.window, frame.height > 0 {
                    self.keyboardEndTop = self.view.convert(frame, from: window.screen.coordinateSpace).minY
                }
            }
        }
        center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self] note in
            let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            MainActor.assumeIsolated {
                guard let self, let end, let window = self.view.window, !self.keyboardDock.isHoldingForPop else { return }
                let screen = window.screen.coordinateSpace
                let frame = self.view.convert(self.keyboardDock.keyboardFrame(notified: end), from: screen)
                self.keyboardEndTop = frame.height > 0 ? frame.minY : self.view.bounds.maxY
                // UIKit posts this inside the keyboard's animation. Ending an
                // interactive dismissal moves the guide there but lays out
                // later, outside it; laying out now lets the composer and
                // transcript ride the keyboard's remaining curve instead of
                // jumping (and leaves the composer at rest when the guide did
                // not move because the finger was already past the safe area).
                self.view.setNeedsLayout()
                self.layoutRidingKeyboardAnimation()
            }
        }
    }

    @objc private func keyboardShowsAfterSceneTrip() {
        sceneLeftSinceKeyboardShown = false
    }

    @objc private func sceneWillDeactivate(_ note: Notification) {
        guard let scene = note.object as? UIScene, scene === view.window?.windowScene else { return }
        sceneLeftSinceKeyboardShown = true
    }

    /// Back in front with the keyboard still up (Control Center, a banner or
    /// an alert never hid it): no late hide is coming, so a later dismissal
    /// resigns as usual.
    @objc private func sceneDidActivate(_ note: Notification) {
        guard let scene = note.object as? UIScene, scene === view.window?.windowScene, isViewLoaded else { return }
        let restingGuideTop = view.bounds.maxY - view.safeAreaInsets.bottom
        if keyboardDock.guide.layoutFrame.minY < restingGuideTop - 0.5 { sceneLeftSinceKeyboardShown = false }
    }

    /// Keyboard hidden means the composer is not first responder (see
    /// `ConversationKeyboardFocusPolicy`), whichever path hid it, so a
    /// single tap on the field always brings the keyboard back.
    private func resignComposerIfKeyboardGone() {
        let restingGuideTop = view.bounds.maxY - view.safeAreaInsets.bottom
        let state = ConversationKeyboardFocusPolicy.KeyboardHidden(
            composerIsFirstResponder: composer.textView.isFirstResponder,
            keyboardGuideAtRest: keyboardDock.guide.layoutFrame.minY >= restingGuideTop - 0.5,
            hardwareKeyboardAttached: GCKeyboard.coalesced != nil,
            sceneIsForegroundActive: view.window?.windowScene?.activationState == .foregroundActive,
            isTransitioningSize: isTransitioningSize,
            sceneLeftSinceKeyboardShown: sceneLeftSinceKeyboardShown
        )
        guard ConversationKeyboardFocusPolicy.composerResigns(after: state) else { return }
        composer.textView.resignFirstResponder()
    }

    public override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        isTransitioningSize = true
        // Messages keeps the newest message on the composer through a
        // rotation (iOS 27, iPhone 17 Pro Max); rows re-measure at the new
        // width, so the old offset would land elsewhere in the history.
        let followsNewest = isPinnedToBottom && hasPositionedInitially
        let widthChanges = size.width != view.bounds.width
        coordinator.animate(alongsideTransition: { [weak self] _ in
            guard let self else { return }
            // Visible cells were configured for the old width; the layout
            // re-measures rows but never reconfigures a cell it keeps.
            if widthChanges {
                self.forgetAllMessageReuseIDs()
                self.collectionView.reloadData()
            }
            guard followsNewest else { return }
            self.view.layoutIfNeeded()
            self.collectionView.layoutIfNeeded()
            self.collectionView.setContentOffset(self.bottomOffset, animated: false)
        }) { [weak self] _ in
            guard let self else { return }
            self.isTransitioningSize = false
            if followsNewest { self.isPinnedToBottom = true }
            self.relayoutForSideInsetsIfNeeded()
        }
    }

    // An iPhone Duo's vertical system bar arrives as a safe-area inset on one
    // side, and can appear or change sides with no change of width (the
    // layout's `shouldInvalidateLayout(forBoundsChange:)` never sees it).
    public override func viewLayoutMarginsDidChange() {
        super.viewLayoutMarginsDidChange()
        relayoutForSideInsetsIfNeeded()
    }

    public override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        relayoutForSideInsetsIfNeeded()
    }

    /// Re-lays the rows out when a side's margin or safe-area inset is no
    /// longer the one they were measured for. Nothing happens while the two
    /// sides are unchanged (an iPhone's never change in portrait); a size
    /// transition re-lays out on its own and checks again when it ends.
    private func relayoutForSideInsetsIfNeeded() {
        guard hasPositionedInitially, !isTransitioningSize, rowMetricsKey.width > 0,
              rowMetricsKey.margins != transcriptMargins || rowMetricsKey.safe != transcriptSafeSides else { return }
        sideInsetPin = isPinnedToBottom ? SideInsetPin.newest : captureAnchor().map(SideInsetPin.anchor)
        // Both callbacks report one change; the second finds it handled.
        rowMetricsKey = (rowMetricsKey.width, transcriptMargins, transcriptSafeSides)
        invalidateRowMetrics()
        layout.invalidateLayout()
        // Visible cells were configured for the old margins; the layout
        // re-measures rows but never reconfigures a cell it keeps.
        forgetAllMessageReuseIDs()
        // visible-only: a side inset changed (fold, rotation); reconfigures only the cells the collection view holds, never on scroll
        collectionView.reloadData()
        relayoutReplyThreadForSideInsets()
        view.setNeedsLayout()
    }

    /// What the next layout pass keeps in place after a side inset changed.
    private enum SideInsetPin {
        case newest
        case anchor(Anchor)
    }

    private var sideInsetPin: SideInsetPin?

    private func restoreSideInsetPin() {
        guard let pin = sideInsetPin else { return }
        sideInsetPin = nil
        collectionView.layoutIfNeeded()
        switch pin {
        case .newest:
            collectionView.setContentOffset(bottomOffset, animated: false)
            isPinnedToBottom = true
        case let .anchor(anchor):
            restore(anchor)
        }
    }

    /// Lays out inside the keyboard's animation, in an animation of our own.
    ///
    /// A nested animation inherits the keyboard's remaining duration and
    /// spring, so the composer and transcript still ride its curve. It keeps
    /// our views' animations out of UIKit's own block, though: when an
    /// interactive dismissal ends (a fling, or a release partway down),
    /// UIKit resigns the text view from that block's completion, and with
    /// the composer's animation joined to it that completion never ran. The
    /// keyboard left while the field stayed first responder, so tapping the
    /// field showed its edit menu instead of bringing the keyboard back.
    private func layoutRidingKeyboardAnimation() {
        // Rides the system keyboard's own animation; a let-go UIKit finishes in a
        // few frames gets a short ease instead of a cut (`MobileKeyboardRelease`).
        MobileKeyboardRelease.ride { self.view.layoutIfNeeded() }
    }

    var bottomOffset: CGPoint {
        let inset = collectionView.adjustedContentInset
        let y = max(-inset.top, collectionView.contentSize.height + inset.bottom - collectionView.bounds.height)
        return CGPoint(x: 0, y: y)
    }

    func isNearBottom(tolerance: CGFloat = 44) -> Bool {
        collectionView.contentOffset.y >= bottomOffset.y - tolerance
    }

    /// Tells the composer whether messages are behind its field now (`ConversationComposerBacking`):
    /// after a scroll, a layout pass and a change to the rows.
    func updateComposerBacking() {
        guard isViewLoaded, composer.window != nil else { return }
        let contentBottom = collectionView.convert(CGPoint(x: 0, y: collectionView.contentSize.height), to: composer).y
        composer.messagesAreBehindField = ConversationComposerBacking.messagesAreBehindField(
            contentBottom: contentBottom, fieldTop: composer.fieldGlass.frame.minY)
    }

    // MARK: Rows

    private func storeDidChange(_ change: ConversationStoreChange) {
        let probeStart = probeClock()
        probeChange(change)
        defer { probeSection(.storeDidChange, since: probeStart) }
        detailsController?.storeDidChange(change)
        announceArrivalBelowWindow()
        switch change {
        case .connection:
            updateConnectionStatus()
            if let info = store.info { header.configure(info: info, meID: store.meID, unreadCount: headerUnreadCount) } else { configureHeaderPlaceholder() }
            return
        case .readState:
            updateCatchUp()
            return
        case .background:
            applyBackground(animated: true)
            return
        case .draft:
            return
        case .older where store.older != .exhausted && store.hasLoadedNewest && rows.first == .loadingOlder:
            // A page request starting, retrying or failing changes no row
            // (the spinner row shows for any state short of exhausted), and
            // it starts inside a scroll frame: skip the full rebuild.
            return
        default:
            // The open reply thread reads the store itself, so it follows
            // even a change the live gate holds back from the transcript.
            defer { refreshReplyThread() }
            if pendingFlight != nil, case let .live(insertedRowIDs, sentByMe: true) = change {
                pendingFlightRowIDs = Set(insertedRowIDs)
            }
            // Live traffic waits while a landed page is measured, the finger
            // drags or a send flies (see `ConversationLiveChangeGate`);
            // anything else first applies what waited, so changes keep
            // their order.
            if liveGate.hold(change) { return }
            // A page waits while the scroll indicator is scrubbed (see
            // `ConversationPageLanding`), and pages after it join it.
            if change == .prepended, liveGate.isHoldingPage || pageLandingWaits() {
                liveGate.beginPageHold()
                probeRestore("wait")
                return
            }
            // Anything else applying now carries a waiting page with it.
            liveGate.endPageHold()
            applyTranscriptChange(change)
            if case .live = change { trimAfterArrival() }
            spendLiveFrame(after: change)
        }
    }

    /// Another person's change just applied: what arrives before the next display frame waits
    /// for it and lands as one update (see `ConversationLiveChangeGate`), so a burst costs one
    /// update a frame however many messages it carries.
    private func spendLiveFrame(after change: ConversationStoreChange) {
        switch change {
        case .live(_, sentByMe: false), .typing: break
        default: return
        }
        liveGate.spendFrame()
        liveFrames.start { [weak self] in self?.liveFrameBegan() ?? false }
    }

    /// A display frame began after another person's change: applies what arrived since, and
    /// returns whether the frame after is wanted (something applied in this one).
    private func liveFrameBegan() -> Bool {
        switch windowTrim.beginFrame(isBusy: liveGate.held != nil || isPageOnItsWay) {
        case .trim:
            // This frame is the trim's (`ConversationWindowTrimPacing`): other people's changes
            // wait for the next one, as after a change of theirs, and so does a measured page
            // (`measureAhead`). On the next turn: after everything this display frame began with.
            liveGate.spendFrame()
            Task { @MainActor [weak self] in self?.trimWindowInItsFrame() }
            return true
        case .release:
            // Each goes on from where it waited, on the next turns of the main thread.
            let landings = landingsAfterWindowTrim
            landingsAfterWindowTrim = []
            for landing in landings { landing.resume() }
            // The page the trim held back (`ConversationWindowTrimPacing.holdsPages`).
            maybeLoadOlder()
            maybeLoadNewer()
        case .free:
            break
        }
        guard let held = liveGate.beginFrame() else { return windowTrim.wantsFrame }
        rebuild(change: held)
        if case .live = held { trimAfterArrival() }
        liveGate.spendFrame()
        return true
    }

    /// Applies a transcript change, after what the live gate held.
    private func applyTranscriptChange(_ change: ConversationStoreChange) {
        if let held = liveGate.release() {
            if change == .prepended || change == .appended {
                // An older page landed while other people's changes
                // waited (under the finger, or behind a page being
                // measured). The store holds both, so neither the live
                // rows nor the page's splice match the rows on screen:
                // one full build lands them together as a page, measured
                // ahead, with no motion (what waited shows in place).
                rebuild(change: change, measured: nil, splice: nil, generation: nil, builtFrom: nil, fullBuild: true)
                return
            }
            rebuild(change: held)
        }
        rebuild(change: change)
    }

    /// An older page lands with no motion, the reader's rows held where they are. When other
    /// people's messages waited behind it (`applyTranscriptChange` builds them into the page),
    /// a reader following the newest message would be left above them, the new message under
    /// the composer until the next arrival: they end on it, as after any arrival.
    private func followBottomAfterPage() {
        guard isPinnedToBottom, store.isAtNewest, hasPositionedInitially, !collectionView.isTracking,
              !collectionView.isDecelerating, activeFlights.isEmpty, pendingFlight == nil else { return }
        let bottom = bottomOffset
        guard collectionView.contentOffset.y < bottom.y - 0.5 else { return }
        UIView.performWithoutAnimation {
            collectionView.contentOffset = bottom
            collectionView.layoutIfNeeded()
        }
    }

    /// Whether a landed page waits now (see `ConversationPageLanding`).
    func pageLandingWaits() -> Bool {
        ConversationPageLanding.waits(
            isTracking: collectionView.isTracking,
            isDecelerating: collectionView.isDecelerating,
            offsetY: collectionView.contentOffset.y,
            topInset: collectionView.adjustedContentInset.top,
            isScrollingToTop: isScrollingToTop
        )
    }

    // MARK: Scroll to the top

    /// A status-bar tap: UIKit starts its scroll to the top of what is loaded.
    private func beginScrollToTop() {
        scrollToTop.begin(at: CACurrentMediaTime(), offsetY: collectionView.contentOffset.y)
        scrollToTopFrames.start { [weak self] in self?.scrollToTopFrame() ?? false }
    }

    /// A display frame during the scroll: one that stopped moving is over
    /// (something cancelled UIKit's animation, which then reports nothing).
    private func scrollToTopFrame() -> Bool {
        if scrollToTop.hasRested(at: CACurrentMediaTime(), offsetY: collectionView.contentOffset.y) {
            endScrollToTop(stoppingAt: collectionView.contentOffset.y)
        }
        return isScrollingToTop
    }

    /// The scroll to the top is over (`ConversationScrollToTop`).
    /// `stoppingAt`: UIKit's animation may have frames left, and ends here at
    /// that offset, so none of them moves the transcript after a page lands.
    /// `landing`: a page that waited lands now, and the page above is asked
    /// for; false from inside a transcript update or the scroll view's own
    /// update, which do both themselves.
    func endScrollToTop(stoppingAt offsetY: CGFloat? = nil, landing: Bool = true) {
        guard isScrollingToTop else { return }
        scrollToTop.end()
        scrollToTopFrames.stop()
        // The scroll indicator showed for the scroll: its rest begins.
        scrollKnob.knob.rested()
        if let offsetY {
            collectionView.setContentOffset(CGPoint(x: collectionView.contentOffset.x, y: offsetY), animated: false)
        }
        guard landing else { return }
        landHeldPageIfFree()
        maybeLoadOlder()
    }

    /// Lands a page that waited, with what waited for it, once nothing
    /// makes it wait: it keeps the reader's anchor as any landing does.
    func landHeldPageIfFree() {
        guard liveGate.isHoldingPage, !pageLandingWaits() else { return }
        liveGate.endPageHold()
        applyTranscriptChange(.prepended)
    }

    /// From a scroll callback: lands a waiting page on the next turn of the
    /// main run loop, outside the scroll view's own update.
    private func scheduleHeldPageLanding() {
        guard liveGate.isHoldingPage, !isHeldPageLandingScheduled, !pageLandingWaits() else { return }
        isHeldPageLandingScheduled = true
        Task { [weak self] in
            guard let self else { return }
            self.isHeldPageLandingScheduled = false
            self.landHeldPageIfFree()
        }
    }

    /// One of my sends took off: other people's changes wait for it to land
    /// (see `ConversationLiveChangeGate`).
    func sendFlightTookOff() {
        liveGate.beginFlight()
    }

    /// One of my sends landed: what waited for it applies now, with its own
    /// motion. A flight landing inside an update (a send failing as it
    /// applies) defers it until that rebuild is done and its rows are the
    /// base (`releasedInsideUpdate`).
    func sendFlightLanded(insideUpdate: Bool) {
        guard let held = liveGate.endFlight() else { return }
        if insideUpdate {
            releasedInsideUpdate = releasedInsideUpdate.map { ConversationLiveChangeGate.merged($0, held) } ?? held
            return
        }
        rebuild(change: held)
    }

    func rebuild(change: ConversationStoreChange) {
        rebuild(change: change, measured: nil, splice: nil, generation: nil, builtFrom: nil)
    }

    /// `measured` carries rows a measure-ahead built from the store as it
    /// still is (see `measureAhead`), so the landing frame does not build
    /// every row of the transcript again.
    /// `splice` describes `measured` when it was built from the page alone
    /// (see `ConversationRowBuilder.rowsAfterPrepend`).
    /// `generation` is the row memo pass `measured` came from, and
    /// `builtFrom` the store's transcript revision and status message when
    /// it was built (live changes held meanwhile are not in it).
    /// `fullBuild` skips the page splice (see `storeDidChange`).
    private func rebuild(change: ConversationStoreChange, measured: [ConversationRow]?, splice: ConversationPrependRows?, generation: Int?, builtFrom: RowsBase?, fullBuild: Bool = false) {
        let probeStart = probeClock()
        defer { probeSection(.rebuild, since: probeStart) }
        rebuildSerial &+= 1
        // Kept messages from an earlier run show at once; the server's page replaces them.
        if store.hasLoadedNewest || store.isShowingKeptTranscript, initialSpinner.isAnimating {
            initialSpinner.stopAnimating()
            initialSpinner.isHidden = true
        }
        var splice = splice
        var generation = generation
        var tail: ConversationTailRows?
        let builtFrom = builtFrom ?? RowsBase(revision: store.transcriptRevision, statusMessageID: ConversationRowBuilder.statusMessageID(store: store))
        let newRows: [ConversationRow]
        let probeBuild = probeClock()
        if let measured {
            newRows = measured
        } else if isLiveOrTyping(change), hasPositionedInitially, let base = rowsBase, rowIDs.count == rows.count,
                  let built = ConversationRowBuilder.rowsAfterLiveChange(
                    store: store, previous: rows, index: { [rowIndex] in rowIndex[$0] },
                    unchanged: store.unchangedMessagePrefix(since: base.revision), statusMessageID: base.statusMessageID,
                    memo: rowMemo
                  ) {
            // A live change: only the rows at the end are built.
            assert(built.rows == ConversationRowBuilder.rows(store: store), "rows after a live change differ from a full build")
            newRows = built.rows
            tail = built
        } else if change == .prepended, hasPositionedInitially, !fullBuild, let built = ConversationRowBuilder.rowsAfterPrepend(store: store, previous: rows, index: { [rowIndex] in rowIndex[$0] }) {
            // An older page: only its rows and the boundary are built.
            assert(built.rows == ConversationRowBuilder.rows(store: store), "rows after a landed page differ from a full build")
            newRows = built.rows
            splice = built
        } else {
            newRows = ConversationRowBuilder.rows(store: store, memo: rowMemo)
            generation = rowMemo.generation
        }
        if measured == nil { probeSection(.build, since: probeBuild) }
        if measured == nil, change == .prepended || change == .appended,
           measureAhead(newRows, change: change, splice: splice, generation: generation, builtFrom: builtFrom) { return }
        apply(newRows, change: change, splice: splice, tail: tail, generation: generation)
        rowsBase = builtFrom
        if change == .appended {
            // The window's end moved: the reader follows the bottom only at the newest message.
            isPinnedToBottom = store.isAtNewest && isNearBottom(tolerance: 44)
            // A reader still near the new end wants the page after it.
            maybeLoadNewer()
        }
        if change == .prepended { followBottomAfterPage() }
        if change == .prepended || change == .appended { boundWindowSoon() }
        updateCatchUp()
        if let info = store.info, header.window != nil, !hasConfiguredHeader {
            hasConfiguredHeader = true
            configuredHeaderTitle = info.title
            header.configure(info: info, meID: store.meID, unreadCount: headerUnreadCount)
        } else if let info = store.info, hasConfiguredHeader, info.title != configuredHeaderTitle {
            // "… named the conversation": the header takes the new name.
            configuredHeaderTitle = info.title
            header.configure(info: info, meID: store.meID, unreadCount: headerUnreadCount)
        }
        maybeLoadOlder()
        maybeLoadNewer()
        focusComposerIfEmpty()
        if let released = releasedInsideUpdate {
            releasedInsideUpdate = nil
            if !liveGate.hold(released) { rebuild(change: released) }
        }
    }

    /// A landed page's rows are measured off the main thread before they
    /// are applied, so the frame that shows them only places them. Returns
    /// whether the rows wait for that (the measured rows rebuild again).
    private func measureAhead(_ newRows: [ConversationRow], change: ConversationStoreChange, splice: ConversationPrependRows?, generation: Int?, builtFrom: RowsBase) -> Bool {
        let width = collectionView.bounds.width
        let margins = transcriptMargins
        guard hasPositionedInitially, width > 0 else { return false }
        let probeStart = probeClock()
        defer { probeSection(.measureAhead, since: probeStart) }
        var fresh: [MessageRowModel] = []
        // Rows taken unchanged from the transcript are not new.
        for row in newRows[..<(splice?.reused.lowerBound ?? newRows.count)] {
            if case let .message(model) = row, rowIndex[model.rowID] == nil { fresh.append(model) }
        }
        let pending = layoutCache.unmeasured(fresh, width: width, margins: margins)
        guard pending.count >= Self.measureAheadMinimum else { return false }
        measureGeneration += 1
        let generation = measureGeneration
        // Every row change goes through `rebuild`; while none comes before
        // the measuring ends, these rows are still the store's rows.
        let serial = rebuildSerial
        let traits = collectionView.traitCollection
        let themeEpoch = ConversationTheme.themeEpoch
        let work = MeasureWork(models: pending)
        liveGate.beginMeasuring()
        Task { [weak self] in
            let measured = await Task.detached(priority: .userInitiated) {
                var result: [MessageLayoutCache.Measured] = []
                result.reserveCapacity(work.models.count)
                traits.performAsCurrent {
                    for model in work.models {
                        result.append(MessageLayoutCache.measure(model, width: width, margins: margins))
                    }
                }
                return MeasuredBatch(items: result)
            }.value
            guard let self else { return }
            let probeStart = self.probeClock()
            // Measured under a text size or colours that changed since: measured again in place.
            if themeEpoch == ConversationTheme.themeEpoch {
                self.layoutCache.adopt(measured.items, width: width, margins: margins)
            }
            self.probeSection(.measured, since: probeStart)
            // The window's trim has this display frame to itself: the page lands in the next
            // (`ConversationWindowTrimPacing`). The trim reset the rows, so what was measured
            // here is not this landing's any more (`serial`): the rows are built again, measured.
            if self.windowTrim.isTrimFrame {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    self.landingsAfterWindowTrim.append(continuation)
                }
            }
            guard generation == self.measureGeneration else { return }
            let current = serial == self.rebuildSerial
            // The scrub began while the page was measured: it waits, and
            // lands measured (`layoutCache` keeps what was measured here).
            if self.pageLandingWaits() {
                self.liveGate.beginPageHold()
                _ = self.liveGate.finishMeasuring()
                self.probeRestore("wait")
                return
            }
            let held = self.liveGate.finishMeasuring()
            self.rebuild(change: change, measured: current ? newRows : nil, splice: current ? splice : nil, generation: current ? generation : nil, builtFrom: current ? builtFrom : nil)
            // What arrived meanwhile follows the page, with its own motion
            // (or waits again, when the store had another page to measure).
            if let held, !self.liveGate.hold(held) { self.rebuild(change: held) }
        }
        return true
    }

    /// A live message's bubble text, built and measured off the main
    /// thread before the store applies the message, so the frame that
    /// inserts it finds both in `BubbleTextCache`. Only rows whose text is
    /// the message's own (no translation, link card, poll or audio) are
    /// readied; any other row builds its text as before.
    private func bubbleTextPreparation(for message: ConversationMessage) -> (@Sendable () async -> Void)? {
        let width = collectionView.bounds.width
        guard width > 0, let inputs = ConversationBubbleInputs.live(message, meID: store.meID),
              store.translations.presentation(for: message) == nil else { return nil }
        let margins = transcriptMargins
        let traits = collectionView.traitCollection
        return {
            await Task.detached(priority: .userInitiated) {
                traits.performAsCurrent {
                    let body = MessageCellLayout.attributedBody(inputs)
                    _ = BubbleTextCache.shared.size(of: body, width: MessageCellLayout.bubbleTextWidth(width: width, margins: margins))
                }
            }.value
        }
    }

    /// Fewer new rows than this measure in place (a page is 50).
    static let measureAheadMinimum = 8
    private var measureGeneration = 0
    private var liveGate = ConversationLiveChangeGate()
    private let liveFrames = ConversationLiveFramePacer()
    private var isHeldPageLandingScheduled = false
    /// The window's trim, a display frame to itself (`ConversationWindowTrimPacing`).
    private var windowTrim = ConversationWindowTrimPacing()
    /// The trim that waits was asked for by an arriving message (`trimAfterArrival`).
    private var windowTrimIsAfterArrival = false
    /// The newest acknowledged message the store had at its last change (`announceArrivalBelowWindow`).
    var newestHeardSeq: Int?
    /// Measured pages that wait for the trim's frame to end.
    private var landingsAfterWindowTrim: [CheckedContinuation<Void, Never>] = []
    private var rebuildSerial = 0

    /// The header's "Connecting…" line while the store is not connected, unless the host says why
    /// itself (``connectionStatusHidden``).
    func updateConnectionStatus() {
        let connecting = store.connection != .connected && !connectionStatusHidden
        header.setConnectionStatus(connecting ? String(localized: "conversation.header.connecting", defaultValue: "Connecting…", bundle: .module) : nil)
        // A host's pinned row sits under that line: it moves with it.
        parent?.view.setNeedsLayout()
    }

    /// Until the store names the conversation, the host's placeholder
    /// (``ConversationHeaderPresentation/placeholder``): its name and avatar instead of a blank
    /// header. The store's info replaces it the first time rows apply with it.
    func configureHeaderPlaceholder() {
        guard store.info == nil, let placeholder = options.header.placeholder else { return }
        let me = store.meID ?? placeholder.participants.first(where: \.isMe)?.id
        header.configure(info: placeholder, meID: me, unreadCount: headerUnreadCount)
    }

    private var hasConfiguredHeader = false
    private var configuredHeaderTitle: String?
    private var didFocusEmptyConversation = false

    /// A conversation with no messages yet opens with the keyboard up, as a
    /// new message does in Messages.
    func focusComposerIfEmpty() {
        guard options.focusesComposerWhenEmpty, !didFocusEmptyConversation, store.hasLoadedNewest, store.older == .exhausted,
              store.messages.isEmpty, view.window != nil else { return }
        didFocusEmptyConversation = true
        composer.textView.becomeFirstResponder()
    }

    private struct Anchor {
        var rowID: String
        var offsetFromTop: CGFloat
    }

    /// The anchor is the bubble, not the row: a row can gain or lose its
    /// sender name or reply quote when neighbors change (for example when an
    /// older page joins it to a run), and the bubble must not move.
    private func bubbleTop(at index: Int) -> CGFloat? {
        guard index < rows.count, case let .message(model) = rows[index], let frame = layout.frame(at: index) else { return nil }
        let content = layoutCache.layout(for: model, width: collectionView.bounds.width, margins: transcriptMargins).contentFrame
        return frame.minY + content.minY
    }

    private func captureAnchor() -> Anchor? {
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        let candidates = collectionView.indexPathsForVisibleItems.sorted { $0.item < $1.item }
        for indexPath in candidates {
            guard indexPath.item < rows.count, let frame = layout.frame(at: indexPath.item),
                  case .message = rows[indexPath.item], frame.maxY > top,
                  let bubbleTop = bubbleTop(at: indexPath.item) else { continue }
            return Anchor(rowID: rows[indexPath.item].id, offsetFromTop: bubbleTop - collectionView.contentOffset.y)
        }
        return nil
    }

    private func restore(_ anchor: Anchor?) {
        guard let anchor else { return probeRestore("miss") }
        guard let index = rowIndex[anchor.rowID], let bubbleTop = bubbleTop(at: index) else { return probeRestore("lost") }
        var offset = collectionView.contentOffset
        offset.y = bubbleTop - anchor.offsetFromTop
        collectionView.contentOffset = offset
        probeRestore(String(format: "y=%.1f", collectionView.contentOffset.y))
    }

    /// What an update changes, in old and new row positions.
    private struct RowDiff {
        var newIDs: [String]
        var deleted: [IndexPath]
        var inserted: [IndexPath]
        /// One row that changed place, from its old to its new index.
        var moved: (from: Int, to: Int)?
        var structural: Bool
        var updated: [IndexPath]
        /// Whether a row is among the new rows.
        var contains: (String) -> Bool
        /// Brings `rowIndex` from the old rows to the new ones.
        var updateIndex: (inout ConversationRowIndex) -> Void
        /// The new rows' metrics (nil: measure every row again).
        var metrics: [RowMetrics]?
    }

    /// `unchanged`: rows known to be the ones on screen (no comparison needed).
    private func diff(_ newRows: [ConversationRow], unchanged: Set<String>) -> RowDiff {
        let oldIDs = rowIDs
        let newIDs = newRows.map(\.id)
        var newIndex: [String: Int] = [:]
        newIndex.reserveCapacity(newIDs.count)
        for (index, id) in newIDs.enumerated() { newIndex[id] = index }
        let oldIndex = rowIndex
        let deleted = oldIDs.enumerated().compactMap { newIndex[$0.element] == nil ? IndexPath(item: $0.offset, section: 0) : nil }
        let inserted = newIDs.enumerated().compactMap { oldIndex[$0.element] == nil ? IndexPath(item: $0.offset, section: 0) : nil }
        let commonOld = oldIDs.filter { newIndex[$0] != nil }
        let commonNew = newIDs.filter { oldIndex[$0] != nil }
        // Changed rows are refreshed after the structural batch applies, with
        // post-update paths: inside a batch, reconfigure would dequeue against
        // the new data at a pre-update path and hit a different row kind.
        // One row changing place (Try Again sends a failed message again, so
        // it moves to the bottom) moves in the batch instead of reloading all.
        let moved = Self.singleMove(from: commonOld, to: commonNew)
        let structural = commonOld == commonNew || moved != nil
        var updated: [IndexPath] = []
        if structural {
            for id in commonNew where !unchanged.contains(id) {
                guard let o = oldIndex[id], let n = newIndex[id], rows[o] != newRows[n] else { continue }
                updated.append(IndexPath(item: n, section: 0))
            }
        }
        let movedPlaces = moved.flatMap { id in oldIndex[id].flatMap { from in newIndex[id].map { (from, $0) } } }
        return RowDiff(
            newIDs: newIDs, deleted: deleted, inserted: inserted, moved: movedPlaces, structural: structural, updated: updated,
            contains: { newIndex[$0] != nil },
            updateIndex: { $0 = ConversationRowIndex(newIndex) },
            metrics: structural ? carriedRowMetrics(newIDs: newIDs, oldIndex: { oldIndex[$0] }, updated: updated) : nil
        )
    }

    /// The diff of an older page landing (`splice`): only the rows above the
    /// kept transcript, and the few rows rebuilt in it, are compared. Nil
    /// when the rows do not line up as `splice` says.
    private func prependDiff(_ newRows: [ConversationRow], splice: ConversationPrependRows) -> RowDiff? {
        let oldIDs = rowIDs
        let keep = splice.keptFrom
        let start = splice.reused.lowerBound
        guard keep <= oldIDs.count, splice.reused.upperBound == newRows.count, newRows.count - start == oldIDs.count - keep else { return nil }
        let prefixIDs = newRows[..<start].map(\.id)
        var oldPrefix: [String: Int] = [:]
        for index in 0..<keep { oldPrefix[oldIDs[index]] = index }
        var newPrefix: [String: Int] = [:]
        for (index, id) in prefixIDs.enumerated() { newPrefix[id] = index }
        // Each id once, and none of the page's rows already further down.
        guard oldPrefix.count == keep, newPrefix.count == start,
              !prefixIDs.contains(where: { id in rowIndex[id].map { $0 >= keep } ?? false }) else { return nil }
        let commonOld = oldIDs[..<keep].filter { newPrefix[$0] != nil }
        let commonNew = prefixIDs.filter { oldPrefix[$0] != nil }
        guard commonOld == commonNew else { return nil }
        let shift = start - keep
        var updated: [IndexPath] = []
        for id in commonNew {
            guard let o = oldPrefix[id], let n = newPrefix[id], rows[o] != newRows[n] else { continue }
            updated.append(IndexPath(item: n, section: 0))
        }
        for n in splice.rebuilt where rows[n - shift] != newRows[n] {
            updated.append(IndexPath(item: n, section: 0))
        }
        // Metrics as `carriedRowMetrics` gives them, from the old prefix and
        // the old metrics of the kept rows.
        var metrics: [RowMetrics]?
        if rowMetrics.count == rows.count {
            let changed = Set(updated.map(\.item))
            var carried = [RowMetrics](repeating: RowMetrics(), count: start)
            var previousOld: Int?
            for (index, id) in prefixIDs.enumerated() {
                let old = oldPrefix[id]
                defer { previousOld = changed.contains(index) ? nil : old }
                guard let old, !changed.contains(index) else { continue }
                carried[index].height = rowMetrics[old].height
                let samePredecessor = index == 0 ? old == 0 : previousOld.map { $0 == old - 1 } ?? false
                if samePredecessor { carried[index].spacing = rowMetrics[old].spacing }
            }
            carried.append(contentsOf: rowMetrics[keep...])
            if start < carried.count, previousOld != keep - 1 { carried[start].spacing = .nan }
            for n in changed where n >= start {
                carried[n] = RowMetrics()
                if n + 1 < carried.count { carried[n + 1].spacing = .nan }
            }
            metrics = carried
        }
        let oldPrefixIDs = oldIDs[..<keep]
        return RowDiff(
            newIDs: prefixIDs + oldIDs[keep...],
            deleted: (0..<keep).filter { newPrefix[oldIDs[$0]] == nil }.map { IndexPath(item: $0, section: 0) },
            inserted: (0..<start).filter { oldPrefix[prefixIDs[$0]] == nil }.map { IndexPath(item: $0, section: 0) },
            moved: nil, structural: true, updated: updated,
            contains: { [rowIDs] id in newPrefix[id] != nil || (oldPrefix[id] == nil && rowIDs.contains(id)) },
            updateIndex: { $0.replacePrefix(oldPrefixIDs, with: prefixIDs) },
            metrics: metrics
        )
    }

    /// The diff of a live change built from the end (`tail`): only the rows
    /// from `tail.kept` on, and the few rows rebuilt above, are compared.
    /// Nil when the rows do not line up as `tail` says, or rows reorder.
    private func tailDiff(_ newRows: [ConversationRow], tail: ConversationTailRows) -> RowDiff? {
        let oldIDs = rowIDs
        let keep = tail.kept
        guard keep <= oldIDs.count, keep <= newRows.count else { return nil }
        let oldTail = oldIDs[keep...]
        let newTail = newRows[keep...].map(\.id)
        var oldPlaces: [String: Int] = [:]
        for (offset, id) in oldTail.enumerated() { oldPlaces[id] = keep + offset }
        var newPlaces: [String: Int] = [:]
        for (offset, id) in newTail.enumerated() { newPlaces[id] = keep + offset }
        // Each id once, and none of the new rows already above the cut.
        guard oldPlaces.count == oldTail.count, newPlaces.count == newTail.count,
              !newTail.contains(where: { id in rowIndex[id].map { $0 < keep } ?? false }) else { return nil }
        let commonOld = oldTail.filter { newPlaces[$0] != nil }
        let commonNew = newTail.filter { oldPlaces[$0] != nil }
        guard commonOld == commonNew else { return nil }
        var updated: [IndexPath] = []
        for index in tail.rebuilt where rows[index] != newRows[index] {
            updated.append(IndexPath(item: index, section: 0))
        }
        for id in commonNew {
            guard let o = oldPlaces[id], let n = newPlaces[id], rows[o] != newRows[n] else { continue }
            updated.append(IndexPath(item: n, section: 0))
        }
        // Metrics as `carriedRowMetrics` gives them: the rows above the cut
        // keep theirs, and the rows below carry theirs as an unchanged row does.
        var metrics: [RowMetrics]?
        if rowMetrics.count == rows.count {
            let changed = Set(updated.map(\.item))
            var carried = Array(rowMetrics[..<keep])
            carried.reserveCapacity(newRows.count)
            var previousOld: Int? = changed.contains(keep - 1) ? nil : keep - 1
            for (offset, id) in newTail.enumerated() {
                let index = keep + offset
                let old = oldPlaces[id]
                defer { previousOld = changed.contains(index) ? nil : old }
                var metric = RowMetrics()
                if let old, !changed.contains(index) {
                    metric.height = rowMetrics[old].height
                    if previousOld.map({ $0 == old - 1 }) ?? false { metric.spacing = rowMetrics[old].spacing }
                }
                carried.append(metric)
            }
            for index in tail.rebuilt where changed.contains(index) {
                carried[index] = RowMetrics()
                if index + 1 < carried.count { carried[index + 1].spacing = .nan }
            }
            metrics = carried
        }
        // `contains` looks above the cut in the old ids, not in a copy of
        // `rowIndex`: a copy alive while the batch updates `rowIndex` made
        // that update copy the whole index (every row of the transcript).
        let above = oldIDs[..<keep]
        return RowDiff(
            newIDs: Array(above) + newTail,
            deleted: oldTail.indices.filter { newPlaces[oldIDs[$0]] == nil }.map { IndexPath(item: $0, section: 0) },
            inserted: newTail.indices.filter { oldPlaces[newTail[$0]] == nil }.map { IndexPath(item: keep + $0, section: 0) },
            moved: nil, structural: true, updated: updated,
            contains: { id in newPlaces[id] != nil || (oldPlaces[id] == nil && above.contains(id)) },
            updateIndex: { $0.replaceSuffix(from: keep, oldTail, with: newTail) },
            metrics: metrics
        )
    }

    private func isLiveOrTyping(_ change: ConversationStoreChange) -> Bool {
        switch change {
        case .live, .typing: return true
        default: return false
        }
    }

    private func apply(_ newRows: [ConversationRow], change: ConversationStoreChange, splice: ConversationPrependRows? = nil, tail: ConversationTailRows? = nil, generation: Int? = nil) {
        let probeStart = probeClock()
        defer { probeSection(.apply, since: probeStart) }
        #if DEBUG
        let benchStart = benchUpdateObserver == nil ? 0 : CACurrentMediaTime()
        let knobBefore = benchKnobBegin()
        #endif
        defer {
            #if DEBUG
            if let knobBefore { benchKnobEnd(knobBefore) }
            #endif
            scrollKnobApplied()
        }
        let oldIDs = rowIDs
        prefetchedRange = 0..<0

        // Before anything is shown, or when the whole window changed, reload.
        if !hasPositionedInitially || change == .reset && oldIDs.isEmpty {
            rows = newRows
            var positions: [String: Int] = [:]
            for (index, row) in newRows.enumerated() { positions[row.id] = index }
            rowIndex = ConversationRowIndex(positions)
            rowIDs = newRows.map(\.id)
            rowMemo.appliedGeneration = generation ?? -1
            invalidateRowMetrics()
            forgetAllMessageReuseIDs()
            #if DEBUG
            let benchReloadStart = ConversationBenchSections.begin()
            #endif
            collectionView.reloadData()
            collectionView.layoutIfNeeded()
            #if DEBUG
            ConversationBenchSections.end("open transcript first reload", since: benchReloadStart)
            #endif
            if !newRows.isEmpty {
                // Also stops the bounce the empty transcript may still be
                // running, which would otherwise carry on from the new offset
                // and leave the newest message under the composer.
                collectionView.setContentOffset(bottomOffset, animated: false)
                hasPositionedInitially = true
                warmCellPools()
            }
            return
        }

        // Rows a memo pass copied from the pass on screen need no comparison.
        let unchanged = generation == rowMemo.generation ? rowMemo.unchangedRowIDs : []
        let probeDiff = probeClock()
        let diff = splice.flatMap { prependDiff(newRows, splice: $0) }
            ?? tail.flatMap { tailDiff(newRows, tail: $0) }
            ?? diff(newRows, unchanged: tail == nil ? unchanged : [])
        probeSection(.diff, since: probeDiff)
        if let tail {
            // Rows rebuilt outside a memo pass replace what the memo holds
            // (the rows from the cut on came from a pass, which the memo
            // does not count as the one on screen).
            for index in tail.rebuilt { ConversationRowBuilder.messageRowID(of: newRows[index]).map(rowMemo.forget) }
        } else if let splice {
            // Rows built outside a memo pass replace what the memo holds.
            for row in newRows[..<splice.reused.lowerBound] { ConversationRowBuilder.messageRowID(of: row).map(rowMemo.forget) }
            for index in splice.rebuilt { ConversationRowBuilder.messageRowID(of: newRows[index]).map(rowMemo.forget) }
        } else {
            rowMemo.appliedGeneration = generation ?? -1
        }
        let newIDs = diff.newIDs
        let deleted = diff.deleted
        let inserted = diff.inserted
        let structural = diff.structural
        let updated = diff.updated

        // A failed send reshapes its row; never leave its flight hanging.
        for indexPath in updated {
            if case let .message(model) = newRows[indexPath.item], model.footer == .notDelivered {
                landFlight(rowID: model.rowID, insideUpdate: true)
            }
        }
        // Only at the conversation's newest message is the bottom followed: a window away from
        // it (a reader far up in history) ends at an older one.
        let wasAtBottom = store.isAtNewest && (isPinnedToBottom || isNearBottom())
        let anchor = captureAnchor()
        #if DEBUG
        let benchBefore = benchUpdateObserver == nil ? nil : benchBubbleTops()
        var benchLandsInPlace = false
        defer {
            if let benchBefore {
                benchReport(change, before: benchBefore, followsBottom: wasAtBottom || sentByMeChange(change), landsInPlace: benchLandsInPlace, start: benchStart)
            }
        }
        #endif
        if sentByMeChange(change) { isPinnedToBottom = true }
        // Scroll-to-bottom applies only to a new row I just sent from here.
        let sentByMe = sentByMeChange(change)
        let isLive = isLiveOrTyping(change)
        // Live traffic moves only as far as the eye can follow (`ConversationArrivalMotion`):
        // a burst taller than the screen, or a change wholly below a reader in history, lands
        // in place. My own send always springs.
        let motion: ConversationArrivalMotion
        if !isLive {
            motion = .none
        } else if sentByMe {
            motion = .spring
        } else {
            let viewport = collectionView.bounds.height - collectionView.adjustedContentInset.top - collectionView.adjustedContentInset.bottom
            let changed: [Int] = [deleted, inserted, updated].compactMap { paths in paths.map(\.item).min() }
            motion = ConversationArrivalMotion.motion(
                followsBottom: wasAtBottom,
                arrivingHeight: wasAtBottom ? arrivingHeight(newRows, inserted: inserted, past: viewport) : 0,
                arrivingMessages: wasAtBottom ? inserted.count(where: { path in
                    if case .message = newRows[path.item] { return true }
                    return false
                }) : nil,
                viewportHeight: viewport,
                firstChangedIndex: changed.min(),
                lastVisibleIndex: collectionView.indexPathsForVisibleItems.map(\.item).max()
            )
        }
        let animateLive = isLive && motion != .none
        #if DEBUG
        benchLandsInPlace = isLive && wasAtBottom && motion == .none
        #endif

        for indexPath in inserted {
            let id = newIDs[indexPath.item]
            guard appearances[id] == nil else { continue }
            switch newRows[indexPath.item] {
            case let .message(model) where model.isOutgoing && pendingFlightRowIDs.contains(id):
                appearances[id] = .sent
                flyingRowIDs.insert(id)
            case let .message(model) where !model.isOutgoing && isLive && model.message.effect != nil:
                // A bubble effect is the row's entrance; screen effects keep the pop.
                if !queueArrivalEffect(model), animateLive { arrivingRowIDs.append(model.rowID) }
            case let .message(model) where !model.isOutgoing && animateLive: arrivingRowIDs.append(model.rowID)
            case .typing: arrivingRowIDs.append(id)
            case .loadingOlder, .notice, .systemEvent, .unavailability: appearances[id] = .fade
            default: break
            }
        }

        // A typing indicator replaced by the message it announced cross-fades
        // with it in place, as ChatKit's layout does (the indicator's final
        // attributes and the message's initial ones are alpha 0; only plugin
        // items skip the fade). In a group the typer's avatar flies from the
        // indicator to the message instead of fading (see `flyTypingAvatar`).
        if animateLive, inserted.contains(where: { if case .message = newRows[$0.item] { return true } else { return false } }) {
            for indexPath in deleted where indexPath.item < rows.count {
                guard case .typing = rows[indexPath.item],
                      let cell = collectionView.cellForItem(at: indexPath) as? TypingCell else { continue }
                if let handoff = inserted.last(where: { indexPath in
                    if case let .message(model) = newRows[indexPath.item] { return !model.isOutgoing } else { return false }
                }) {
                    typingHandoffRowID = newIDs[handoff.item]
                    if !cell.avatar.isHidden {
                        typingAvatarHandoff = (cell.avatar.convert(cell.avatar.bounds, to: collectionView), cell.avatar.initials)
                        UIView.performWithoutAnimation { cell.avatar.isHidden = true }
                    }
                }
            }
        }
        // Non-animated changes (a page landing) can regroup visible rows
        // (spacing, tail, sender name); rows that move a few points glide.
        let screenBefore = isLive ? [:] : visibleScreenTops()

        // Undo Send: the bubble dissolves where it stood while its notice fades in.
        if animateLive {
            for indexPath in deleted where indexPath.item < rows.count {
                guard case let .message(model) = rows[indexPath.item], diff.contains("unsent:\(model.rowID)"),
                      let cell = collectionView.cellForItem(at: indexPath) as? MessageCell else { continue }
                dissolve(cell)
            }
        }

        // A leaving typing indicator stops breathing before its row fades.
        for indexPath in deleted where indexPath.item < rows.count {
            guard case .typing = rows[indexPath.item] else { continue }
            (collectionView.cellForItem(at: indexPath) as? TypingCell)?.indicator.settleForRemoval()
        }

        layoutCache.forget(rowIDs: deleted.lazy.map { oldIDs[$0.item] })
        forgetMessageReuseIDs(deleted.lazy.map { oldIDs[$0.item] })
        let carriedMetrics = diff.metrics
        let updates = {
            self.rows = newRows
            diff.updateIndex(&self.rowIndex)
            self.rowIDs = newIDs
            if let carriedMetrics { self.rowMetrics = carriedMetrics } else { self.invalidateRowMetrics() }
            if structural {
                self.collectionView.deleteItems(at: deleted)
                self.collectionView.insertItems(at: inserted)
                if let moved = diff.moved {
                    self.collectionView.moveItem(at: IndexPath(item: moved.from, section: 0), to: IndexPath(item: moved.to, section: 0))
                }
            } else {
                self.collectionView.reloadSections(IndexSet(integer: 0))
            }
        }

        // Every offset this update writes (a jump to the newest message, a
        // pinned scroll, an anchor restore) is not UIKit's motion; the
        // deceleration fill is told after (see `ConversationDecelerationFill`).
        let offsetBefore = collectionView.contentOffset.y
        let probeBatch = probeClock()
        if isLive, sentByMe, !wasAtBottom {
            // Far from the bottom, jump there first so the send never animates
            // through unloaded history (which would flash blank frames).
            UIView.performWithoutAnimation {
                self.collectionView.contentOffset = self.bottomOffset
                self.collectionView.layoutIfNeeded()
            }
        }
        #if DEBUG
        if isLive { transcriptDynamics?.reset() }
        #endif
        if motion == .spring {
            // A flight still in the air rides with its row (a rapid second send).
            let flightTops = flightScreenTops()
            // Pinned: insertions and the scroll to the new bottom share one
            // spring, ChatKit's transcript update spring on iOS 26 and 27
            // (stiffness 438.649, damping 41.888: 0.3 s, critically damped).
            UIView.animateUnlessReduceMotion(springDuration: 0.3, bounce: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.collectionView.performBatchUpdates(updates)
                if structural, !updated.isEmpty { self.collectionView.reconfigureItems(at: updated) }
                self.collectionView.layoutIfNeeded()
                self.collectionView.contentOffset = self.bottomOffset
                self.moveFlights(from: flightTops)
            }
        } else if motion == .inPlace {
            // Away from bottom: animate in place, keep the reader's anchor fixed.
            UIView.animateUnlessReduceMotion(withDuration: 0.3, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.collectionView.performBatchUpdates(updates)
                if structural, !updated.isEmpty { self.collectionView.reconfigureItems(at: updated) }
                self.collectionView.layoutIfNeeded()
                self.restore(anchor)
            }
        } else {
            if isScrollingToTop, !isLive {
                // Stop a running scroll-to-top so it cannot carry the reader
                // past the anchor this update keeps (a page of older messages
                // waits for the scroll instead: `ConversationPageLanding`).
                endScrollToTop(stoppingAt: collectionView.contentOffset.y, landing: false)
            }
            // A whole new window (the server's newest page over the kept messages, a trim) while the
            // reader rests on the newest message: it stays on the newest, as a first load does. A row
            // kept in place there needs a row on screen to keep: before the transcript was first laid
            // out in a window (a tab's root, built at launch, takes the page while off screen) there
            // was none, and the transcript stayed where the kept rows had put it, on old history.
            let followsNewest = change == .reset && wasAtBottom && !collectionView.isTracking && !collectionView.isDecelerating
            UIView.performWithoutAnimation {
                self.collectionView.performBatchUpdates(updates)
                if structural, !updated.isEmpty { self.collectionView.reconfigureItems(at: updated) }
                // The batch already prepared the new layout, so the offset is
                // written first: laying out at the stale offset would build
                // a screenful of cells (a page landing above shifts every
                // row) only to throw them away. A whole new window under a reader
                // resting on the newest message, and a burst under a reader at the
                // bottom, end on the newest message; anything else keeps the
                // reader's anchor.
                if followsNewest {
                    self.isPinnedToBottom = true
                    self.collectionView.layoutIfNeeded()
                    self.collectionView.contentOffset = self.bottomOffset
                } else if isLive, wasAtBottom {
                    self.collectionView.contentOffset = self.bottomOffset
                } else {
                    self.restore(anchor)
                }
                self.collectionView.layoutIfNeeded()
                // The content's height is final only after that pass: a burst must end
                // on the newest message, never short of it.
                if isLive, wasAtBottom, abs(self.collectionView.contentOffset.y - self.bottomOffset.y) > 0.5 {
                    self.collectionView.contentOffset = self.bottomOffset
                    self.collectionView.layoutIfNeeded()
                }
            }
            if !isLive { glideRegrouped(from: screenBefore) }
        }
        probeSection(.batch, since: probeBatch)
        updateComposerBacking()
        decelerationFill.contentShifted(by: collectionView.contentOffset.y - offsetBefore)
        appearances = appearances.filter { flyingRowIDs.contains($0.key) }
        popArrivals()
        announceArrivals(newRows, inserted: inserted, isLive: isLive)
        playQueuedEffects()
    }

    /// The height of the message rows a change inserts, counted from the newest up and no
    /// further than just past `limit` (the caller only asks whether they fit on screen, and
    /// the rows counted are the ones that show).
    private func arrivingHeight(_ newRows: [ConversationRow], inserted: [IndexPath], past limit: CGFloat) -> CGFloat {
        let width = collectionView.bounds.width
        var height: CGFloat = 0
        for indexPath in inserted.reversed() {
            guard case let .message(model) = newRows[indexPath.item] else { continue }
            height += layoutCache.layout(for: model, width: width, margins: transcriptMargins).height
            if height > limit { break }
        }
        return height
    }

    /// Leaves spare cells in the reuse queues (`ConversationCellPoolWarmUp`):
    /// lays the transcript out at a screenful of older rows and straight
    /// back, inside this update, so nothing at the other offset is ever
    /// committed or shown, and the scroll callbacks ignore the round trip.
    private func warmCellPools() {
        #if DEBUG
        let benchOpenStart = ConversationBenchSections.begin()
        defer { ConversationBenchSections.end("open transcript warmCellPools", since: benchOpenStart) }
        #endif
        let resting = collectionView.contentOffset
        guard let y = ConversationCellPoolWarmUp.offset(
            restingY: resting.y,
            topY: -collectionView.adjustedContentInset.top,
            viewport: collectionView.bounds.height
        ) else { return }
        isWarmingCellPools = true
        UIView.performWithoutAnimation {
            collectionView.contentOffset = CGPoint(x: resting.x, y: y)
            collectionView.layoutIfNeeded()
            collectionView.contentOffset = resting
            collectionView.layoutIfNeeded()
        }
        isWarmingCellPools = false
    }

    private struct ScreenPlace { var rowTop: CGFloat; var bubbleTop: CGFloat }

    private func visibleScreenTops() -> [String: ScreenPlace] {
        var places: [String: ScreenPlace] = [:]
        let y = collectionView.contentOffset.y
        for indexPath in collectionView.indexPathsForVisibleItems where indexPath.item < rows.count {
            guard let frame = layout.frame(at: indexPath.item) else { continue }
            let bubble = bubbleTop(at: indexPath.item) ?? frame.minY
            places[rows[indexPath.item].id] = ScreenPlace(rowTop: frame.minY - y, bubbleTop: bubble - y)
        }
        return places
    }

    /// Rows that a non-animated change moved on screen (for example rows below
    /// an anchor whose run grouping or quote changed when an older page landed)
    /// start at their old place and glide, instead of stepping. A row glides
    /// only by the movement its top and its bubble share: the anchor (bubble
    /// held, row grew above it) and a row that grew inside itself stay put, so
    /// no glide pushes new content over its neighbors.
    private func glideRegrouped(from before: [String: ScreenPlace]) {
        guard !before.isEmpty else { return }
        let after = visibleScreenTops()
        for (id, place) in after {
            guard let old = before[id], let indexPath = indexPath(for: id),
                  let cell = collectionView.cellForItem(at: indexPath) else { continue }
            let rowDelta = place.rowTop - old.rowTop
            let bubbleDelta = place.bubbleTop - old.bubbleTop
            let shared = rowDelta * bubbleDelta <= 0 ? 0 : (abs(rowDelta) < abs(bubbleDelta) ? rowDelta : bubbleDelta)
            guard abs(shared) >= 0.5, abs(shared) <= 120 else { continue }
            UIView.performWithoutAnimation {
                cell.contentView.transform = CGAffineTransform(translationX: 0, y: -shared)
            }
            UIView.animateUnlessReduceMotion(withDuration: 0.28, delay: 0, options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState]) {
                cell.contentView.transform = .identity
            }
        }
    }

    /// New incoming bubbles appear at their final place in the transcript and
    /// fade in while the transcript scrolls them up from under the composer,
    /// as ChatKit's transcript layout does (its appearing attributes are the
    /// final frame at alpha 0; balloon cells add no insertion transform). The
    /// message replacing a typing indicator shows at full opacity at once.
    /// A typing indicator runs its own staged grow.
    private func popArrivals() {
        let ids = arrivingRowIDs
        arrivingRowIDs = []
        let handoff = typingHandoffRowID
        typingHandoffRowID = nil
        let avatarHandoff = typingAvatarHandoff
        typingAvatarHandoff = nil
        for id in ids {
            guard let indexPath = indexPath(for: id), let cell = collectionView.cellForItem(at: indexPath) else { continue }
            if let cell = cell as? TypingCell {
                UIView.performWithoutAnimation { cell.contentView.alpha = 1 }
                cell.indicator.grow()
                continue
            }
            UIView.performWithoutAnimation { cell.contentView.alpha = 0 }
            // motion: allow crossfade, the Reduce Motion form
            UIView.animate(withDuration: Self.arrivalFadeDuration, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
                cell.contentView.alpha = 1
            }
            if id == handoff, let avatarHandoff, let cell = cell as? MessageCell {
                flyTypingAvatar(from: avatarHandoff.frame, initials: avatarHandoff.initials, to: cell)
            }
        }
    }

    /// ChatKit's `CKGroupTypingAvatarAnimationCoordinator` (iOS 26.5 and
    /// 27.0): a copy of the typer's avatar springs from the indicator's
    /// avatar to the message's (mass 2, stiffness 370, damping 40) while the
    /// message's own avatar stays hidden, so the sender never doubles or fades.
    private func flyTypingAvatar(from start: CGRect, initials: String, to cell: MessageCell) {
        guard cell.avatarIfLoaded?.isHidden == false, let indexPath = collectionView.indexPath(for: cell),
              let rowFrame = layout.frame(at: indexPath.item) else { return }
        // Reduce Motion: no flying copy; the message's own avatar shows in place.
        guard !UIView.reducesMotion else { return }
        // The cell's final place: it may still be moving with the batch.
        let end = cell.avatar.frame.offsetBy(dx: rowFrame.minX, dy: rowFrame.minY)
        let overlay = ConversationAvatarView(frame: start)
        overlay.configure(initials: initials, colorHex: nil)
        overlay.isUserInteractionEnabled = false
        collectionView.addSubview(overlay)
        let target = cell.avatar
        UIView.performWithoutAnimation { target.alpha = 0 }
        let animator = UIViewPropertyAnimator(duration: 0, timingParameters: UISpringTimingParameters(mass: 2, stiffness: 370, damping: 40, initialVelocity: .zero))
        animator.addAnimations {
            overlay.frame = end
        }
        animator.addCompletion { _ in
            target.alpha = 1
            overlay.removeFromSuperview()
        }
        animator.startAnimation()
    }

    /// `CKUIBehavior.scrollInNewMessageAnimationDuration`.
    static let arrivalFadeDuration: TimeInterval = 0.3

    /// Unsent bubble: Messages' pop (it swells, then breaks into debris)
    /// over a snapshot; the cell itself is hidden so the row's own removal
    /// shows nothing. Reduce Motion fades it instead.
    private func dissolve(_ cell: MessageCell) {
        let frame = cell.liftedContentFrame
        guard frame.width > 0, frame.height > 0 else { return }
        let format = UIGraphicsImageRendererFormat.preferred()
        let image = UIGraphicsImageRenderer(bounds: frame, format: format).image { _ in
            cell.shiftable.drawHierarchy(in: cell.shiftable.bounds, afterScreenUpdates: false)
        }
        guard let cgImage = image.cgImage else { return }
        let host = UIView(frame: view.bounds)
        host.isUserInteractionEnabled = false
        host.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.insertSubview(host, aboveSubview: collectionView)
        UIView.performWithoutAnimation { cell.contentView.alpha = 0 }
        ConversationPopEffect.play(
            image: cgImage,
            frame: cell.shiftable.convert(frame, to: host),
            in: host.layer,
            contentsScale: format.scale,
            yUp: false,
            reduceMotion: UIAccessibility.isReduceMotionEnabled
        ) {
            host.removeFromSuperview()
        }
    }

    /// The id whose removal makes both orders equal, when exactly one row moved.
    static func singleMove(from old: [String], to new: [String]) -> String? {
        guard old.count == new.count, old != new else { return nil }
        guard let first = old.indices.first(where: { old[$0] != new[$0] }) else { return nil }
        for candidate in [old[first], new[first]] {
            if old.filter({ $0 != candidate }) == new.filter({ $0 != candidate }) { return candidate }
        }
        return nil
    }

    private func sentByMeChange(_ change: ConversationStoreChange) -> Bool {
        if case let .live(inserted, mine) = change { return mine && !inserted.isEmpty }
        return false
    }

    /// Reads the page above ahead when `offsetY` (the current offset, or where a
    /// fling will come to rest) is within a few screens of the top-of-history
    /// spinner, and lands it near the top (`ConversationHistoryPrefetch`). Messages checks the fling
    /// target at release too, so a hard fling toward the top starts its
    /// fetch before the deceleration gets there.
    func maybeLoadOlder(targetOffsetY: CGFloat? = nil) {
        guard hasPositionedInitially, store.hasLoadedNewest else { return }
        // A status-bar tap's scroll ends at the top of what is loaded: the page above is read
        // meanwhile, and lands when the scroll is over (`endScrollToTop`).
        if isScrollingToTop { return store.prefetchOlder() }
        // A page that is in the store but not in the rows yet (measured off the main thread, or held
        // until the scroll is over) leaves the distance from the top stale: the rows still end where
        // they ended before it, so the reader reads as at the top and every scroll tick asked for the
        // page above that one too. Taps on the status bar in quick succession read 29 to 72 pages that
        // way for one burst, from the phone's history with no wait, past the window's cap, and held the
        // main thread for seconds (Aziz, 2026-12-16: "i still experience the crash when double jumping
        // to top in super successive fashion"). The page's own landing asks again from where it put the
        // reader (`rebuild`).
        if liveGate.isMeasuring || liveGate.isHoldingPage { return }
        let fromTop = (targetOffsetY ?? collectionView.contentOffset.y) + collectionView.adjustedContentInset.top
        switch ConversationHistoryPrefetch.decision(distanceFromTop: fromTop, viewport: collectionView.bounds.height) {
        // A trim that waits has the next frames: the page is asked for after it.
        case .load: if !windowTrim.holdsPages { store.loadOlder() }
        // Read and held; it lands nearer the top (`ConversationHistoryPrefetch.landWithin`).
        case .prefetch: store.prefetchOlder()
        case .stop: store.olderNoLongerWanted()
        case .none: break
        }
    }

    func row(for rowID: String) -> ConversationRow? {
        rowIndex[rowID].map { rows[$0] }
    }

    func indexPath(for rowID: String) -> IndexPath? {
        rowIndex[rowID].map { IndexPath(item: $0, section: 0) }
    }

    // MARK: Header actions

    private func handleBack() {
        if closeInfo() { return }
        if let onBack {
            onBack()
        } else if let navigationController, navigationController.viewControllers.count > 1 {
            navigationController.popViewController(animated: true)
        } else {
            dismiss(animated: true)
        }
    }

    private func handleHeaderTrailing() {
        if editingMessageID != nil {
            exitEditMode()
        } else if isSelecting {
            setSelecting(false)
        } else if replyTarget != nil {
            exitReplyMode()
        } else if headerActionMenu == nil {
            onHeaderAction?(header.trailingButton)
        }
    }

    /// Messages presents details full screen over the conversation, zoomed
    /// out of the header's avatar (ChatKit: a UINavigationController with
    /// `.overFullScreen` and `UIViewController.Transition.zoom`; source
    /// CKAvatarButton, clear dimming, alignment rect 208 pt around the
    /// details avatar). UIKit runs the open and close springs.
    func openInfo() {
        guard detailsController == nil, presentedViewController == nil else { return }
        if let onHeaderInfo {
            onHeaderInfo()
            return
        }
        guard store.info != nil else { return }
        view.endEditing(true)
        guard let details = ConversationDetailsViewController(store: store, showsBackgrounds: store.supportsBackgrounds) else { return }
        details.background = store.background
        details.onEditBackground = { [weak self, weak details] kind in
            guard let self, let details else { return }
            self.presentBackgroundPicker(from: details, category: kind)
        }
        details.onClose = { [weak self] in self?.closeInfo() }
        // Wrapped like ChatKit's: UIKit's zoom then closes the bare content
        // (no card platter or shadow) as it does in Messages.
        let container = UINavigationController(rootViewController: details)
        // Its bar shows only the back item, which UIKit's zoom carries
        // level on close as in Messages.
        container.view.backgroundColor = .clear
        container.view.accessibilityViewIsModal = true
        container.modalPresentationStyle = .overFullScreen
        if #available(iOS 18.0, *) {
            let options = UIViewController.Transition.ZoomOptions()
            options.dimmingColor = .clear
            options.alignmentRectProvider = { context in
                let zoomed = context.zoomedViewController.view!
                let safe = zoomed.safeAreaInsets
                return ConversationDetailsHeaderGeometry.zoomAlignmentRect(
                    width: zoomed.bounds.width, safeTop: safe.top, sides: ConversationSideInsets(left: safe.left, right: safe.right)
                )
            }
            container.preferredTransition = .zoom(options: options) { [weak self] _ in self?.header.zoomSourceView }
        } else {
            container.modalTransitionStyle = .crossDissolve
        }
        detailsController = details
        present(container, animated: true)
    }

    /// Closes the details; returns false when none is open.
    @discardableResult
    func closeInfo() -> Bool {
        guard let details = detailsController, details.presentingViewController != nil else { return false }
        details.dismiss(animated: true) { [weak self] in
            guard let self else { return }
            UIAccessibility.post(notification: .screenChanged, argument: self.header)
        }
        return true
    }
}

// MARK: - Data source

extension ConversationViewController: UICollectionViewDataSource, UICollectionViewDelegate, ConversationTranscriptLayoutDataSource {
    public func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        rows.count
    }

    public func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let probeStart = probeClock()
        let cell = makeCell(collectionView, at: indexPath)
        if probeStart > 0 { probeCell(rows[indexPath.item], since: probeStart) }
        return cell
    }

    private func makeCell(_ collectionView: UICollectionView, at indexPath: IndexPath) -> UICollectionViewCell {
        switch rows[indexPath.item] {
        case let .message(model):
            let cellLayout = layoutCache.layout(for: model, width: collectionView.bounds.width, margins: transcriptMargins)
            let reuseClass = messageReuseClass(for: model.rowID, height: cellLayout.height)
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: MessageCell.reuseID(class: reuseClass), for: indexPath) as! MessageCell
            messageReuseClasses.dequeued(ObjectIdentifier(cell), forRow: model.rowID, reuseClass: reuseClass, previousRowID: cell.model?.rowID)
            cell.safeSides = transcriptSafeSides
            cell.audioDelegate = self
            cell.threadLeadIn = threadLeadIn(at: indexPath.item, layout: cellLayout)
            cell.threadStopsShort = threadStopsShort(at: indexPath.item, layout: cellLayout)
            cell.configure(model: model, layout: cellLayout, text: layoutCache.attributedText(for: model))
            cell.setFlightHidden(flyingRowIDs.contains(model.rowID))
            cell.timestampRevealDistance = timestampRevealDistance
            cell.timestampReveal = timestampReveal
            cell.setSelectionMode(isSelecting, selected: selectedRowIDs.contains(model.rowID), animated: false)
            applyReplyBacking(to: cell, model: model)
            cell.accessibilityIdentifier = "conversation.message.\(model.message.id)"
            configureAccessibility(cell, model: model)
            return cell
        case let .timestamp(_, date):
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: TimestampCell.reuseID, for: indexPath) as! TimestampCell
            cell.safeSides = transcriptSafeSides
            cell.configure(date: date)
            return cell
        case let .notice(notice):
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: TimestampCell.reuseID, for: indexPath) as! TimestampCell
            cell.safeSides = transcriptSafeSides
            cell.configure(notice: notice)
            return cell
        case let .sendLaterHeader(rowID, date, failed):
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: SendLaterHeaderCell.reuseID, for: indexPath) as! SendLaterHeaderCell
            cell.safeSides = transcriptSafeSides
            cell.configure(date: date, failed: failed, menu: sendLaterMenu(for: rowID))
            return cell
        case let .systemEvent(_, text):
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: SystemEventCell.reuseID, for: indexPath) as! SystemEventCell
            cell.safeSides = transcriptSafeSides
            cell.configure(text)
            return cell
        case let .unavailability(name, messageID):
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: UnavailabilityCell.reuseID, for: indexPath) as! UnavailabilityCell
            cell.safeSides = transcriptSafeSides
            cell.configure(name: name, showsNotifyAnyway: messageID != nil)
            cell.onNotifyAnyway = { [weak self] in
                guard let messageID else { return }
                self?.store.notifyAnyway(messageID: messageID)
            }
            return cell
        case .loadingOlder:
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: LoadingCell.reuseID, for: indexPath) as! LoadingCell
            cell.safeSides = transcriptSafeSides
            cell.configure(active: true)
            return cell
        case .conversationStart:
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: ConversationStartCell.reuseID, for: indexPath) as! ConversationStartCell
            cell.safeSides = transcriptSafeSides
            cell.configure(title: options.serviceTitle, subtitle: options.serviceSubtitle)
            return cell
        case let .typing(ids):
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: TypingCell.reuseID, for: indexPath) as! TypingCell
            cell.margin = transcriptMargins.left
            cell.timestampDrawerOffset = timestampReveal * timestampRevealDistance
            // Batch updates and reuse strip layer animations; restart the pulse.
            cell.indicator.startAnimating()
            let participant = ids.first.flatMap { store.info?.participant($0) }
            cell.configure(
                initials: participant?.initials,
                showsAvatar: store.info?.kind == .group,
                accessibilityName: ids.compactMap { store.info?.participant($0)?.name }.joined(separator: ", ")
            )
            return cell
        }
    }

    /// Message cells queue for reuse by how many rows like theirs fit on
    /// screen (ConversationReuseClass), so UIKit's reuse queues keep every
    /// cell instead of dropping tall rows' cells. A row whose cell UIKit
    /// may still hold keeps the identifier it was dequeued with.
    private func messageReuseClass(for rowID: String, height: CGFloat) -> Int {
        messageReuseClasses.reuseClass(forRow: rowID)
            ?? ConversationReuseClass.index(rowHeight: height, viewportHeight: collectionView.bounds.height)
    }

    /// Forgets the identifiers of message rows whose cells UIKit let go.
    private func forgetMessageReuseIDs(_ rowIDs: some Sequence<String>) {
        for rowID in rowIDs { messageReuseClasses.forget(rowID: rowID) }
    }

    /// After a reload UIKit holds no cell for any row.
    private func forgetAllMessageReuseIDs() {
        messageReuseClasses.forgetAll()
    }

    public func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        // Messages ignores a status-bar tap while a message's menu covers the
        // transcript (CKChatController isFullScreenBalloonViewOnScreen).
        if view.subviews.contains(where: { $0 is MessageActionOverlay }) { return false }
        // A status-bar tap leaves the bottom on purpose.
        isPinnedToBottom = false
        beginScrollToTop()
        return true
    }

    public func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        endScrollToTop()
        maybeLoadOlder()
    }

    public func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        // Another animated scroll replaced the status-bar tap's, and ended.
        endScrollToTop()
    }

    public func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        if velocity.y < 0 { maybeLoadOlder(targetOffsetY: targetContentOffset.pointee.y) }
        if velocity.y > 0 { maybeLoadNewer(targetOffsetY: targetContentOffset.pointee.y) }
        if velocity.y != 0 { decelerationFill.flingBegan() }
        #if DEBUG
        transcriptDynamics?.dragEnded(targetOffsetY: targetContentOffset.pointee.y)
        #endif
    }

    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        // As in Messages, nothing changes the transcript under the finger
        // (what waited for a flight landing here waits for the lift).
        liveGate.beginDragging()
        // A finger on the transcript: a place its indicator was dragged to is dropped.
        scrollKnob.seeking = nil
        // A flight is pinned to the screen; once the reader scrolls, show the real row.
        landAllFlights()
        dismissPhotoDrawer()
        // The finger stopped UIKit's animation; a page that waited follows the
        // finger's rules from here (`ConversationPageLanding`).
        endScrollToTop(landing: false)
        #if DEBUG
        transcriptDynamics?.dragBegan(atContentY: scrollView.panGestureRecognizer.location(in: scrollView).y)
        #endif
    }

    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            isPinnedToBottom = store.isAtNewest && isNearBottom(tolerance: 44)
            trimHistoryIfResting()
            scrollKnob.knob.rested()
        }
        // What arrived while the finger dragged applies at the lift.
        if let held = liveGate.endDragging() { rebuild(change: held) }
        // A page that waited for a scrub lands at the lift.
        landHeldPageIfFree()
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        isPinnedToBottom = store.isAtNewest && isNearBottom(tolerance: 44)
        trimHistoryIfResting()
        scrollKnob.knob.rested()
        landHeldPageIfFree()
    }

    /// Messages arriving while the reader rests at the bottom also bound the
    /// window: a chat left open never scrolls, so the scroll-end trim alone
    /// would let it grow without limit. In the next display frame, which the
    /// trim has to itself (`ConversationWindowTrimPacing`): a trim resets the
    /// rows, and in the frame of the arrival the two came to more than a frame.
    func trimAfterArrival() {
        guard store.messages.count > ConversationStore.windowTrimThreshold else { return }
        windowTrimIsAfterArrival = true
        requestWindowTrim()
    }

    /// Bounds the window after a page landed (``boundWindow()``), in the next display frame:
    /// the trim resets the rows, so it follows the landing, in a frame of its own.
    func boundWindowSoon() {
        guard store.messages.count > ConversationStore.windowTrimThreshold else { return }
        requestWindowTrim()
    }

    private func requestWindowTrim() {
        windowTrim.request()
        liveFrames.start { [weak self] in self?.liveFrameBegan() ?? false }
    }

    /// A page of history was asked for and has not landed: the store waits for it, or its
    /// rows are being measured. The trim waits for it (`ConversationWindowTrimPacing`).
    private var isPageOnItsWay: Bool {
        liveGate.isMeasuring || store.older == .loading || store.isLoadingNewer
    }

    /// The trim's display frame (`liveFrameBegan`).
    private func trimWindowInItsFrame() {
        let afterArrival = windowTrimIsAfterArrival
        windowTrimIsAfterArrival = false
        // A reader in history keeps their rows: the far side of the window goes instead.
        if afterArrival, isPinnedToBottom { trimHistoryIfResting() } else { boundWindow() }
    }

    /// The window is bounded wherever the reader is (`ConversationStore.boundWindow`): for a
    /// reader in history the side far from them leaves memory, and comes back as pages (the
    /// newest side from the device's history) when they scroll to it. Their rows do not move:
    /// the rows that go are hundreds of messages off screen, and the anchor holds.
    func boundWindow() {
        guard store.messages.count > ConversationStore.windowTrimThreshold,
              activeFlights.isEmpty, pendingFlight == nil, replyTarget == nil, editingMessageID == nil,
              !isSelecting, replyOverlay == nil, !liveGate.isHoldingPage else { return }
        if isPinnedToBottom, store.isAtNewest {
            trimHistoryIfResting()
            return
        }
        guard let reader = readerMessageIndex() else { return }
        store.boundWindow(readerIndex: reader, preserving: selectedRowIDs)
    }

    /// The index in the store's window of the first message on screen.
    private func readerMessageIndex() -> Int? {
        for indexPath in collectionView.indexPathsForVisibleItems.sorted(by: { $0.item < $1.item }) where indexPath.item < rows.count {
            guard case let .message(model) = rows[indexPath.item], let index = store.messageIndex(id: model.message.id) else { continue }
            return index
        }
        return nil
    }

    /// Loads the page below when the reader comes within a few screens of the end of a window
    /// that is away from the newest messages (`ConversationStore.loadNewer`): the mirror of
    /// ``maybeLoadOlder(targetOffsetY:)``.
    func maybeLoadNewer(targetOffsetY: CGFloat? = nil) {
        // While a landed page is measured the rows on screen are behind the store: their end is
        // not the window's end, and asking from it would read page after page before one shows.
        // And a trim that waits has the next frames: the page is asked for after it.
        guard hasPositionedInitially, !store.isAtNewest, !store.isLoadingNewer, !liveGate.isMeasuring,
              !windowTrim.holdsPages else { return }
        let fromBottom = bottomOffset.y - (targetOffsetY ?? collectionView.contentOffset.y)
        if ConversationHistoryPrefetch.wantsPage(distance: fromBottom, viewport: collectionView.bounds.height) {
            store.loadNewer()
        }
    }

    /// Shows the conversation's newest message at once, wherever the window is.
    func jumpToNewest() {
        store.showNewest()
        collectionView.layoutIfNeeded()
        collectionView.setContentOffset(bottomOffset, animated: false)
        isPinnedToBottom = true
        trimHistoryIfResting()
    }

    /// A reader who scrolled back down and rests on the newest message bounds
    /// the loaded window, so later updates stay cheap (rows far above reload
    /// as pages if the reader returns to them).
    func trimHistoryIfResting() {
        guard isPinnedToBottom, !collectionView.isTracking, !collectionView.isDecelerating,
              activeFlights.isEmpty, pendingFlight == nil, replyTarget == nil, editingMessageID == nil,
              !isSelecting, replyOverlay == nil else { return }
        store.trimOlderIfLarge(preserving: selectedRowIDs)
    }

    /// What a memory warning keeps of the loaded window, for a reader resting at the bottom.
    static let pressureKeepCount = 200

    /// A memory warning: a reader resting on the newest message keeps only the newest
    /// `pressureKeepCount` messages loaded; the rest reload as pages from the server when the
    /// reader scrolls up (`loadOlder`), as after a resting trim. A reader scrolled up keeps
    /// what they read: their rows are the ones on screen.
    public override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        relieveMemoryPressure()
    }

    func relieveMemoryPressure() {
        guard isPinnedToBottom, !collectionView.isTracking, !collectionView.isDecelerating,
              activeFlights.isEmpty, pendingFlight == nil, replyTarget == nil, editingMessageID == nil,
              !isSelecting, replyOverlay == nil else { return }
        store.trimOlder(keepingNewest: Self.pressureKeepCount, preserving: selectedRowIDs)
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // The open's round trip for spare cells is not the reader's scroll.
        if isWarmingCellPools { return }
        scrollKnobScrolled()
        // The finger drags the keyboard below the safe area, where the guide
        // stops reporting it; the composer follows the finger there.
        if keyboardDragLocation != nil { followKeyboardProgress() }
        if scrollView.isTracking || scrollView.isDecelerating {
            isPinnedToBottom = store.isAtNewest && isNearBottom(tolerance: 44)
        }
        // The scroll-to-top is over once it is at the top (not every path
        // reports scrollViewDidScrollToTop). UIKit's animation still has
        // frames to run there, under a pixel of travel: they end here, at the
        // top, before the page above is asked for below. A frame of them after
        // that page landed scrolled the transcript on into it.
        let top = -scrollView.adjustedContentInset.top
        if scrollToTop.hasReachedTop(offsetY: scrollView.contentOffset.y, topInset: -top) {
            endScrollToTop(stoppingAt: top, landing: false)
        }
        updateComposerBacking()
        maybeLoadOlder()
        maybeLoadNewer()
        // A finger that moved back below the top lets a waiting page land.
        scheduleHeldPageLanding()
        prefetchAroundVisibleRows()
        // Reading follows viewing (see +CatchUp), not scroll position:
        // Messages reads the whole conversation on open.
        updateCatchUp()
    }

    public func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        (cell as? TypingCell)?.indicator.startAnimating()
        // A flight that landed while its row was off screen (a scroll to the
        // top mid-flight) could not reveal the row; a cell UIKit kept shows
        // again without `cellForItemAt`, so it shows the row here, in place.
        if let cell = cell as? MessageCell, cell.isFlightHidden, let rowID = cell.model?.rowID, !flyingRowIDs.contains(rowID) {
            cell.statusGrowsOnLanding = false
            cell.setFlightHidden(false)
        }
    }

    func transcriptItemCount() -> Int { rows.count }
    func transcriptItemIDs() -> [String] { rowIDs }
    func transcriptIndex(ofItemID id: String) -> Int? { rowIndex[id] }

    func transcriptWillPrepare(width: CGFloat) {
        layoutPrepareStart = probeClock()
        let margins = transcriptMargins
        let safe = transcriptSafeSides
        if rowMetricsKey.width != width || rowMetricsKey.margins != margins || rowMetricsKey.safe != safe {
            rowMetricsKey = (width, margins, safe)
            invalidateRowMetrics()
        } else if rowMetrics.count != rows.count {
            invalidateRowMetrics()
        }
    }

    func transcriptDidPrepare() {
        scrollKnobLaidOut()
        if layoutPrepareStart > 0 { probeSection(.layoutPrepare, since: layoutPrepareStart) }
    }

    func transcriptHeight(at index: Int, width: CGFloat) -> CGFloat {
        if index < rowMetrics.count, !rowMetrics[index].height.isNaN { return rowMetrics[index].height }
        let height = measuredHeight(at: index, width: width)
        if index < rowMetrics.count { rowMetrics[index].height = height }
        return height
    }

    func transcriptBottomOverhang() -> CGFloat {
        guard case let .message(model) = rows.last else { return 0 }
        return layoutCache.layout(for: model, width: collectionView.bounds.width, margins: transcriptMargins).tailOverhang
    }

    private func measuredHeight(at index: Int, width: CGFloat) -> CGFloat {
        switch rows[index] {
        case let .message(model):
            return layoutCache.layout(for: model, width: width, margins: transcriptMargins).height
        case .timestamp, .notice: return TimestampCell.height
        case .sendLaterHeader: return SendLaterHeaderCell.height
        case let .systemEvent(_, text): return SystemEventCell.height(text, width: width - transcriptSafeSides.horizontal)
        case let .unavailability(_, messageID): return UnavailabilityCell.height(showsNotifyAnyway: messageID != nil)
        case .loadingOlder: return LoadingCell.height
        // No service line (a conversation with people): only the room above the first timestamp.
        case .conversationStart:
            return options.serviceTitle.isEmpty && options.serviceSubtitle.isEmpty
                ? ConversationStartCell.topInset : ConversationStartCell.height
        case .typing: return TypingCell.height(isGroup: store.info?.kind == .group)
        }
    }

    /// Where a reply joining the thread block above starts its line, in its
    /// row's coordinates: at the row above's bottom edge when the line runs
    /// on beside that reply, or one transcript space under the body of a
    /// leading reply the line stopped above (Messages starts it level with
    /// the next bubble's top, iOS 27.0 simulator).
    func threadLeadIn(at index: Int, layout: MessageCellLayout) -> CGFloat {
        guard let arrival = layout.threadArrival, index > 0, case let .message(previous) = rows[index - 1] else { return 0 }
        let spacing = transcriptSpacing(before: index)
        switch arrival {
        case .line:
            return -spacing
        case .belowLeading:
            let overhang = layoutCache.layout(for: previous, width: collectionView.bounds.width, margins: transcriptMargins).tailOverhang
            // 11 pt under their bubble: 1 pt under where this row's bubble starts (simulator Messages, iOS 27.2).
            return -spacing - overhang + ConversationTheme.ungroupedSpacing + 1
        }
    }

    /// A line that runs on below my reply ends above the next reply, theirs,
    /// when that row draws none of it (its bubble starts the row): 7 pt above
    /// their bubble, as Messages ends it. Where that row carries the line on
    /// (a name or an avatar above its bubble), this one runs to its edge.
    func threadStopsShort(at index: Int, layout: MessageCellLayout) -> CGFloat {
        guard layout.threadRunsBelow, index + 1 < rows.count, case let .message(next) = rows[index + 1] else { return 0 }
        let nextLayout = layoutCache.layout(for: next, width: collectionView.bounds.width, margins: transcriptMargins)
        guard nextLayout.threadArrival == .line, case let .cap(nextEnd)? = nextLayout.thread?.bottom else { return 0 }
        return ConversationReplyThread.shortfall(beforeNextRowAfter: transcriptSpacing(before: index + 1), nextEnd: nextEnd)
    }

    func transcriptSpacing(before index: Int) -> CGFloat {
        if index < rowMetrics.count, !rowMetrics[index].spacing.isNaN { return rowMetrics[index].spacing }
        let spacing = measuredSpacing(before: index)
        if index < rowMetrics.count { rowMetrics[index].spacing = spacing }
        return spacing
    }

    private func measuredSpacing(before index: Int) -> CGFloat {
        guard case let .message(model) = rows[index] else {
            if case .typing = rows[index], index > 0, case let .message(previous) = rows[index - 1],
               let typer = store.typingParticipantIDs.first, previous.message.senderID == typer {
                return ConversationTheme.groupedSpacing
            }
            switch rows[index] {
            case .timestamp, .notice:
                // Body to separator line as in Messages; the tail above hangs
                // into the gap and our row's line sits below its top.
                if index > 0, case let .message(previous) = rows[index - 1] {
                    let overhang = layoutCache.layout(for: previous, width: collectionView.bounds.width, margins: transcriptMargins).tailOverhang
                    return TimestampCell.gapAfterBody - overhang - TimestampCell.lineTop
                }
                return 0
            default:
                return index > 0 && isMessage(index - 1) ? ConversationTheme.transcriptSpace(ConversationTranscriptMetrics.mediumSpace) : 0
            }
        }
        guard index > 0, case let .message(previous) = rows[index - 1] else { return TimestampCell.nextRowGap }
        // Gaps run body to body; the previous row's tail hangs into this one.
        let width = collectionView.bounds.width
        let previousLayout = layoutCache.layout(for: previous, width: width, margins: transcriptMargins)
        let overhang = previousLayout.tailOverhang
        var gap = model.isFirstInGroup ? ConversationTheme.ungroupedSpacing : ConversationTheme.groupedSpacing
        // A thread block stands apart: Messages adds space above its quote and
        // under its last reply, none between the replies of one block
        // (simulator Messages 27.0).
        if model.replyQuote != nil {
            gap += ConversationTheme.transcriptSpace(ConversationTranscriptMetrics.replyBlockSpaceAbove)
        } else if previous.replyThread != nil, model.replyThread?.arrival == nil {
            gap += ConversationTheme.transcriptSpace(ConversationTranscriptMetrics.replyBlockSpaceBelow)
        }
        // Under a status line ChatKit keeps `smallTranscriptSpace` (6 pt at
        // Large, iOS 27.0 "Delivered" to the next bubble), even in a run.
        if previousLayout.endsWithCaption { gap = max(gap, ConversationTheme.footerGap) }
        // A tapback badge that clears the bubble above sideways rises beside it.
        let layout = layoutCache.layout(for: model, width: width, margins: transcriptMargins)
        if !model.reactionKinds.isEmpty, let anchor = layout.reactionAnchor {
            let corner = CGRect(x: anchor.x - (model.isOutgoing ? 0 : 1), y: anchor.y, width: 1, height: 1)
            let platter = ConversationTapbackGeometry.platterFrame(forBody: corner, onTrailingCorner: !model.isOutgoing)
            let badge = ReactionBadgeView.frame(count: model.reactionKinds.count, platter: platter, pointsLeft: model.isOutgoing)
            let topsRow = layout.quoteFrame == nil && layout.senderNameFrame == nil
            let rise = ConversationTapbackGeometry.rise(badge: badge, rowAbove: previousLayout.contentFrame, badgeTopsRow: topsRow)
            if rise > 0 { return gap - overhang - rise }
        }
        return max(0, gap - overhang)
    }

    struct RowMetrics {
        var height: CGFloat = .nan
        var spacing: CGFloat = .nan
    }

    /// Forgets every measurement (width, margin or appearance changed).
    func invalidateRowMetrics() {
        rowMetrics = Array(repeating: RowMetrics(), count: rows.count)
    }

    /// Metrics for the new rows. A row keeps its height when it is unchanged,
    /// and its spacing when, in addition, the row above it is the same
    /// unchanged row (spacing depends only on the pair).
    private func carriedRowMetrics(newIDs: [String], oldIndex: (String) -> Int?, updated: [IndexPath]) -> [RowMetrics] {
        var metrics = [RowMetrics](repeating: RowMetrics(), count: newIDs.count)
        guard rowMetrics.count == rows.count else { return metrics }
        var changed = [Bool](repeating: false, count: newIDs.count)
        for indexPath in updated { changed[indexPath.item] = true }
        var previousOld: Int?
        for (index, id) in newIDs.enumerated() {
            let old = oldIndex(id)
            defer { previousOld = changed[index] ? nil : old }
            guard let old, !changed[index] else { continue }
            metrics[index].height = rowMetrics[old].height
            let samePredecessor = index == 0 ? old == 0 : previousOld.map { $0 == old - 1 } ?? false
            if samePredecessor { metrics[index].spacing = rowMetrics[old].spacing }
        }
        return metrics
    }

    private func isMessage(_ index: Int) -> Bool {
        if case .message = rows[index] { return true }
        return false
    }

    func transcriptAppearance(at index: Int) -> ConversationTranscriptLayout.Appearance {
        appearances[rows[index].id] ?? .none
    }
}

// MARK: - Prefetch

/// Rows about to scroll on screen get their expensive pieces ready off the
/// main thread: photos fetched and decoded at display size, and send-effect
/// text glyphs rendered into the shared cache. The cell then finds both
/// ready instead of doing that work in the frame it appears. Driven from
/// scrolling (a screen above and below the visible rows), so it runs for
/// drags, flings and programmatic scrolls alike.
extension ConversationViewController {
    func prefetchAroundVisibleRows() {
        let bounds = collectionView.bounds
        guard bounds.width > 0, bounds.height > 0, !rows.isEmpty else { return }
        let range = layout.itemRange(in: bounds.insetBy(dx: 0, dy: -bounds.height))
        guard range != prefetchedRange else { return }
        let previous = prefetchedRange
        prefetchedRange = range
        for index in range where !previous.contains(index) {
            prefetch(index: index)
        }
    }

    private func prefetch(index: Int) {
        guard index < rows.count, case let .message(model) = rows[index] else { return }
        let width = collectionView.bounds.width
        let scale = view.window?.screen.scale ?? traitCollection.displayScale
        let cellLayout = layoutCache.layout(for: model, width: width, margins: transcriptMargins)
        for (index, frame) in cellLayout.imageFrames.enumerated() where index < model.message.mediaAttachments.count {
            let attachment = model.message.mediaAttachments[index]
            let pixelWidth = frame.width * scale
            guard ConversationImageLoader.shared.cachedImage(for: attachment, pixelWidth: pixelWidth) == nil else { continue }
            Task { _ = await ConversationImageLoader.shared.image(for: attachment, pixelWidth: pixelWidth) }
        }
        guard !model.message.isScheduled, let size = cellLayout.textFrame?.size else { return }
        let text = layoutCache.attributedText(for: model)
        guard ConversationRichTextStyler.hasEffects(text) else { return }
        let resolved = PrefetchText(text.resolvingDynamicColors(with: collectionView.traitCollection))
        let seed = ConversationTextEffectMotion.seed(model.rowID)
        Task.detached(priority: .userInitiated) {
            ConversationTextEffectLayer.prepare(
                text: resolved.value, textSize: size, scale: max(1, scale),
                cacheToken: ConversationEffectLabel.resolvedCacheToken, warmingSeed: seed
            )
        }
    }
}

/// Rows handed to a measuring task (immutable value models).
private struct MeasureWork: @unchecked Sendable {
    let models: [MessageRowModel]
}

private struct MeasuredBatch: @unchecked Sendable {
    let items: [MessageLayoutCache.Measured]
}

/// An immutable attributed string handed to a prefetch task.
private struct PrefetchText: @unchecked Sendable {
    let value: NSAttributedString
    init(_ value: NSAttributedString) { self.value = value }
}

/// The transcript reports the composer band (and keyboard) as its bottom
/// safe area, so the system bottom scroll edge effect covers the composer
/// wherever it sits instead of the screen edge behind the keyboard. Content
/// insets are managed by hand (adjustment is off), so this changes nothing else.
final class TranscriptCollectionView: UICollectionView {
    /// The host's opt-in system edge covers the full avatar/name header,
    /// rather than ending at the status bar's safe area.
    var edgeTopInset: CGFloat = 0 {
        didSet { if edgeTopInset != oldValue { safeAreaInsetsDidChange() } }
    }
    var edgeBottomInset: CGFloat = 0 {
        didSet { if edgeBottomInset != oldValue { safeAreaInsetsDidChange() } }
    }

    /// The transcript's own scroll indicator, placed with each layout pass and shown for a
    /// moment where UIKit would flash its own.
    weak var ownIndicator: ConversationScrollKnob?

    override func flashScrollIndicators() {
        if ownIndicator?.flash() == true { return }
        super.flashScrollIndicators()
    }

    /// How far ahead of the content offset the rows are drawn, along the
    /// motion (`ConversationDecelerationFill`); 0 draws them in place.
    var drawingLead: CGFloat = 0 {
        didSet {
            guard drawingLead != oldValue else { return }
            for cell in visibleCells { Self.place(cell, offset: rowOffset(for: cell)) }
        }
    }
    #if DEBUG
    /// DEBUG lab (transcript dynamics): how far below its layout place each
    /// visible cell's content is drawn.
    var cellOffset: ((UICollectionViewCell) -> CGFloat)?
    #endif

    override func layoutSubviews() {
        // Before UIKit places its pockets in this pass, so a hidden edge
        // never gets a pocket; again after, once the content size is current.
        updateBottomEdgeEffect()
        super.layoutSubviews()
        if updateBottomEdgeEffect() { setNeedsLayout() }
        // Cells placed in this pass (reused ones too) take the current lead.
        for cell in visibleCells { Self.place(cell, offset: rowOffset(for: cell)) }
        ownIndicator?.place()
        // Outgoing bubbles' gradient is fixed to the screen. Placed here,
        // after the cells for this offset are placed, not on scroll: a cell
        // reused at the other edge would otherwise show the gradient of the
        // place it left for a frame (its bubble keeps its size, so it does
        // not lay out again).
        for case let cell as MessageCell in visibleCells { cell.updateScreenGradients() }
    }

    /// The bottom soft edge is live only while content lies under the
    /// composer band (see `ConversationScrollEdgePolicy`): at rest on the
    /// newest message it draws nothing, but a live pocket makes the render
    /// server redraw most of the screen on every frame a row animates.
    /// Returns whether it changed.
    @discardableResult
    private func updateBottomEdgeEffect() -> Bool {
        guard #available(iOS 26.0, *) else { return false }
        let hidden = !ConversationScrollEdgePolicy.contentUnderBottomBar(
            contentHeight: contentSize.height,
            offsetY: contentOffset.y,
            viewportHeight: bounds.height,
            bottomInset: adjustedContentInset.bottom
        )
        guard bottomEdgeEffect.isHidden != hidden else { return false }
        bottomEdgeEffect.isHidden = hidden
        return true
    }

    /// How far below its layout place `cell`'s content is drawn.
    private func rowOffset(for cell: UICollectionViewCell) -> CGFloat {
        #if DEBUG
        if let cellOffset { return cellOffset(cell) }
        #endif
        return -drawingLead
    }

    /// Draws `cell`'s content `offset` points below its layout place.
    static func place(_ cell: UICollectionViewCell, offset: CGFloat) {
        guard cell.layer.sublayerTransform.m42 != offset else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cell.layer.sublayerTransform = offset == 0 ? CATransform3DIdentity : CATransform3DMakeTranslation(0, offset, 0)
        CATransaction.commit()
        (cell as? MessageCell)?.updateScreenGradients()
    }

    override var safeAreaInsets: UIEdgeInsets {
        var insets = super.safeAreaInsets
        insets.top = max(insets.top, edgeTopInset)
        insets.bottom = max(insets.bottom, edgeBottomInset)
        return insets
    }

    /// As in Messages (`CKTranscriptCollectionViewController loadView`), the
    /// scroll pan may move sideways so a left drag reaches the send-time
    /// drawer with the scroll view's own slop and no directional lock; the
    /// content itself never scrolls sideways (the drawer draws the offset).
    override init(frame: CGRect, collectionViewLayout layout: UICollectionViewLayout) {
        super.init(frame: frame, collectionViewLayout: layout)
        alwaysBounceHorizontal = true
        showsHorizontalScrollIndicator = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var contentOffset: CGPoint {
        get { super.contentOffset }
        set { super.contentOffset = CGPoint(x: 0, y: newValue.y) }
    }

    override func setContentOffset(_ contentOffset: CGPoint, animated: Bool) {
        super.setContentOffset(CGPoint(x: 0, y: contentOffset.y), animated: animated)
    }
}

#endif
