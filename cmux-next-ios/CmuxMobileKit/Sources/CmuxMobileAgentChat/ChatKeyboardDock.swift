#if os(iOS)
import CmuxMobileDesign
import CmuxMobileSupport
import CmuxSpinner
import QuartzCore
import SwiftUI
import UIKit

/// Where the agent chat's bottom stack (composer, permission bar) lives.
enum ChatDockPlacement {
    /// The controller hosts the stack, pinned to the keyboard layout guide
    /// (the pushed chat).
    case owned
    /// Someone else draws the stack (a workspace tab's TabsKit accessory).
    /// It rides the keyboard from its resting place; the surface reports its
    /// height and resting bottom, and the transcript follows the keyboard
    /// layout guide itself so the two move in the same animation.
    case external
}

/// Scrolls the transcript on the surface's behalf (jump to bottom, demos).
@MainActor
protocol ChatTranscriptScrolling: AnyObject {
    func scrollTranscript(toTop: Bool, animated: Bool)
    /// A jump to the top that holds for the chat's first page ends, the reader where they are.
    func cancelTopHold()
    /// Find in Chat: brings content y `y` (the transcript's own coordinates) under the header
    /// and the find bar, and stops following the newest turn.
    func scrollTranscript(toContentY y: CGFloat, animated: Bool)
    /// Find in Chat: brings the transcript row that draws the block `findBlock` (an
    /// `AgentChatFind` key) under the header, at `position` (0...1) of its height.
    func revealFindBlock(_ findBlock: String, position: Double, animated: Bool)
    /// Previous/Next Turn: the turn being read among `turnIDs` (its index) and whether its
    /// prompt is scrolled above the top of the view.
    func readingTurn(among turnIDs: [String]) -> (index: Int, aboveTop: Bool)?
    /// The composer sent `sent`: the transcript shows it leaving the field and brings it to where it
    /// rests (`ChatSendMotion`). False: it does neither, and the surface brings a reader who scrolled
    /// up to the newest row as before.
    func promptSent(_ sent: ChatSentPrompt) -> Bool
}

extension ChatTranscriptScrolling {
    func promptSent(_ sent: ChatSentPrompt) -> Bool { false }
}

extension ChatTranscriptScrolling {
    /// Only the transcript that holds a jump has one to end.
    func cancelTopHold() {}
}

/// The agent chat transcript as a UIKit scroll view with a keyboard-docked
/// composer, the way Messages, Telegram and ChatGPT behave:
///
/// - The composer's bottom is constrained to `keyboardLayoutGuide` (8 pt above
///   the keyboard, or 8 pt above the bottom safe area), so UIKit moves it in
///   the keyboard's own animation and with the finger during an interactive
///   dismissal.
/// - The transcript's bottom content inset is the composer's top, recomputed
///   in the same layout pass, and the content offset changes with the inset
///   wherever the reader is (`ChatBottomPin`): what sits right above the
///   composer rides it, the newest turn or a turn mid-history, and the top of
///   the transcript is what gets covered.
/// - Short content (and the empty state) sits at the bottom / centers in the
///   space between the header and the composer.
/// - `keyboardDismissMode = .interactive`: dragging the transcript down past
///   the composer pulls the keyboard down with the finger.
///
/// SwiftUI's `ScrollView` + `.safeAreaInset` kept the content offset when the
/// keyboard came up, so the keyboard covered the bottom of the transcript
/// instead (user report, iOS 27 device).
@MainActor
final class ChatTranscriptController: UIViewController, UIScrollViewDelegate, ChatTranscriptScrolling {
    let placement: ChatDockPlacement
    let surface: AgentChatSurface
    var topInset: CGFloat? { didSet { if oldValue != topInset { view.setNeedsLayout() } } }
    /// A workspace tab's side safe-area insets (physical: left and right; iPhone Duo's vertical
    /// bar on one side), which the page's UIKit views do not get as a safe area. The rows, the
    /// dock, the jump button, the empty state and the scroll indicator keep between these or the
    /// view's own side safe area, whichever is larger; the backdrop runs under them.
    var sideInsets = UIEdgeInsets.zero { didSet { if oldValue != sideInsets { view.setNeedsLayout() } } }
    /// The tab chrome's bottom edge when `topInset` adds spacing under it: where the scroll
    /// indicator starts (`runIndicator`). Nil: the header's bottom edge.
    var chromeBottom: CGFloat? { didSet { if oldValue != chromeBottom { view.setNeedsLayout() } } }
    var onUserScroll: ((CGFloat) -> Void)?
    /// The view between its side insets (`sideInsets`): where the controls center.
    private let band = UILayoutGuide()
    private var bandLeft: NSLayoutConstraint?
    private var bandRight: NSLayoutConstraint?

    /// The transcript: a collection view of reused rows (`ChatTranscriptList`).
    private let list: ChatTranscriptList
    private var scrollView: ChatTranscriptCollectionView { list.collectionView }
    /// Workspace chats have no navigation bar to provide a native top edge: TabsKit's top bar is
    /// drawn over the page, and this strip under it shapes the system's edge to the bar
    /// (`TopBarEdgeShelf`).
    private let topShelf = TopBarEdgeShelf()
    /// From the bottom stack's top to the page's bottom: the rows read up the transcript fade into
    /// the page under the composer or the approval panel, as they do under the clock and under the
    /// terminal's composer. Without it the rows showed sharp in the strip under the stack, and the
    /// stack looked like it floated over the chat (I25, 2026-12-04).
    ///
    /// Drawn by hand, as before (Aziz, 2026-12-06: only the top edge is the system's); iOS 27.2 also
    /// has no system bottom edge for this stack. The stack is SwiftUI in its
    /// own host (640 pt tall), so its glass cannot be the edge's container (an edge shaped to that
    /// host covered 722 pt of a 17 Pro), and a container here draws no edge for a stand-in element:
    /// an empty label, a clear label with text and an empty button drew none (rows stayed sharp under
    /// the composer), and a glass view drew a glass panel with a hard top line, not the edge
    /// (2026-12-06, NativeScrollEdgeParityUITests and ChatBottomEdgeUITests). Listed in
    /// `scripts/cmux-next/native-scroll-edges-baseline.tsv` with this reason.
    private let bottomFade = EdgeFadeView(edge: .bottom)
    let emptyHost: UIHostingController<AnyView>
    private var dockHost: UIHostingController<AnyView>?
    private var dockContainer: PassthroughView?
    /// The owned stack's host height: room for the tallest stack (queue,
    /// suggestions, an 8-line field, attachments).
    static let dockHostHeight: CGFloat = 640
    private var jumpHost: UIHostingController<AnyView>?
    /// The bottom stack's frame (the hosted dock, or the external stack's
    /// computed place).
    private let dockGuide = UILayoutGuide()
    let openArea = UILayoutGuide()
    private var openAreaTop: NSLayoutConstraint?
    private var dockHeightConstraint: NSLayoutConstraint?
    private var externalRestBottom: NSLayoutConstraint?
    private var externalRestBottomMax: NSLayoutConstraint?
    private var contentHeight: CGFloat = 0
    /// The stack's measured height (the guide's height follows it).
    private var stackHeight: CGFloat = 96 {
        didSet {
            #if DEBUG
            markDrawnStackHeight()
            #endif
        }
    }
    private var positionedInitially = false
    private var shownIdentity: ObjectIdentifier?
    private var keyboardPin: NSLayoutConstraint?
    private var fallbackPin: NSLayoutConstraint?
    private let notifiedKeyboard = UILayoutGuide()
    /// Offset of the notified keyboard's top from the view's bottom (<= 0).
    private var notifiedKeyboardTop: NSLayoutConstraint?
    private var dragLink: CADisplayLink?
    /// The keyboard layout guide did not move with a docked keyboard: seen
    /// on the iOS 27.0 simulator (24A434), where the guide stayed at the
    /// bottom edge for this transcript and for Chief's conversation while
    /// SwiftUI's keyboard inset moved. From then on the stack follows the
    /// keyboard's notifications (inside their animation) and, while a drag
    /// dismisses the keyboard, its drawn frame every display frame.
    private static var layoutGuideStalls = false
    private var lastOffsetY: CGFloat = 0
    /// The jump button's rule (clamped distance, hysteresis; see
    /// `JumpToBottomVisibility`).
    private var jumpVisibility: JumpToBottomVisibility
    /// The jump circle's host size: fixed, so the host never resizes when the
    /// button appears (a hosting view that grew from its empty size inside a
    /// layout animation flew the circle in from the host's old frame).
    static let jumpHostSize: CGFloat = 44
    /// From the jump button's host down to the stack's top edge.
    static let jumpGap: CGFloat = 8
    /// The external stack's bottom with the keyboard down, view coordinates.
    private var externalRest: CGFloat?
    /// The keyboard's last notified frame is docked on screen (`keyboardWillChangeFrame`).
    private var keyboardUp = false
    /// Until then the keyboard is moving (its notified animation, a little past it): the external
    /// stack is somewhere between two places, not resting (`externalMetricsChanged`).
    private var keyboardSettlesAt: CFTimeInterval = 0
    /// A disclosure the person tapped is opening or closing (`holdForDisclosure`): until its
    /// animation completes, the tapped line stays where it is drawn.
    private var foldHolding = false
    /// The tab grid holds this page (`AgentChatSurface.holdsTranscript`): the bottom inset waits for
    /// the zoom and then follows it, so the keyboard leaving with Tabs moves nothing on the page.
    private var zoomHold = TranscriptZoomHold()
    private var zoomLink: CADisplayLink?
    /// A safety cap on the hold, should the animation's completion never come (a view torn down
    /// mid-animation). The hold normally ends on that completion (`toggleDisclosure`).
    private var foldHoldCap: Task<Void, Never>?
    static let foldHoldCapSeconds: Double = 1.5
    /// The insets the header and the stack ask for (`updateInsets`). The scroll view's own insets add
    /// the room the follow holds under the last row and what a chase still crosses (`slack`).
    private var pinnedTop: CGFloat = 0
    private var pinnedBottom: CGFloat = 0
    /// Room added to the pinned insets so the drawn offset stays in range while the follow holds what
    /// the rows gave back or a chase crosses it (UIKit would clamp it there in one frame). It follows
    /// the offset while the chat follows; under the reader's finger it only shrinks, so a pull past an
    /// end still bounces.
    private var slack = UIEdgeInsets.zero
    /// `place` is writing the insets and the offset: the scrolls that raises are this controller's,
    /// never the reader's, so they decide nothing about following (I36: a clamp to the new end while
    /// the keyboard went down turned following on, and the follow then pulled the reader to the
    /// newest row).
    private var placing = false
    /// The offset `place` last asked for, before UIKit rounded it to the pixel grid. A pinned reader's
    /// offset moves by the stack's move each frame from this, not from the rounded offset, whose
    /// remainders can add up over a growth's frames (17 Pro run, 2026-12-04: the rows moved 63.0 pt
    /// for the composer's 64.01 after three lines). Nil once anything else moved the offset.
    private var placedY: CGFloat?
    /// The follow's move to the newest row (`ChatFollowChase`, I57/I58), written each display frame
    /// while it runs; nil at rest.
    private var chase: ChatFollowChase?
    #if DEBUG
    /// What moved the transcript under the reader (`ChatShiftRecorder`), while the performance tools listen.
    private var shiftRecorder: ChatShiftRecorder?
    /// How many times the stack said its drawn height (`stackHeightFrame`): a shift's cause says
    /// whether the height it left was ever drawn.
    private var stackReports = 0
    /// Holds the opening rows undrawn (`holdOpeningRows`); nil when none are held.
    private var openHold: FrameClock.Token?
    private var openHoldBegan: CFTimeInterval = 0
    /// What the composer stack and the first rows did as the chat opened, sent once (`chat.openTrace`).
    private var openTrace = OpenTrace()
    private struct OpenTrace {
        var began = CACurrentMediaTime()
        var stack: [(at: CFTimeInterval, from: CGFloat, to: CGFloat)] = []
        var rowsAt: CFTimeInterval?
        var stackAtRows: CGFloat = 0
        var placedEmpty = false
        var sent = false
        /// A second of display frames after the rows: the gap from the newest row's bottom to the stack's top.
        var token: FrameClock.Token?
        var firstGap: CGFloat?
        /// The gap as the last layout pass left it, not yet taken by a display frame.
        var pendingGap: CGFloat?
        var gapMin = CGFloat.greatestFiniteMagnitude
        var gapMax = -CGFloat.greatestFiniteMagnitude
        var hidden = 0
    }
    /// How long the opening rows wait for the composer at most (6 frames at 60 Hz).
    private static let openHoldSeconds: CFTimeInterval = 0.1
    #endif
    private var chaseLink: CADisplayLink?
    private var chaseTime: CFTimeInterval?
    /// The message the composer just sent, while its copy flies to where it rests (`ChatSendMotion`).
    private var sendFlight: SendFlight?
    private var sendLink: CADisplayLink?
    /// When the message whose scroll has not started yet was sent: the scroll starts with the layout
    /// pass that brings its row (a frame or two later) and is drawn where it would be by then.
    private var sendScrollFrom: CFTimeInterval?
    /// Where the transcript rests for the message just sent (its offset), from the tap until the
    /// list has the message's row: the transcript is put there in the tap's own frame, before the
    /// row exists, and Core Animation scrolls to it (`startSendScroll`).
    private var sendTarget: CGFloat?
    private var sendTargetAt: CFTimeInterval = 0
    /// The rows that scroll away over the top during the send's scroll, as drawn at the tap: the
    /// list no longer draws them once the transcript is at its new offset.
    private var sendScrollSnapshot: UIView?
    private static let sendScrollKey = "send.scroll"
    #if DEBUG
    /// The send that started a turn last, for the trace's `ChatSendTransitionMeter`: how many there
    /// were, when it was sent, whether the chat showed rows then, and the newest row it showed.
    private var sendTraced: (serial: Int, at: CFTimeInterval, hadTurns: Bool, olderRow: String?, promptID: String)?
    #endif
    /// How long before its first frame the running chase began (`ChatFollowChase.step`'s `late`).
    private var chaseLate: Double = 0
    /// Rows hidden while the flying copy stands in for them.
    private let sendHidden = NSHashTable<UICollectionViewCell>.weakObjects()
    /// Gives held room back once the content has been still for `ChatFollowChase.quietSeconds`.
    private var heldRoomRelease: Task<Void, Never>?
    /// The last display frame a chase wrote (DEBUG trace: `chatPinMotion`).
    private var chaseDrawnAt: CFTimeInterval = 0
    /// Until when a following chat lands on its newest row at once instead of rising to it: just
    /// after it is first placed there (its rows are measured into place as it opens, I36), and after
    /// every row is laid out again at another width or text size (`ChatFollowChase.openSeconds`).
    private var landsAtOnceUntil: CFTimeInterval = 0
    /// `chat.openArrival` `rise`: a turn began under rows already drawn while the chat lands at once
    /// (`landsAtOnceUntil`): the chat rises to it, until that rise ends.
    private var risesInOpen = false
    private var lastBoundsSize = CGSize.zero
    /// The last chase frame's motion (`chatPinMotion`).
    private var lastChaseMotion: ChatFollowMotion = .none
    #if DEBUG
    private var trace: ChatKeyboardTrace?
    /// `stackHeight` as a bare layer's height, so the trace reads it from the same commit as the
    /// transcript's drawn offset (`drawnStackHeight`). Its own actions are off, so a change never
    /// animates and needs no transaction of its own (`markDrawnStackHeight`).
    private let drawnStackMarker: CALayer = {
        let marker = CALayer()
        marker.actions = ["bounds": NSNull(), "position": NSNull()]
        return marker
    }()
    #endif

    /// Gap between the stack and the keyboard (or the bottom safe area).
    static let dockGap: CGFloat = 8
    /// Space between the last turn and the stack.
    static let contentGap: CGFloat = 8

    init(placement: ChatDockPlacement, surface: AgentChatSurface, store: AgentChatStore,
         empty: AnyView, dock: AnyView?, jump: AnyView?) {
        let openMark = ChatOpenTrace.mark()
        defer { ChatOpenTrace.end("ctl.init", openMark) }
        self.placement = placement
        self.surface = surface
        list = ChatTranscriptList(store: store, surface: surface)
        emptyHost = UIHostingController(rootView: empty)
        if dock != nil { dockHost = UIHostingController(rootView: AnyView(EmptyView())) }
        if let jump { jumpHost = UIHostingController(rootView: jump) }
        jumpVisibility = JumpToBottomVisibility(isShown: surface.showJump)
        shownIdentity = ObjectIdentifier(store)
        super.init(nibName: nil, bundle: nil)
        list.collectionView.didLayout = { [weak self] in self?.transcriptLaidOut() }
        list.reloaded = { [weak self] in self?.keepTopIntent() }
        list.turnBegan = { [weak self] in
            // Rows that have been on screen for a few frames (the window began when they were placed):
            // before that nothing of the chat was drawn at its old place, and it lands as it opens.
            guard let self, self.positionedInitially, self.surface.following else { return }
            let since = CACurrentMediaTime() - (self.landsAtOnceUntil - ChatFollowChase.openSeconds)
            if since > 0.05, since < ChatFollowChase.openSeconds { self.risesInOpen = true }
            #if DEBUG
            ChatShiftRecorder.cause(String(format: "began since=%.3f rises=%d", since, self.risesInOpen ? 1 : 0))
            #endif
        }
        list.onReopen = { [weak self] in
            guard let self else { return }
            self.endFoldHold(force: true)
            self.stopChase()
            self.heldRoomRelease?.cancel()
            self.heldRoomRelease = nil
            self.slack = .zero
            self.positionedInitially = false
        }
        list.collectionView.willResizeContent = { [weak self] height in self?.transcriptWillResize(to: height) }
        // A tapped disclosure in a row holds its line while it opens or closes (DisclosureReveal).
        list.context.foldHold = TranscriptFoldHold(
            begin: { [weak self] in self?.holdForDisclosure() },
            end: { [weak self] in self?.endFoldHold() },
            swap: { [weak self] in self?.list.showSettlingRows() },
            resize: { [weak self] in self?.list.resizeForFold() }
        )
        if let dock {
            dockHost?.rootView = Self.measuring(dock, alignment: .bottom) { _ in }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Wraps hosted SwiftUI so it takes its ideal height at the proposed width
    /// and reports it; the host's height constraint follows. (A hosting
    /// controller's intrinsic size is measured without a width, which is wrong
    /// for wrapping text.)
    private static func measuring(_ view: AnyView, alignment: Alignment, report: @escaping (CGFloat) -> Void) -> AnyView {
        AnyView(
            ProposedWidthLayout {
                view.rowHeightProbe("root")
            }
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                    #if DEBUG
                    if RowHeightProbe.isEnabled { RowHeightProbe.log("report \(height)") }
                    #endif
                    report(height)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
        )
    }

    /// The rows' environment (open a diff or a file, attachments, links).
    var rowContext: ChatRowContext { list.context }

    /// The hosted views observe the store and the surface themselves, so
    /// their roots are set once: replacing a root on every update put each
    /// change in a fresh, unanimated transaction (the composer's collapse
    /// snapped instead of animating).
    /// `store`: the store the transcript shows. A different store (the tab's
    /// session was replaced) sets the roots again.
    func update(store: AgentChatStore, empty: AnyView, dock: AnyView?, jump: AnyView?) {
        let identity = ObjectIdentifier(store)
        if let shown = shownIdentity, shown != identity {
            endFoldHold(force: true)
            list.show(store: store)
            emptyHost.rootView = empty
            if let dock {
                dockHost?.rootView = Self.measuring(dock, alignment: .bottom) { _ in }
            }
            if let jump { jumpHost?.rootView = jump }
            stopChase()
            topIntent = false
            endTopSwap()
            endTopWait()
            heldRoomRelease?.cancel()
            heldRoomRelease = nil
            slack = .zero
            positionedInitially = false
            surface.following = true
        }
        shownIdentity = identity
        jumpHost?.view.isUserInteractionEnabled = surface.showJump
        if placement == .external { externalMetricsChanged() }
    }

    /// The Mac's chat look (``CmuxMobileChatLook``), or nil for the stock chat: the transcript is
    /// clear over the chat's backdrop (`CmuxMobileChatBackdrop`, which the host draws behind it),
    /// its rows take the theme's light or dark style and the bottom fade its ground.
    func applyChatLook(_ look: CmuxMobileChatLook?) {
        loadViewIfNeeded()
        let background: UIColor = look == nil ? .cmuxMobileBackground : .clear
        if scrollView.backgroundColor != background { scrollView.backgroundColor = background }
        let style = look?.interfaceStyle ?? .unspecified
        if overrideUserInterfaceStyle != style { overrideUserInterfaceStyle = style }
        bottomFade.ground = look?.groundColor
    }

    override func viewDidLoad() {
        let openMark = ChatOpenTrace.mark()
        defer { ChatOpenTrace.end("ctl.viewDidLoad", openMark) }
        super.viewDidLoad()
        view.backgroundColor = .clear
        #if DEBUG
        drawnStackMarker.opacity = 0
        drawnStackMarker.actions = ["bounds": NSNull()]
        view.layer.addSublayer(drawnStackMarker)
        markDrawnStackHeight()
        #endif
        // Docked keyboards only. With `followsUndockedKeyboard` the guide
        // never left the bottom edge on iOS 27 (the composer stayed behind
        // the keyboard); iOS 26 tracked either way.
        view.keyboardLayoutGuide.followsUndockedKeyboard = false
        view.keyboardLayoutGuide.usesBottomSafeArea = false
        view.addLayoutGuide(dockGuide)
        view.addLayoutGuide(openArea)
        view.addLayoutGuide(band)
        let bandLeft = band.leftAnchor.constraint(equalTo: view.leftAnchor)
        let bandRight = band.rightAnchor.constraint(equalTo: view.rightAnchor)
        self.bandLeft = bandLeft
        self.bandRight = bandRight
        NSLayoutConstraint.activate([
            bandLeft, bandRight,
            band.topAnchor.constraint(equalTo: view.topAnchor),
            band.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        // The person's own text size changed: a chat's zoom steps from the new size.
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: ChatTranscriptController, _: UITraitCollection) in
            if let display = controller.appliedDisplay { controller.applyDisplay(display) }
        }
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.contentInsetAdjustmentBehavior = .never
        // The indicator's insets are the whole of its track (`runIndicator`): no safe area on top.
        scrollView.automaticallyAdjustsScrollIndicatorInsets = false
        scrollView.keyboardDismissMode = .interactive
        scrollView.alwaysBounceVertical = true
        scrollView.backgroundColor = .cmuxMobileBackground
        // Under TabsKit's bar (`.external`) on iOS 27, `topShelf` makes it `.automatic`.
        scrollView.topEdgeEffect.style = .soft
        list.scrollDelegate = self
        // A finger took the scroll indicator cmux draws (`ChatIndicatorMode.app`): the reader's own
        // move, as a drag of the page is. Its fling and any chase of the newest row end, and the
        // transcript stops following until the reader is back at the newest row.
        list.placeGrabbed = { [weak self] in
            guard let self else { return }
            scrollView.haltScrollMomentum()
            endFoldHold(force: true)
            stopChase()
            surface.following = false
        }
        // Safari's bottom bar: a tap on the page while the field is being edited ends the
        // editing and lowers the keyboard (CMUX-34). The draft stays in the composer, and the
        // tap still reaches the row under it (a disclosure, a link).
        transcriptTap.addTarget(self, action: #selector(transcriptTapped(_:)))
        transcriptTap.cancelsTouchesInView = false
        transcriptTap.delegate = TranscriptTapDelegate.shared
        scrollView.addGestureRecognizer(transcriptTap)
        view.addSubview(scrollView)
        setContentScrollView(scrollView, for: .top)

        if placement == .external {
            topShelf.scrollView = scrollView
            view.addSubview(topShelf)
        }

        // Under the stack, above the rows; the stack's own views (and TabsKit's) draw over it.
        // The system's bottom edge stays off, so it never stacks on the fade.
        scrollView.bottomEdgeEffect.isHidden = true
        bottomFade.isUserInteractionEnabled = false
        bottomFade.isAccessibilityElement = false
        bottomFade.alpha = 0
        bottomFade.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bottomFade)
        NSLayoutConstraint.activate([
            bottomFade.topAnchor.constraint(equalTo: dockGuide.topAnchor),
            bottomFade.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            bottomFade.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bottomFade.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        for host in [emptyHost] + [dockHost, jumpHost].compactMap({ $0 }) {
            addChild(host)
            host.safeAreaRegions = []
            host.view.backgroundColor = .clear
            host.view.translatesAutoresizingMaskIntoConstraints = false
        }
        emptyHost.sizingOptions = [.intrinsicContentSize]

        view.addSubview(emptyHost.view)
        emptyHost.view.isUserInteractionEnabled = false

        let openTop = openArea.topAnchor.constraint(equalTo: view.topAnchor)
        openAreaTop = openTop
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            dockGuide.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            dockGuide.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            openTop,
            openArea.bottomAnchor.constraint(equalTo: dockGuide.topAnchor),
            openArea.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            openArea.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            emptyHost.view.centerXAnchor.constraint(equalTo: band.centerXAnchor),
            emptyHost.view.centerYAnchor.constraint(equalTo: openArea.centerYAnchor),
            emptyHost.view.widthAnchor.constraint(lessThanOrEqualTo: band.widthAnchor, constant: -40),
        ])

        // Above a docked keyboard (the guide's top is the view's bottom when
        // it is hidden). With a hardware keyboard the guide can report a
        // 0-wide 44 pt frame near the top of the screen (the terminal's
        // composer jumped there, feat-cnx-ios-e2e); `keyboardPinApplies`
        // switches the pin off for such a frame and the stack rests.
        let pin = dockGuide.bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor, constant: -Self.dockGap)
        pin.isActive = !Self.layoutGuideStalls
        keyboardPin = pin
        // The same pin against the keyboard's frame from its notifications,
        // for when the layout guide stalls (see `layoutGuideStalls`).
        view.addLayoutGuide(notifiedKeyboard)
        let notifiedTop = notifiedKeyboard.topAnchor.constraint(equalTo: view.bottomAnchor)
        notifiedKeyboardTop = notifiedTop
        let fallback = dockGuide.bottomAnchor.constraint(lessThanOrEqualTo: notifiedKeyboard.topAnchor, constant: -Self.dockGap)
        fallback.isActive = Self.layoutGuideStalls
        fallbackPin = fallback
        NSLayoutConstraint.activate([
            notifiedTop,
            notifiedKeyboard.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            notifiedKeyboard.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            notifiedKeyboard.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        switch placement {
        case .owned:
            guard let hosted = dockHost?.view else { break }
            // A tall, transparent host whose bottom rides the keyboard: the
            // stack grows and shrinks inside it on its own (SwiftUI)
            // animation, so UIKit only ever translates it and the card's
            // bottom stays exactly on the host's. Touches on the empty part
            // fall through to the transcript.
            let dock = PassthroughView()
            dock.translatesAutoresizingMaskIntoConstraints = false
            dock.addSubview(hosted)
            view.addSubview(dock)
            dockContainer = dock
            dock.interactiveHeight = 96
            let height = dockGuide.heightAnchor.constraint(equalToConstant: 96)
            dockHeightConstraint = height
            let rest = dock.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -Self.dockGap)
            rest.priority = .defaultLow
            NSLayoutConstraint.activate([
                hosted.topAnchor.constraint(equalTo: dock.topAnchor),
                hosted.bottomAnchor.constraint(equalTo: dock.bottomAnchor),
                hosted.leadingAnchor.constraint(equalTo: dock.leadingAnchor),
                hosted.trailingAnchor.constraint(equalTo: dock.trailingAnchor),
                dock.leadingAnchor.constraint(equalTo: band.leadingAnchor),
                dock.trailingAnchor.constraint(equalTo: band.trailingAnchor),
                dock.heightAnchor.constraint(equalToConstant: Self.dockHostHeight),
                dock.bottomAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -Self.dockGap),
                rest,
                height,
                dockGuide.bottomAnchor.constraint(equalTo: dock.bottomAnchor),
            ])
            // A downward swipe on the composer takes the keyboard down too.
            let pan = UIPanGestureRecognizer(target: self, action: #selector(dockPanned(_:)))
            pan.cancelsTouchesInView = false
            pan.delegate = DockPanDelegate.shared
            dock.addGestureRecognizer(pan)
        case .external:
            let height = dockGuide.heightAnchor.constraint(equalToConstant: 96)
            dockHeightConstraint = height
            let restMax = dockGuide.bottomAnchor.constraint(lessThanOrEqualTo: view.topAnchor, constant: 0)
            let rest = dockGuide.bottomAnchor.constraint(equalTo: view.topAnchor, constant: 0)
            rest.priority = .defaultLow
            externalRestBottom = rest
            externalRestBottomMax = restMax
            NSLayoutConstraint.activate([height, restMax, rest])
        }

        if let jump = jumpHost?.view {
            view.addSubview(jump)
            jump.isUserInteractionEnabled = surface.showJump
            NSLayoutConstraint.activate([
                jump.centerXAnchor.constraint(equalTo: band.centerXAnchor),
                jump.bottomAnchor.constraint(equalTo: dockGuide.topAnchor, constant: -Self.jumpGap),
                jump.widthAnchor.constraint(equalToConstant: Self.jumpHostSize),
                jump.heightAnchor.constraint(equalToConstant: Self.jumpHostSize),
            ])
        }
        for host in [emptyHost] + [dockHost, jumpHost].compactMap({ $0 }) { host.didMove(toParent: self) }

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        surface.scroller = self
        surface.stackHeightFrame = { [weak self] in self?.stackHeightFrame($0) }
        if let height = surface.drawnStackHeight { stackHeightFrame(height) }
        if placement == .external { externalMetricsChanged() }
        #if DEBUG
        if ChatKeyboardTrace.isEnabled { trace = ChatKeyboardTrace(owner: self) }
        #endif
    }

    /// A keyboard frame worth following: as wide as the view and touching
    /// its bottom (a docked software keyboard, or the guide at rest).
    private var keyboardPinApplies: Bool {
        let frame = view.keyboardLayoutGuide.layoutFrame
        return frame.width >= view.bounds.width - 1 && frame.maxY >= view.bounds.maxY - 1
    }

    override func viewDidAppear(_ animated: Bool) {
        let openMark = ChatOpenTrace.mark()
        defer { ChatOpenTrace.end("ctl.appear", openMark) }
        super.viewDidAppear(animated)
        // The push has landed: warm the rows' first draws now, not under the push animation.
        list.allowWarmUp()
        #if DEBUG
        // The open bench's composer steps drive this chat's composer.
        ChatOpenTrace.surface = surface
        if shiftRecorder == nil { shiftRecorder = ChatShiftRecorder.startIfWanted(shiftPort()) }
        // A chat that stays empty says what its composer did too.
        if shiftRecorder != nil {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard let self, self.openTrace.rowsAt == nil else { return }
                self.sendOpenTrace()
            }
        }
        // `CMUX_MOBILE_CHAT_BENCH=1`: the scroll bench drives this transcript once it has loaded.
        if ChatScrollBench.isRequested { ChatScrollBench.start(benchPort()) }
        #endif
    }

    #if DEBUG
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        showOpeningRows("gone")
        shiftRecorder?.stop()
        shiftRecorder = nil
    }
    #endif

    override func viewDidLayoutSubviews() {
        let openMark = ChatOpenTrace.mark()
        defer { ChatOpenTrace.end("ctl.layout", openMark) }
        super.viewDidLayoutSubviews()
        #if DEBUG
        if view.bounds.size != lastLaidOutSize {
            noteMotion("bounds", detail: String(format: "%.1fx%.1f->%.1fx%.1f", lastLaidOutSize.width, lastLaidOutSize.height,
                                                view.bounds.width, view.bounds.height))
            lastLaidOutSize = view.bounds.size
        }
        #endif
        applySideInsets()
        list.boundsMayHaveChanged()
        // Every row is laid out again at a new size (a rotation, a resized window).
        if view.bounds.size != lastBoundsSize {
            lastBoundsSize = view.bounds.size
            landAtOnceForAWhile()
        }
        if let pin = keyboardPin, !Self.layoutGuideStalls, pin.isActive != keyboardPinApplies {
            pin.isActive = keyboardPinApplies
            view.setNeedsLayout()
            view.layoutIfNeeded()
            return
        }
        // A stack not measured yet rests from the page's bottom: placed again at the page's size.
        if placement == .external, externalRest == nil { externalMetricsChanged() }
        let top = headerBottom
        if openAreaTop?.constant != top { openAreaTop?.constant = top }
        fitEmptyState()
        updateStackRoom(headerBottom: top)
        scrollView.edgeTopInset = top
        if placement == .external {
            let chromeFrame = CGRect(x: 0, y: 0, width: view.bounds.width, height: top)
            if topShelf.frame != chromeFrame { topShelf.frame = chromeFrame }
        }

        // As in Messages, a transcript drag takes the keyboard once the finger
        // reaches the stack's top edge.
        let padding = max(0, dockGuide.layoutFrame.height + Self.dockGap)
        if abs(view.keyboardLayoutGuide.keyboardDismissPadding - padding) > 0.5 {
            view.keyboardLayoutGuide.keyboardDismissPadding = padding
        }
        updateInsets()
    }

    // MARK: Insets and position

    /// The side insets in effect (`applySideInsets`): the scroll indicator keeps inside them too.
    private var bandInsetLeft: CGFloat { bandLeft?.constant ?? 0 }
    private var bandInsetRight: CGFloat { 0 - (bandRight?.constant ?? 0) }

    /// The side insets in effect, read each layout: a tab's (`sideInsets`) or the view's own
    /// safe area (a pushed chat), side by side, never mirrored.
    private func applySideInsets() {
        let left = max(sideInsets.left, view.safeAreaInsets.left)
        let right = max(sideInsets.right, view.safeAreaInsets.right)
        if bandLeft?.constant != left { bandLeft?.constant = left }
        if bandRight?.constant != -right { bandRight?.constant = -right }
        list.setSideInsets(left: left, right: right)
    }

    /// SwiftUI can consume the safe area before forwarding it to this full-screen
    /// controller. Resolve visible chrome in our coordinates as well, so neither
    /// a pushed chat nor a workspace page can start above the clock or title.
    private var headerBottom: CGFloat {
        var top = max(topInset ?? 0, view.safeAreaInsets.top)
        if let window = view.window {
            let safeTop = view.convert(CGPoint(x: 0, y: window.safeAreaInsets.top), from: window).y
            top = max(top, safeTop)
        }
        if placement == .owned, let navigation = navigationController, !navigation.isNavigationBarHidden {
            let bar = navigation.navigationBar
            top = max(top, view.convert(bar.bounds, from: bar).maxY)
        }
        return max(0, top)
    }

    /// The bottom stack's room for the composer's slash-command list: from the stack's bottom
    /// (the dock guide's, which only the keyboard or the resting place moves) up to under the
    /// header and, for the pushed chat, the top of the dock's host, which draws nothing and
    /// takes no touch past it. The dock measures its stack at its ideal height and proposes no
    /// height, so the stack offers this to its composer as a height (`BottomStackColumn`). A
    /// height from UIKit's layout alone: the list's cap was once read back from where the
    /// stack was drawn, and on an iPhone 16e at AX5 the overflowing stack moved with its own
    /// height, which hung the app on "/" (I35, I52).
    private func updateStackRoom(headerBottom: CGFloat) {
        guard view.window != nil else { return }
        var top = headerBottom + Self.contentGap
        if let dock = dockContainer { top = max(top, dock.frame.minY) }
        let room = max(0, dockGuide.layoutFrame.maxY - top)
        if surface.stackRoom.map({ abs($0 - room) > 0.5 }) ?? true { surface.stackRoom = room }
    }

    /// The stack's top is its bottom (which only the keyboard or the
    /// resting place moves) less its height as drawn this frame.
    private var bottomInset: CGFloat {
        max(0, view.bounds.maxY - (dockGuide.layoutFrame.maxY - stackHeight)) + Self.contentGap
    }

    /// Where the newest row rests on the stack. The content's own height: the scroll view's content
    /// size updates only when it lays out, after this controller's layout pass. The pinned insets: room
    /// the follow holds is not where the newest row rests.
    private var bottomOffset: CGPoint {
        CGPoint(x: 0, y: max(-pinnedTop, contentHeight + pinnedBottom - view.bounds.height))
    }

    /// `devswitch.chat.readerClamp` is `live`: a reader who does not follow is kept inside the
    /// list's content height with every change so far counted, never a smaller one. `heard`: inside
    /// the height of the transcript's last layout pass (`contentHeight`). A reload that puts rows
    /// in above the reader moves the offset down by their height, and until the transcript's next
    /// pass that height is the old one: a layout pass of this controller in between cut a reader
    /// within that height of the newest row back to the old end (the scroll bench, 2026-12-11: a
    /// disclosure tapped as a chat's older rows went in, 2,506 pt).
    static var clampsToLiveHeight: Bool { ChatTranscriptList.clampsReaderToLiveHeight }

    /// `chat.readerClamp` at `live`: the reader is more than 80 pt above the newest row by the list's
    /// height now. Rows measured taller above a reader move the offset down by what they grew before
    /// this controller hears the new height: by the old one the reader looked to be at the newest
    /// row, was taken to follow it, and was thrown there (the scroll bench, 2026-12-11: a reader two
    /// screens up in a 600-row chat after a text size change, back on the newest row).
    private var awayByLiveHeight: Bool {
        guard Self.clampsToLiveHeight else { return false }
        return list.layout.liveContentHeight + pinnedBottom - view.bounds.height - scrollView.contentOffset.y > 80
    }

    /// The content height a reader's offset is kept inside (`clampsToLiveHeight`).
    private var rangeHeight: CGFloat {
        Self.clampsToLiveHeight ? max(contentHeight, list.layout.liveContentHeight) : contentHeight
    }

    private var distanceFromBottom: CGFloat {
        // The list ends before the chat's newest turn (newer turns wait on disk): its end is not
        // the bottom, and resting there follows nothing.
        if list.endsBeforeNewest { return bottomOffset.y - scrollView.contentOffset.y + Self.farFromBottom }
        return bottomOffset.y - scrollView.contentOffset.y
    }

    /// Added to a distance from the bottom while newer turns wait on disk below the list's end.
    private static let farFromBottom: CGFloat = 100_000

    /// The distance from the bottom with the rubber band clamped off: a
    /// pull past either end is not a scroll away from the newest turn.
    ///
    /// Against the content as the list has it now, not `contentHeight`. An offset the list writes
    /// inside its own update (an older page put in above a reader resting at the top, the reader's
    /// row held by the page's height) arrives before this controller's layout pass, when
    /// `contentHeight` is still the content before the page. Measured against that, a page about as
    /// tall as all that was loaded left the reader "within 80 pt of the bottom": the chat took up
    /// following and the next pass put them on the newest row (Aziz on a phone, 2026-12-08).
    private var scrolledDistanceFromBottom: CGFloat {
        var bottom = max(-pinnedTop, list.layout.liveContentHeight + pinnedBottom - view.bounds.height)
        #if DEBUG
        if Self.benchStaleBottom { bottom = bottomOffset.y }
        #endif
        return JumpToBottomVisibility.distance(offsetY: scrollView.contentOffset.y, minOffsetY: -pinnedTop,
                                               maxOffsetY: bottom + (list.endsBeforeNewest ? Self.farFromBottom : 0))
    }

    /// The finger is pulling a docked keyboard down (an interactive
    /// dismissal): it reached the stack, where UIKit hands the drag to the
    /// keyboard (`keyboardDismissPadding`).
    private var keyboardDragging: Bool {
        guard scrollView.isTracking else { return false }
        let keyboardTop = Self.layoutGuideStalls
            ? view.bounds.maxY + (notifiedKeyboardTop?.constant ?? 0)
            : view.keyboardLayoutGuide.layoutFrame.minY
        guard keyboardTop < view.bounds.maxY - 1 else { return false }
        return scrollView.panGestureRecognizer.location(in: view).y >= dockGuide.layoutFrame.minY
    }

    /// Insets from the header and the stack; content shorter than the space
    /// between them sits on the stack. Called in every layout pass, so inside
    /// the keyboard's animation when the keyboard moves the stack.
    private func updateInsets() {
        guard view.bounds.height > 0 else { return }
        let bottom = heldBottom(live: bottomInset)
        let headerBottom = self.headerBottom
        let visible = view.bounds.height - headerBottom - bottom
        // The room under a sent message is what its turn leaves of the view: it changes with the
        // view (the keyboard), in this pass, so the message stays where it rests.
        if abs(list.layout.sentViewport - visible) > 0.01 {
            list.layout.sentViewport = visible
            if list.layout.sentRow != nil { contentHeight = list.layout.currentContentHeight }
        }
        let top = max(headerBottom, headerBottom + visible - contentHeight)
        if foldHolding {
            holdFoldLine(top: top, bottom: bottom, headerBottom: headerBottom)
            return
        }
        // The stack's top edge moved by this much: the keyboard moving it, or the stack growing
        // or shrinking (a composer line, attachments, the suggestions list).
        let bottomDelta = positionedInitially ? bottom - pinnedBottom : 0
        if pinnedTop != top || pinnedBottom != bottom {
            // Resting on the newest turn counts as following it (an
            // interactive dismissal drags the content away mid-gesture, then
            // it settles back).
            if !scrollView.isTracking, !scrollView.isDecelerating, positionedInitially, abs(distanceFromBottom) < 2,
               surface.find?.currentMatch == nil {
                surface.following = true
            }
            #if DEBUG
            noteMotion("insets", detail: String(format: "top=%.1f->%.1f bottom=%.1f->%.1f", pinnedTop, top, pinnedBottom, bottom))
            #endif
            pinnedTop = top
            pinnedBottom = bottom
        }
        #if DEBUG
        let offsetBefore = scrollView.contentOffset.y
        defer { if scrollView.contentOffset.y != offsetBefore { noteMotion("offset", detail: String(format: "%.2f->%.2f", offsetBefore, scrollView.contentOffset.y)) } }
        #endif
        var y = scrollView.contentOffset.y
        if let placedY, abs(placedY - y) <= 0.5 / max(1, view.traitCollection.displayScale) + 0.001 { y = placedY }
        // The keyboard's own animation (it was let go after an interactive dismissal, or it shows):
        // the finger may still be down for this pass, but it no longer moves the stack, so the
        // content rides the stack (a drag's own frames come with no animation).
        let keyboardAnimates = scrollView.isTracking && UIView.inheritedAnimationDuration > 0 && bottomDelta != 0
        if scrollView.isTracking, !keyboardAnimates {
            // The finger owns the offset.
        } else if !positionedInitially, contentHeight > 0 || surfaceIsEmpty {
            positionedInitially = true
            landAtOnceForAWhile()
            stopChase()
            y = bottomOffset.y
        } else if positionedInitially, surface.following {
            // Inside the keyboard's animation the newest turn rides the stack frame by frame and the
            // top of the transcript is covered; room the follow holds and a running chase ride too.
            // A sent message resting at the top of the view, room under its turn, does not ride the
            // stack: the keyboard going down after the send moves the composer, not the message.
            if !sendPins { y += bottomDelta }
            y = follow(from: y)
        } else if positionedInitially {
            // A reader scrolled up keeps what sits right above the stack right above it
            // (`ChatBottomPin`; I36, Aziz 2026-12-03: "no matter where the viewport is, the bottom
            // of the live viewport must stay pinned to the composer bar and keyboard"): the stack
            // rising, by the keyboard or by its own growth, covers the top instead. Each frame of
            // the stack's growth reaches here (`stackHeightFrame`), so the content moves with it.
            // This reverses cmux#42737's "a new composer line moves nothing": that kept the
            // reader's rows still while the taller composer covered the ones above it.
            // A rubber band past either end, with the stack still: the bounce owns the offset.
            // Clamped into range here, on every layout pass a streamed token brings, the pull past
            // the top snapped back with no bounce (Aziz, 2026-12-04).
            let bouncing = bottomDelta == 0 && (scrollView.isDecelerating || scrollView.isDragging)
                && (y < -top - 0.5 || y > max(-top, bottomOffset.y) + 0.5)
            if !bouncing {
                y = ChatBottomPin.offset(y, insetDelta: bottomDelta, minOffset: -top,
                                         maxOffset: max(bottomOffset.y, rangeHeight + pinnedBottom - view.bounds.height))
            }
        }
        place(y, headerBottom: headerBottom, overFinger: keyboardAnimates)
        lastOffsetY = scrollView.contentOffset.y
        updateJump()
        // Room held from any pass goes once the content is still (`transcriptLaidOut` restarts the wait).
        if heldRoomRelease == nil, holdsRoom { holdRoomUntilStill() }
    }

    /// A following chat's offset after a layout pass (`ChatFollowChase`, I57/I58): rows that came in
    /// under the stack start (or keep) the chase that rises to them; room that rows gave back is held
    /// until the content is still. Jump to bottom's chase keeps going whatever the content did.
    private func follow(from y: CGFloat) -> CGFloat {
        if let held = heldSendOffset() { return held }
        let target = bottomOffset.y
        // While the chat opens, its rows are measured into place: it is drawn where it rests (I36), not
        // risen to. So too with Reduce Motion, and for a page not on screen (another tab).
        let landsAtOnce = reducesMotion() || view.window == nil || (CACurrentMediaTime() < landsAtOnceUntil && !risesInOpen)
            // Mounted beside the tab on screen, or just back from there with two seconds of the
            // stream to take in: nobody watched those rows come.
            || surface.pageOffScreen || CACurrentMediaTime() - surface.pageShownAt < 0.25
        if landsAtOnce, chase?.mode != .jump {
            #if DEBUG
            // A landing of more than a snap, and which rule asked for it (`ChatShiftRecorder`'s cause).
            if target - y > 40 {
                ChatShiftRecorder.cause(String(format: "land %.0f win=%.2f off=%d shown=%.2f rm=%d", Double(target - y), landsAtOnceUntil - CACurrentMediaTime(),
                                               surface.pageOffScreen ? 1 : 0, min(9, CACurrentMediaTime() - surface.pageShownAt), reducesMotion() ? 1 : 0))
            }
            #endif
            stopChase()
            sendScrollFrom = nil
            return target
        }
        switch ChatFollowStep(y: y, target: target) {
        case .rests:
            return y
        case .rises where sendScrollFrom != nil, .holds where sendScrollFrom != nil:
            // The sent message's row is laid out: the transcript goes to where it rests on the
            // send's own spring, from wherever it is, begun when the message was sent.
            if let from = sendScrollFrom {
                sendScrollFrom = nil
                startChase(.send)
                chaseLate = max(0, CACurrentMediaTime() - from)
            }
            return y
        case .rises where chase?.mode == .send, .holds where chase?.mode == .send:
            return y
        case .rises:
            if chase == nil {
                startChase(.rise)
            } else if chase?.mode == .settle {
                chase?.switchMode(to: .rise)
            }
            return y
        case .holds(let room):
            // More room than a share of the screen is not a row drawing shorter but rows above
            // measured again (a reload): held, it would show that much blank under the last row.
            // Landing at once there moves nothing the reader sees.
            if room > view.bounds.height * ChatFollowChase.maxHoldShare, chase?.mode != .jump {
                stopChase()
                return target
            }
            if chase?.mode == .rise { stopChase() }
            return y
        }
    }

    /// Draws the transcript at offset `y`: the pinned insets, with room enough that UIKit keeps `y`
    /// (`slack`), then the offset.
    /// - Parameter overFinger: the offset is written even under a finger (the keyboard's own
    ///   animation moves the stack: `updateInsets`).
    private func place(_ y: CGFloat, headerBottom: CGFloat? = nil, overFinger: Bool = false) {
        let following = surface.following && positionedInitially && !scrollView.isTracking && !scrollView.isDecelerating
        let height = min(contentHeight, scrollView.contentSize.height)
        let topRoom = max(0, -pinnedTop - y)
        let bottomRoom = max(0, y + view.bounds.height - height - pinnedBottom)
        // Following, the room is whatever the offset needs; otherwise it only shrinks.
        slack.top = following ? topRoom : min(slack.top, topRoom)
        slack.bottom = following ? bottomRoom : min(slack.bottom, bottomRoom)
        let insets = UIEdgeInsets(top: pinnedTop + slack.top, left: 0, bottom: pinnedBottom + slack.bottom, right: 0)
        // Our own writes are not the reader's scroll (`scrollViewDidScroll` leaves following alone).
        placing = true
        // The list reads ahead from where this placement ends, not from offsets UIKit passes on the way.
        let outerPlacement = !list.placingOffset
        list.placingOffset = true
        defer {
            placing = false
            if outerPlacement { list.offsetPlaced() }
        }
        let writesOffset = (!scrollView.isTracking || overFinger) && abs(scrollView.contentOffset.y - y) > 0.001
        // An inset that shrinks the range (the keyboard going down) would first clamp the offset
        // where it is to the new end (UIKit's `_adjustContentOffsetIfNecessary`): the offset goes
        // there first while the old range still holds it, so it never passes through that end.
        if writesOffset, Self.holds(y, insets: scrollView.contentInset, in: scrollView) { scrollView.contentOffset.y = y }
        if scrollView.contentInset != insets { scrollView.contentInset = insets }
        if let headerBottom { runIndicator(headerBottom: headerBottom) }
        if writesOffset, abs(scrollView.contentOffset.y - y) > 0.001 { scrollView.contentOffset.y = y }
        placedY = writesOffset || abs(scrollView.contentOffset.y - y) <= 0.5 ? y : nil
    }

    /// Whether `y` is in the scroll range `insets` give `scrollView` (no clamp would move it).
    private static func holds(_ y: CGFloat, insets: UIEdgeInsets, in scrollView: UIScrollView) -> Bool {
        let top = -insets.top
        let bottom = max(top, scrollView.contentSize.height + insets.bottom - scrollView.bounds.height)
        return y >= top - 0.5 && y <= bottom + 0.5
    }

    /// The content is about to take `height` (the list's layout pass): a following chat keeps its
    /// offset in range, so UIKit does not pull it down to the shorter content in one frame (nor glide
    /// it there under the pin: I36's sawtooth). `follow` then holds that room or rises.
    private func transcriptWillResize(to height: CGFloat) {
        guard positionedInitially, surface.following, !foldHolding, !scrollView.isTracking, !scrollView.isDecelerating else { return }
        let needed = scrollView.contentOffset.y + view.bounds.height - height
        if scrollView.contentInset.bottom < needed {
            slack.bottom = max(slack.bottom, needed - pinnedBottom)
            scrollView.contentInset.bottom = needed
        }
    }

    // MARK: Follow motion

    private func landAtOnceForAWhile() {
        landsAtOnceUntil = CACurrentMediaTime() + ChatFollowChase.openSeconds
        risesInOpen = false
    }

    private func startChase(_ mode: ChatFollowChase.Mode) {
        heldRoomRelease?.cancel()
        heldRoomRelease = nil
        chase = ChatFollowChase(mode: mode)
        chaseTime = nil
        #if DEBUG
        noteMotion("chase", detail: "start \(mode)")
        #endif
        guard chaseLink == nil else { return }
        let link = CADisplayLink(target: ChaseLinkTarget(self), selector: #selector(ChaseLinkTarget.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        chaseLink = link
    }

    private func stopChase() {
        chaseLink?.invalidate()
        chaseLink = nil
        chaseTime = nil
        chaseLate = 0
        #if DEBUG
        if let chase { noteMotion("chase", detail: "stop \(chase.mode)") }
        #endif
        // The rise to a turn that began as the chat opened is over (`risesInOpen`): what is left of
        // the open window lands at once again.
        if chase != nil { risesInOpen = false }
        chase = nil
    }

    /// Each display frame while a chase runs: the drawn offset moves on toward the newest row's offset
    /// as it is now (content that came in meanwhile moved it).
    fileprivate func chaseFrame(_ link: CADisplayLink) {
        guard var chase, isViewLoaded, view.window != nil, positionedInitially, surface.following, !foldHolding,
              !scrollView.isTracking, !scrollView.isDecelerating else {
            stopChase()
            return
        }
        let dt = chaseTime.map { link.targetTimestamp - $0 } ?? (link.targetTimestamp - link.timestamp)
        chaseTime = link.targetTimestamp
        let target = bottomOffset.y
        let maxLag = chase.mode == .jump || chase.mode == .send ? CGFloat.infinity : view.bounds.height * ChatFollowChase.maxLagShare
        let from = scrollView.contentOffset.y
        let late = chaseLate
        chaseLate = 0
        let y = chase.step(from: from, toward: target, dt: dt, maxLag: maxLag, late: late)
        chaseStepped?(min(max(dt, 0), ChatFollowChase.maxFrameSeconds), y - from)
        self.chase = chase
        chaseDrawnAt = CACurrentMediaTime()
        lastChaseMotion = chase.mode == .jump || chase.mode == .send ? .jump : .follow
        UIView.performWithoutAnimation { place(y) }
        lastOffsetY = scrollView.contentOffset.y
        updateJump()
        switch ChatFollowStep(y: y, target: target) {
        case .rests where chase.isAtRest(y, target: target):
            stopChase()
        case .holds(let room) where chase.mode == .rise && room > view.bounds.height * ChatFollowChase.maxHoldShare:
            stopChase()
            UIView.performWithoutAnimation { place(target) }
            lastOffsetY = scrollView.contentOffset.y
            updateJump()
        case .holds where chase.mode == .rise:
            // Rows drew shorter under the rise: their room is held.
            stopChase()
            holdRoomUntilStill()
        default:
            break
        }
    }

    // MARK: A sent message (`ChatSendMotion`)

    private struct SendFlight {
        var sent: ChatSentPrompt
        /// The flying copy, in the window; nil: the message is drawn where it rests (Reduce Motion,
        /// attachments, a message too long to fly), fading in.
        var copy: ChatSendFlightView?
        /// The text's top leading corner in the field, window coordinates.
        var start: CGPoint = .zero
        /// Where the copy flies to: the text's top leading corner at rest, window coordinates.
        var rest: CGPoint = .zero
        /// The real row was hidden for the copy at least once (it is shown again when the copy lands).
        var hidRow = false
    }

    /// A sent message resting at the top of the view (room under its turn), or on its way there:
    /// the transcript does not ride the stack then.
    private var sendPins: Bool {
        sendTarget != nil || sendScrollFrom != nil || chase?.mode == .send || list.layout.sendRoom > 0.5
    }

    func promptSent(_ sent: ChatSentPrompt) -> Bool {
        guard isViewLoaded, let window = view.window else { return false }
        endSendFlight()
        guard sent.opensTurn else {
            // A steer or a queued message is drawn where it goes at once; a reader scrolled up is
            // brought to it as before.
            if !surface.following { scrollTranscript(toTop: false, animated: true) }
            return true
        }
        if !surface.following {
            // Newer turns wait on disk below the list's end: Jump to bottom brings them first.
            if list.endsBeforeNewest {
                scrollTranscript(toTop: false, animated: true)
                return true
            }
            scrollView.haltScrollMomentum()
            endFoldHold(force: true)
            topIntent = false
            surface.following = true
        }
        #if DEBUG
        if ChatMotionLog.isOn {
            let rows = list.visibleRowIDs
            sendTraced = ((sendTraced?.serial ?? 0) + 1, sent.at, !rows.isEmpty, rows.last, sent.promptID)
        }
        #endif
        let moves = !reducesMotion()
        sendScrollFrom = moves ? sent.at : nil
        var flight = SendFlight(sent: sent)
        if moves, !sent.hasAttachments, let origin = sent.textOrigin,
           let copy = ChatSendFlightView(text: sent.text, columnWidth: max(0, list.layout.columnWidth - 40), compatibleWith: traitCollection) {
            window.addSubview(copy)
            list.hidesSentRow = true
            flight.copy = copy
            flight.start = origin
            let scale = max(1, window.screen.scale)
            flight.rest = sendRest(for: copy)
            copy.fly(from: origin, to: flight.rest, sentAt: sent.at, scale: scale)
            // The scroll starts in the tap's frame too, on the flight's clock.
            if let target = predictedSendOffset() {
                sendScrollFrom = nil
                startSendScroll(to: target, sentAt: sent.at)
            }
        }
        sendFlight = flight
        let link = CADisplayLink(target: ChaseLinkTarget(self), selector: #selector(ChaseLinkTarget.sendTick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        sendLink = link
        sendFrame(at: CACurrentMediaTime())
        #if DEBUG
        noteMotion("send", detail: String(format: "copy=%d start=%.1f,%.1f", flight.copy == nil ? 0 : 1, flight.start.x, flight.start.y))
        #endif
        return true
    }

    /// A message just sent: the transcript is already where the message rests (`startSendScroll`).
    /// Its row comes a moment later (the store's change is a main-actor turn away), and the
    /// content's height a layout pass after the row: until the content reaches that offset, the
    /// offset holds. Leaving it for where the shorter content ends drew the transcript jumping
    /// back and rising a second time. Nil: nothing is held, the follow decides.
    private func heldSendOffset() -> CGFloat? {
        guard let pinned = sendTarget else { return nil }
        let target = bottomOffset.y
        let age = CACurrentMediaTime() - sendTargetAt
        if list.sentRowID != nil, target >= pinned - 0.5 || age > 1 {
            sendTarget = nil
            stopChase()
            #if DEBUG
            noteMotion("sendscroll", detail: String(format: "row predicted=%.2f rests=%.2f", pinned, target))
            #endif
            // The content is as tall as predicted: nothing moves. Taller or shorter (a message
            // whose row measured otherwise): the follow goes there.
            return abs(target - pinned) <= 0.5 ? target : nil
        }
        if age < 2 { return pinned }
        sendTarget = nil
        endSendScroll()
        return nil
    }

    /// The offset the transcript rests at once the message being sent has its row: the row's top
    /// `ChatSendMotion.restGap` under the header, the layout's room under its turn
    /// (`ChatTranscriptLayout.sendRoom`). The row is not there yet; it starts where the rows end
    /// now plus the gap a turn's message keeps from the turn before it, which is the gap the
    /// rows' end keeps now (`ChatTranscriptBuilder.trailingGap`, `promptGap`). Nil in a chat with
    /// no rows (its first message rests where the chat starts: nothing scrolls) and when newer
    /// turns wait on disk.
    private func predictedSendOffset() -> CGFloat? {
        let layout = list.layout
        let height = layout.currentContentHeight
        guard height > 0, layout.sentViewport > 0, !list.endsBeforeNewest, positionedInitially else { return nil }
        let rowTop = height - layout.room.after - layout.sendRoom
        return rowTop + layout.sentViewport - ChatSendMotion.restGap + pinnedBottom - view.bounds.height
    }

    /// Puts the transcript at `target` now and draws it getting there from where it was on the
    /// send's spring (`ChatSendMotion.scrollResponse`, critically damped), timed from the tap.
    /// Core Animation runs it, as it runs the flight: the frames the main thread misses while the
    /// chat takes the new turn in are still drawn, and the scroll starts with the tap, not when
    /// the message's row has been laid out.
    private func startSendScroll(to target: CGFloat, sentAt: CFTimeInterval) {
        endSendScroll()
        let from = scrollView.contentOffset.y
        let distance = target - from
        sendTarget = target
        sendTargetAt = sentAt
        #if DEBUG
        noteMotion("sendscroll", detail: String(format: "start %.2f->%.2f", from, target))
        #endif
        guard abs(distance) > 0.5 else { return }
        if distance > 0 {
            // What leaves over the top: the list draws only what its new offset shows.
            let band = CGRect(x: 0, y: from, width: scrollView.bounds.width, height: min(distance, scrollView.bounds.height))
            if let snapshot = scrollView.resizableSnapshotView(from: band, afterScreenUpdates: false, withCapInsets: .zero) {
                snapshot.frame = band
                snapshot.isUserInteractionEnabled = false
                snapshot.isAccessibilityElement = false
                scrollView.insertSubview(snapshot, at: 0)
                sendScrollSnapshot = snapshot
            }
        }
        UIView.performWithoutAnimation { place(target) }
        lastOffsetY = scrollView.contentOffset.y
        let omega = 2 * Double.pi / ChatSendMotion.scrollResponse
        let spring = CASpringAnimation(keyPath: "bounds.origin.y")
        spring.mass = 1
        spring.stiffness = omega * omega
        spring.damping = 2 * omega
        spring.fromValue = -distance
        spring.toValue = 0
        spring.isAdditive = true
        spring.duration = spring.settlingDuration
        spring.beginTime = scrollView.layer.convertTime(sentAt, from: nil)
        scrollView.layer.add(spring, forKey: Self.sendScrollKey)
    }

    /// The offset as drawn (the send's scroll draws it short of the offset it is going to).
    private var drawnOffsetY: CGFloat {
        guard scrollView.layer.animation(forKey: Self.sendScrollKey) != nil else { return scrollView.contentOffset.y }
        return scrollView.layer.presentation()?.bounds.origin.y ?? scrollView.contentOffset.y
    }

    private func endSendScroll() {
        scrollView.layer.removeAnimation(forKey: Self.sendScrollKey)
        sendScrollSnapshot?.removeFromSuperview()
        sendScrollSnapshot = nil
    }

    /// Where the sent message's text rests, window coordinates: `ChatSendMotion.restGap` under the
    /// header, trailing side. That is where the layout's room puts a turn's opening message
    /// (`ChatTranscriptLayout.sendRoom`) once the transcript's scroll to it ended; the row's place
    /// at the tap is not it yet (the keyboard is still up, the scroll has not started).
    private func sendRest(for copy: ChatSendFlightView) -> CGPoint {
        let layout = list.layout
        let columnMaxX = layout.columnMinX + layout.columnWidth
        let x = columnMaxX - 20 - ChatSendFlightView.padding.width - copy.textSize.width
        let point = CGPoint(x: x, y: headerBottom + ChatSendMotion.restGap + ChatSendFlightView.padding.height)
        return scrollView.superview.map { $0.convert(CGPoint(x: point.x + scrollView.frame.minX, y: point.y + scrollView.frame.minY), to: nil) } ?? point
    }

    /// Where the sent message's row draws its text now, window coordinates; nil before the list has the row.
    private func sendRowText(for copy: ChatSendFlightView) -> CGPoint? {
        guard let row = list.sentRowID, let top = list.layout.top(of: row) else { return nil }
        let rest = sendRest(for: copy)
        let y = top - bottomOffset.y + ChatSendFlightView.padding.height
        let converted = scrollView.superview.map { $0.convert(CGPoint(x: 0, y: y + scrollView.frame.minY), to: nil).y } ?? y
        return CGPoint(x: rest.x, y: converted)
    }

    /// Each display frame while a sent message flies: its copy moves on, and the real row stays
    /// hidden under it until it lands.
    fileprivate func sendFrame(at now: CFTimeInterval) {
        guard var flight = sendFlight, isViewLoaded, view.window != nil else {
            endSendFlight()
            return
        }
        let time = now - flight.sent.at
        // Its row came with the transcript already where it rests (or never came): no scroll to start.
        if time > 0.25, sendScrollFrom != nil { sendScrollFrom = nil }
        let cell = list.sentRowID.flatMap { list.cell(for: $0) }
        if let copy = flight.copy {
            // The row is hidden while the copy stands in for it (and any cell hidden before that the
            // list handed to another row is shown again).
            for hidden in sendHidden.allObjects where hidden !== cell { hidden.contentView.alpha = 1 }
            sendHidden.removeAllObjects()
            if let cell {
                cell.contentView.alpha = 0
                sendHidden.add(cell)
                flight.hidRow = true
            }
            sendFlight = flight
            #if DEBUG
            // Each frame of the flight as drawn (ChatInstantSendUITests compares them with the
            // recording's), and how far the row's own place is from where the copy lands.
            if ChatMotionLog.isOn {
                let drawn = copy.drawn
                let row = sendRowText(for: copy) ?? flight.rest
                noteMotion("sendframe", detail: String(format: "ft=%.4f x=%.2f y=%.2f bubble=%.3f row=%d off=%.2f,%.2f scroll=%.2f",
                                                       // The presentation values are of now, not of the frame being prepared.
                                                       CACurrentMediaTime() - flight.sent.at,
                                                       drawn.text.x, drawn.text.y, drawn.bubble, cell == nil ? 0 : 1,
                                                       row.x - flight.rest.x, row.y - flight.rest.y, drawnOffsetY))
            }
            #endif
            // Landed: the flight's curves ended and the transcript is where the message rests (a
            // row that never came, a link that dropped it, ends it too).
            let scrolled = chase?.mode != .send && sendScrollFrom == nil && sendTarget == nil
                && abs(drawnOffsetY - scrollView.contentOffset.y) < 0.5
            if time >= ChatSendMotion.flightSeconds && (scrolled || time > 1.2) || time > 2 { endSendFlight() }
            return
        }
        // No flight (Reduce Motion, attachments, a long message): the row fades in where it rests.
        // Not with Reduce Motion: there the row is drawn whole in the frame the list has it. Its
        // turn's "Working" line comes in the same reload, and a row at opacity 0 beside it drew
        // "Working" before the person's own message (a phone with Reduce Motion on, 2026-12-12).
        if let cell, !flight.hidRow {
            flight.hidRow = true
            sendFlight = flight
            if reducesMotion() {
                endSendFlight(showing: false)
                return
            }
            cell.contentView.alpha = 0
            // motion: allow a 0.2 s fade of the sent message's row; it does not move.
            UIView.animate(withDuration: ChatSendMotion.reducedFade, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                cell.contentView.alpha = 1
            }
        }
        if flight.hidRow || time > 1 { endSendFlight(showing: false) }
    }

    /// The flight is over (or gives way to a newer send): the real row is drawn, the copy goes.
    private func endSendFlight(showing: Bool = true) {
        #if DEBUG
        if let flight = sendFlight {
            noteMotion("sendland", detail: String(format: "ft=%.4f copy=%d", CACurrentMediaTime() - flight.sent.at, flight.copy == nil ? 0 : 1))
        }
        #endif
        sendLink?.invalidate()
        sendLink = nil
        list.hidesSentRow = false
        if sendTarget == nil { endSendScroll() }
        if showing {
            for hidden in sendHidden.allObjects { hidden.contentView.alpha = 1 }
            if let row = list.sentRowID, let cell = list.cell(for: row) { cell.contentView.alpha = 1 }
        }
        sendHidden.removeAllObjects()
        sendFlight?.copy?.removeFromSuperview()
        sendFlight = nil
        // A scroll that never started (the row never came) is not started by a later change.
        if let from = sendScrollFrom, CACurrentMediaTime() - from > 1 { sendScrollFrom = nil }
    }

    #if DEBUG
    /// The send that started a turn last, as drawn now (`ChatSendTransitionMeter`): whether the
    /// person's message, the turn's "Working" line and anything of the older turns are on screen
    /// between the header and the composer, and where the newest row of before the send is drawn.
    func chatSendTransition(in window: UIWindow) -> ChatSendTransitionReading? {
        guard let traced = sendTraced, isViewLoaded, view.window === window else { return nil }
        let probe = MobileKeyboardProbe()
        let top = view.convert(CGPoint(x: 0, y: headerBottom), to: window).y
        let bottom = min(window.bounds.maxY, chatPinComposerTop(in: window) ?? window.bounds.maxY)
        func shown(_ view: UIView) -> Bool {
            let rect = probe.onScreen(view, in: window)
            return rect.maxY > top + 1 && rect.minY < bottom - 1 && ChatSendTransitionMark.drawnOpacity(of: view) > 0.05
        }
        // The sent message's turn by its prompt id, not by `list.sentRowID`: that is set a pass
        // after the rows are drawn, and the turn's id changes when the Mac's record replaces the
        // shown one.
        let sentTurn = list.turnID(ofPrompt: traced.promptID)
        let sentRow = sentTurn.map { "u-\($0)" }
        let flies = sendFlight?.copy != nil
        var message = flies
        var working = false
        var older = sendScrollSnapshot != nil
        for id in list.visibleRowIDs {
            guard let cell = list.cell(for: id), shown(cell.contentView) else { continue }
            if id == sentRow {
                // Without a flying copy the row itself is the message: a row still fading in is
                // not the person's message on screen yet.
                if flies || ChatSendTransitionMark.drawnOpacity(of: cell.contentView) >= 0.99 { message = true }
            } else if let sentTurn, list.row(id)?.turnID == sentTurn {
                if id.hasPrefix("w-") { working = true }
            } else {
                older = true
            }
        }
        var olderY: CGFloat?
        if let row = traced.olderRow, let rowTop = list.layout.top(of: row) {
            let drawnOffset = (scrollView.layer.presentation() ?? scrollView.layer).bounds.minY
            let y = probe.onScreen(scrollView, in: window).minY + rowTop - drawnOffset
            if y > top - 4, y < bottom { olderY = y }
        }
        return ChatSendTransitionReading(serial: traced.serial, sentAt: traced.at, hadTurns: traced.hadTurns,
                                         messageShown: message, workingShown: working, olderShown: older, olderRowY: olderY)
    }
    #endif

    /// Room the rows gave back stays until the content has been still for
    /// `ChatFollowChase.quietSeconds` (each change starts the wait again), then goes in one glide.
    private func holdRoomUntilStill() {
        heldRoomRelease?.cancel()
        heldRoomRelease = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(ChatFollowChase.quietSeconds))
            guard !Task.isCancelled, let self else { return }
            self.heldRoomRelease = nil
            self.giveHeldRoomBack()
        }
    }

    private func giveHeldRoomBack() {
        guard isViewLoaded, positionedInitially, surface.following, !foldHolding, chase == nil,
              case .holds = ChatFollowStep(y: scrollView.contentOffset.y, target: bottomOffset.y) else { return }
        if scrollView.isTracking || scrollView.isDecelerating {
            holdRoomUntilStill()
        } else if reducesMotion() {
            UIView.performWithoutAnimation { place(bottomOffset.y) }
            updateJump()
        } else {
            startChase(.settle)
        }
    }

    /// Whether the follow holds room under the last row now.
    private var holdsRoom: Bool {
        guard positionedInitially, surface.following, chase == nil else { return false }
        if case .holds = ChatFollowStep(y: scrollView.contentOffset.y, target: bottomOffset.y) { return true }
        return false
    }

    /// No turns yet (the empty state shows).
    var isEmpty = false {
        didSet {
            guard oldValue != isEmpty, isViewLoaded else { return }
            view.setNeedsLayout()
            if isEmpty { updateJump() }
        }
    }
    private var surfaceIsEmpty: Bool { isEmpty }

    /// After each layout pass of the transcript: rows it measured may have changed the
    /// content height, so the content is placed against the stack again in the same pass
    /// (a following reader stays on the newest row while it streams).
    private func transcriptLaidOut() {
        guard takeContentHeight() else { return }
        // While a disclosure is held, the offset may glide into range on the disclosure's
        // spring (`holdFoldLine`), so that pass is not inside performWithoutAnimation.
        if foldHolding { updateInsets() } else { UIView.performWithoutAnimation { updateInsets() } }
        // Rows that drew shorter leave their room until the content is still (each change waits again).
        if holdsRoom { holdRoomUntilStill() }
    }

    /// The list's content height becomes this controller's. False: it is the same.
    ///
    /// Before each placement that is not the list's own layout pass too (`stackHeightFrame`, with
    /// `ChatStackStill`): the list's reload changes its content and moves the offset at once, and
    /// this controller hears of the height in the layout pass after. A frame of the composer's
    /// spring in between placed a following chat against the height before the reload (a slot,
    /// 2026-12-12: 4,064 for 6,511 pt, so the offset went from 5,735.7 to 3,286.3 in one frame and
    /// the follow then rose 2,449 pt back over 12 frames).
    private func takeContentHeight() -> Bool {
        let height = list.layout.contentHeight
        guard abs(height - contentHeight) > 0.25 else { return false }
        #if DEBUG
        noteMotion("content", detail: String(format: "%.1f->%.1f", contentHeight, height))
        #endif
        // The chat's rows arrive (it opened on its empty or loading state): they are measured into
        // place over the next passes, drawn where they rest rather than risen to (I57: the cold open's
        // second measure, 394 pt 0.3 s after the rows came, rose on the follow in 138 pt frames
        // because the window had started when the empty chat was placed, 0.45 s before).
        if contentHeight < 1, height >= 1 {
            landAtOnceForAWhile()
            #if DEBUG
            holdOpeningRows()
            noteOpeningRows()
            #endif
        }
        contentHeight = height
        followTopIntent()
        return true
    }

    #if DEBUG
    // MARK: Opening rows

    /// `chat.openLand` at `together`: the rows a chat opens on wait, undrawn, for the composer.
    ///
    /// The transcript places its first rows on the stack's height as it knows it: 96 pt until the
    /// stack says its own (`stackHeightFrame`), or the empty chat's composer when the history
    /// comes as a replayed batch and the composer then takes its collapsed place without motion
    /// (`ChatComposer`, `placeBottomStackInstantly`). Either height reaches the transcript a frame
    /// or more after the rows were drawn, and a following chat rides the stack: every row moves by
    /// the difference in one frame (46 to 47 pt down in every bench run). Held, the rows are first
    /// drawn in the frame the stack's height lands, or after ``openHoldSeconds`` when none comes.
    /// Held only when a height is on its way: the stack has not said one, says another than the
    /// transcript uses, or the chat was placed empty and its history came by replay (the empty
    /// chat's composer collapses then). A chat that opens with its rows and its composer in place
    /// is not held.
    private func holdOpeningRows() {
        guard ChatListEngine.landsOpenTogether, openHold == nil, view.window != nil, !surface.composerFocused,
              placement == .external || dockHost != nil else { return }
        let unsaid = surface.drawnStackHeight == nil
        let behind = surface.stackHeight.map { abs($0 - stackHeight) > 0.5 } ?? false
        let collapses = positionedInitially && list.store.lastChangeWasReplay
        guard unsaid || behind || collapses else { return }
        scrollView.alpha = 0
        openHoldBegan = CACurrentMediaTime()
        ChatShiftRecorder.cause("openhold" + (unsaid ? " unsaid" : behind ? " behind" : " collapses"))
        openHold = FrameClock.shared.subscribe { [weak self] _ in
            guard let self, CACurrentMediaTime() >= self.openHoldBegan + Self.openHoldSeconds else { return }
            self.showOpeningRows("time")
        }
    }

    private func showOpeningRows(_ why: String) {
        guard let token = openHold else { return }
        FrameClock.shared.unsubscribe(token)
        openHold = nil
        scrollView.alpha = 1
        ChatShiftRecorder.cause("openshow " + why)
        // How the hold ended and how long the rows waited.
        ChatPerfSignal.event("chat.openHold", String(format: "%@ %dms", why, Int(((CACurrentMediaTime() - openHoldBegan) * 1000).rounded())))
    }

    /// The chat's first rows are in: the stack's height they are placed on, and a second of frames to see what
    /// the stack and the rows do next. Only while the shift recorder is wanted.
    private func noteOpeningRows() {
        guard openTrace.rowsAt == nil, !openTrace.sent, ChatShiftRecorder.isWanted else { return }
        openTrace.rowsAt = CACurrentMediaTime()
        openTrace.stackAtRows = stackHeight
        openTrace.placedEmpty = positionedInitially
        openTrace.token = FrameClock.shared.subscribe { [weak self] _ in self?.openTraceFrame() }
        scrollView.openLaidOut = { [weak self] in self?.openTracePass() }
    }

    /// A layout pass of the transcript ended: where the newest row's bottom is against the stack's top as the
    /// stack last said it. The content gap when the rows rest on the stack; more is a gap over it, less is rows
    /// under it. Read here, not at the display's tick: between a reload and its layout pass the offset is new and
    /// the content is not.
    private func openTracePass() {
        guard openTrace.rowsAt != nil, !openTrace.sent, let top = surface.bottomStackTop, view.window != nil else { return }
        let stackTop = view.convert(CGPoint(x: 0, y: top), from: nil).y
        let rowsBottom = scrollView.frame.minY + scrollView.contentSize.height - scrollView.contentOffset.y
        openTrace.pendingGap = stackTop - rowsBottom
    }

    /// The display's tick: what the passes since the last one left is the frame it takes.
    private func openTraceFrame() {
        guard let rows = openTrace.rowsAt else { return }
        if scrollView.alpha <= 0.01 {
            openTrace.hidden += 1
        } else if let gap = openTrace.pendingGap {
            if openTrace.firstGap == nil { openTrace.firstGap = gap }
            openTrace.gapMin = min(openTrace.gapMin, gap)
            openTrace.gapMax = max(openTrace.gapMax, gap)
        }
        openTrace.pendingGap = nil
        if CACurrentMediaTime() >= rows + 1 { sendOpenTrace() }
    }

    /// `chat.openTrace`: `rows=` late (the chat was placed empty first), first or none; `on=` the stack's height
    /// the rows were placed on; `now=` its height a second later; `run=` a turn is running; `gap0=` the gap from the
    /// newest row to the stack in the first frame the rows were drawn, `gap=` its range over the second, `hid=`
    /// frames the rows were held undrawn; `before=` and `after=` the stack's height changes before and after the
    /// rows, each with its time from the rows (from the page's start when none came). A change after the rows
    /// moves every row of a following chat in one frame.
    private func sendOpenTrace() {
        guard !openTrace.sent else { return }
        openTrace.sent = true
        if let token = openTrace.token { FrameClock.shared.unsubscribe(token) }
        openTrace.token = nil
        scrollView.openLaidOut = nil
        let zero = openTrace.rowsAt ?? openTrace.began
        var before: [String] = [], after: [String] = []
        for change in openTrace.stack {
            let text = String(format: "%.0f>%.0f@%+dms", Double(change.from), Double(change.to), Int(((change.at - zero) * 1000).rounded()))
            if let rows = openTrace.rowsAt, change.at > rows { after.append(text) } else { before.append(text) }
        }
        let kind = openTrace.rowsAt == nil ? "none" : openTrace.placedEmpty ? "late" : "first"
        var text = String(format: "rows=%@ on=%.0f now=%.0f run=%d", kind, Double(openTrace.stackAtRows), Double(stackHeight), list.store.isRunning ? 1 : 0)
        if let first = openTrace.firstGap {
            text += String(format: " gap0=%.0f gap=%.0f..%.0f", Double(first), Double(openTrace.gapMin), Double(openTrace.gapMax))
        }
        text += " hid=\(openTrace.hidden) before=" + (before.isEmpty ? "-" : before.suffix(3).joined(separator: ","))
        text += " after=" + (after.isEmpty ? "-" : after.prefix(4).joined(separator: ","))
        ChatPerfSignal.event("chat.openTrace", text)
    }
    #endif

    // MARK: Disclosures

    /// A disclosure in the transcript was tapped (a tool group, a tool call, a thought): its line
    /// stays where it is drawn while the body opens or closes under it, as in ChatGPT. Opening
    /// pushes what is below down, so a reader on the newest row stops following it (the jump
    /// button shows); closing at the end lets the rows above come down with the same spring.
    func holdForDisclosure() {
        guard isViewLoaded, positionedInitially, !scrollView.isTracking else { return }
        foldHolding = true
        surface.following = false
        stopChase()
        foldHoldCap?.cancel()
        // A bounded safety cap only; the animation's completion ends the hold.
        foldHoldCap = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.foldHoldCapSeconds))
            guard !Task.isCancelled else { return }
            self?.endFoldHold()
        }
    }

    /// `force`: the reader's own scroll (a drag, Jump to latest, Find) or a new session: their
    /// intent, so the hold lets go at once instead of waiting for the list to show the change.
    func endFoldHold(force: Bool = false) {
        guard foldHolding else { return }
        // The change shows before the line lets go: a native line's tap animates nothing in SwiftUI,
        // so its animation can complete before the list's observation has reloaded the row, and a
        // following chat would then re-pin to its newest row when the row grows. The reload runs on
        // the next turn of the main queue (after that observation's), never inside a layout pass.
        if !force, list.disclosuresPending {
            Task { @MainActor [weak self] in
                self?.list.reloadIfDisclosuresChanged()
                self?.endFoldHold()
            }
            return
        }
        foldHolding = false
        foldHoldCap?.cancel()
        foldHoldCap = nil
        view.setNeedsLayout()
        UIView.performWithoutAnimation { view.layoutIfNeeded() }
        guard !scrollView.isTracking, !scrollView.isDecelerating, surface.find?.currentMatch == nil else { return }
        // Resting on the newest row follows it again. Otherwise the view stays where the reader
        // put it: an open pushed the newest row down, or one streamed in meanwhile, and the jump
        // button shows (as the Mac transcript does, foldAnchor.ts). Snapping back here would
        // move the line the reader just opened.
        if abs(distanceFromBottom) < 2 {
            surface.following = true
        }
    }

    /// The hold's layout pass: no following and no snap. A keyboard that moves meanwhile (a tap
    /// that dismisses it) keeps the line too; the offset only stays in range. Only when the change leaves the view
    /// past what the content now allows (a body closing at the end, a short chat that sits on the
    /// stack) does the offset glide into range, on the disclosure's spring.
    private func holdFoldLine(top: CGFloat, bottom: CGFloat, headerBottom: CGFloat) {
        let lowest = -top
        let highest = max(lowest, rangeHeight + bottom - view.bounds.height)
        let y = scrollView.contentOffset.y
        let target = min(max(lowest, y), highest)
        if abs(target - y) > 0.5 {
            // The model offset is the target at once, so the insets below never clamp it.
            if UIAccessibility.isReduceMotionEnabled {
                scrollView.contentOffset.y = target
            } else {
                UIView.animate(springDuration: 0.35, bounce: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                    self.scrollView.contentOffset.y = target
                }
            }
        }
        let insets = UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
        pinnedTop = top
        pinnedBottom = bottom
        slack = .zero
        if scrollView.contentInset != insets { scrollView.contentInset = insets }
        runIndicator(headerBottom: headerBottom)
        lastOffsetY = scrollView.contentOffset.y
        updateJump()
    }

    /// The scroll indicator runs from the header's bottom edge to the stack's top edge
    /// (`ScrollIndicatorEdges`, T28): the content's `contentGap` above the stack and its slack are
    /// the content's own. Set in the pass that sets the insets, so the thumb rides the keyboard and
    /// the composer's growth in the same animation as the content.
    private func runIndicator(headerBottom: CGFloat) {
        scrollView.runVerticalIndicator(chromeBottom: indicatorTop(headerBottom: headerBottom),
                                        composerTop: view.bounds.maxY - max(0, pinnedBottom - Self.contentGap),
                                        sides: (bandInsetLeft, bandInsetRight))
    }

    /// Where the indicator starts: the tab chrome's bottom edge when the host names it (its
    /// `topInset` adds the content's spacing under it), else the header's.
    private func indicatorTop(headerBottom: CGFloat) -> CGFloat {
        chromeBottom.map { min(headerBottom, max(0, $0)) } ?? headerBottom
    }

    /// The stack's height as drawn this frame, from the stack itself
    /// (`AgentChatBottomStack` reports it through an animatable modifier on
    /// the composer's spring, once per rendered frame). The transcript's
    /// inset and offset are set in the same SwiftUI update that draws the
    /// stack at that height, so the two land in the same frame; UIKit
    /// timing never has to match SwiftUI's.
    private func stackHeightFrame(_ height: CGFloat) {
        #if DEBUG
        stackReports += 1
        // The stack has said its height, the one the transcript uses or another: the opening rows show.
        defer { showOpeningRows("stack") }
        #endif
        guard abs(stackHeight - height) > 0.01 else { return }
        #if DEBUG
        ChatShiftRecorder.cause(String(format: "stack#%d %.0f->%.0f said%.0f", stackReports, stackHeight, height, surface.stackHeight ?? -1))
        if !openTrace.sent, openTrace.stack.count < 12 { openTrace.stack.append((CACurrentMediaTime(), stackHeight, height)) }
        #endif
        stackHeight = height
        dockContainer?.interactiveHeight = height
        dockHeightConstraint?.constant = height
        view.setNeedsLayout()
        UIView.performWithoutAnimation {
            if ChatStackStill.isOn, !foldHolding { _ = takeContentHeight() }
            updateInsets()
            // The jump button sits on the stack's top edge. Its constraint moves it in the next
            // layout pass, a frame or more after the stack drew at this height (it trailed the
            // composer as it grew and shrank): it is put where that pass will put it, now.
            if let jump = jumpHost?.view {
                let y = dockGuide.layoutFrame.maxY - height - Self.jumpGap - Self.jumpHostSize / 2
                if abs(jump.center.y - y) > 0.01 { jump.center.y = y }
            }
        }
        // The stack's own spring landed: its bottom is where it rests now (if nothing else moves it).
        if placement == .external, let target = surface.stackHeight, abs(target - height) < 0.5 { externalMetricsChanged() }
    }

    /// The external stack is at its resting place: the keyboard is down and not moving, the composer
    /// has no focus and the stack's own height animation has landed. Anywhere else TabsKit draws it
    /// somewhere on its way (riding the keyboard, collapsing or expanding the composer), and a bottom
    /// read there is not a resting place: read with the keyboard still up after a send (the send takes
    /// the focus first), the rest was 460 for 850 and the content jumped 48 pt in one frame; read as the
    /// composer expanded before the keyboard showed, it was 850 for 802, the same jump the other way
    /// (I36, agent tab, 16e and 17 Pro).
    private var externalStackRests: Bool {
        guard !surface.composerFocused, !keyboardUp, CACurrentMediaTime() >= keyboardSettlesAt else { return false }
        if !Self.layoutGuideStalls, view.keyboardLayoutGuide.layoutFrame.minY < view.bounds.maxY - 1 { return false }
        if let drawn = surface.drawnStackHeight, let height = surface.stackHeight, abs(drawn - height) >= 0.5 { return false }
        return true
    }

    /// In a window and drawn at the size it is laid out at: no zoom or card scale on it or an
    /// ancestor, so a window point converts into it as it will once the page rests.
    private var isDrawnAtOwnSize: Bool {
        guard let window = view.window, view.bounds.width > 0, view.bounds.height > 0 else { return false }
        let drawn = view.convert(view.bounds, to: window)
        return abs(drawn.width - view.bounds.width) < 0.5 && abs(drawn.height - view.bounds.height) < 0.5
    }

    /// The external stack's height and resting bottom from the surface.
    private func externalMetricsChanged() {
        guard placement == .external, isViewLoaded else { return }
        // The stack's bottom is reported in screen space; with the keyboard
        // down it is the resting place (TabsKit puts it above its toolbar).
        // Measured only while the page is drawn at its own size. In the tab grid and during the
        // zoom that opens a card, TabsKit draws the page scaled down, and the stack's bottom (a
        // window point from when the page was last shown) converted into the scaled page lands
        // far below it: 1,485 for 776 on an iPhone 17 Pro, which dropped the newest turn 146 pt
        // under the card's place until the zoom landed and the page measured again (cmux#45442).
        if let maxY = surface.stackMaxY, isDrawnAtOwnSize, externalStackRests {
            let rest = view.convert(CGPoint(x: 0, y: maxY), from: nil).y
            if externalRest != rest {
                #if DEBUG
                noteMotion("rest", detail: String(format: "%.1f->%.1f", externalRest ?? -1, rest))
                #endif
                externalRest = rest
                externalRestBottom?.constant = rest
                externalRestBottomMax?.constant = rest
                view.setNeedsLayout()
            }
            // The resting stack the tab's grid card is drawn with, and any tab not measured yet.
            if let height = surface.stackHeight, height > 0, view.bounds.height > 0 {
                let resting = ChatRestingStack(height: height, bottomGap: view.bounds.height - rest)
                if surface.restingStack != resting { surface.restingStack = resting }
                AgentChatSurface.lastRestingStack = resting
            }
        } else if externalRest == nil {
            // Not measured yet (the page is built under the zoom that opens it, before TabsKit
            // shows its composer): placed as its card was (`AgentChatSurface.placementStack`),
            // so the card opens into the page without a jump.
            let stack = surface.placementStack
            let rest = view.bounds.height - stack.bottomGap
            if externalRestBottom?.constant != rest {
                externalRestBottom?.constant = rest
                externalRestBottomMax?.constant = rest
                view.setNeedsLayout()
            }
            if surface.drawnStackHeight == nil, abs(stackHeight - stack.height) > 0.01 {
                stackHeight = stack.height
                dockHeightConstraint?.constant = stack.height
            }
        } else if let maxY = surface.stackMaxY, let externalRest {
            #if DEBUG
            let rest = view.convert(CGPoint(x: 0, y: maxY), from: nil).y
            if abs(rest - externalRest) > 0.5 {
                noteMotion("rest-skip", detail: String(format: "%.1f kept %.1f focus=%d kbup=%d moving=%d guide=%.1f drawn=%.1f h=%.1f own=%d",
                                                       rest, externalRest, surface.composerFocused ? 1 : 0, keyboardUp ? 1 : 0,
                                                       CACurrentMediaTime() < keyboardSettlesAt ? 1 : 0,
                                                       view.keyboardLayoutGuide.layoutFrame.minY, surface.drawnStackHeight ?? -1,
                                                       surface.stackHeight ?? -1, isDrawnAtOwnSize ? 1 : 0))
            }
            #else
            _ = (maxY, externalRest)
            #endif
        }
    }

    #if DEBUG
    private var lastLaidOutSize = CGSize.zero

    /// `ChatMotionLog`: what moved the transcript, with the animation it ran in (`inh`, the
    /// inherited duration; 0 outside one) and the state the next frame is drawn from.
    private func noteMotion(_ what: String, detail: @autoclosure () -> String) {
        // A jump, or a page of another size, is the reader's own doing: no shift (`ChatShiftRecorder`).
        ChatShiftRecorder.cause(what + " " + detail(), readerAsked: what == "jump" || what == "scroll" || what == "top" || what == "bounds")
        guard ChatMotionLog.isOn else { return }
        let detail = detail()
        let inherited: Double = UIView.inheritedAnimationDuration
        let animating: Int = UIView.areAnimationsEnabled ? 1 : 0
        let following: Int = surface.following ? 1 : 0
        let placed: Int = positionedInitially ? 1 : 0
        let state = String(format: "h=%.1f ch=%.1f moff=%.2f ib=%.1f", view.bounds.height, contentHeight,
                           scrollView.contentOffset.y, scrollView.contentInset.bottom)
        ChatMotionLog.note("agent \(what) \(detail) " + String(format: "inh=%.3f anim=%d follow=%d placed=%d ", inherited, animating, following, placed) + state)
    }
    #endif

    // MARK: Keyboard

    @objc private func keyboardWillChangeFrame(_ note: Notification) {
        // UIKit posts this inside the keyboard's animation. Ending an
        // interactive dismissal moves the guide but lays out later, outside
        // the animation; laying out now rides the keyboard's remaining curve
        // instead of jumping.
        let top = notifiedTop(note)
        notifiedKeyboardTop?.constant = top - view.bounds.maxY
        view.setNeedsLayout()
        let remaining = UIView.inheritedAnimationDuration
        let noted = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0
        keyboardMoved(up: top < view.bounds.maxY - 1, duration: max(remaining, noted))
        let layout = {
            self.view.layoutIfNeeded()
            // A docked keyboard the guide did not follow: switch to the
            // notified frame, in this same animation.
            if !Self.layoutGuideStalls, top < self.view.bounds.maxY - 40,
               self.view.keyboardLayoutGuide.layoutFrame.minY > top + 40 {
                Self.layoutGuideStalls = true
                self.keyboardPin?.isActive = false
                self.fallbackPin?.isActive = true
                self.view.setNeedsLayout()
                self.view.layoutIfNeeded()
            }
        }
        guard remaining > 0 else {
            layout()
            return
        }
        UIView.animate(withDuration: remaining, delay: 0, options: [.beginFromCurrentState]) { layout() }
    }

    /// A keyboard frame notification: whether it ends up, and how long it moves. The external
    /// stack's resting place is read again once the keyboard has landed (`externalStackRests`).
    private func keyboardMoved(up: Bool, duration: TimeInterval) {
        keyboardUp = up
        guard placement == .external else { return }
        keyboardSettlesAt = max(keyboardSettlesAt, CACurrentMediaTime() + duration + 0.05)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration + 0.06))
            self?.externalMetricsChanged()
        }
    }

    /// The keyboard's top in this view from a frame notification (the
    /// view's bottom when it hides or is not docked).
    private func notifiedTop(_ note: Notification) -> CGFloat {
        guard let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue,
              let window = view.window else { return view.bounds.maxY }
        let frame = view.convert(end, from: window.screen.coordinateSpace)
        guard frame.height > 0, frame.width >= view.bounds.width - 1, frame.maxY >= view.bounds.maxY - 1 else { return view.bounds.maxY }
        return min(view.bounds.maxY, frame.minY)
    }

    /// While the guide stalls and a drag dismisses the keyboard, the stack
    /// follows the keyboard as drawn, every display frame.
    private func followDraggedKeyboard(_ on: Bool) {
        guard Self.layoutGuideStalls, on != (dragLink != nil) else { return }
        if on {
            let link = CADisplayLink(target: DragLinkTarget(self), selector: #selector(DragLinkTarget.tick))
            link.add(to: .main, forMode: .common)
            dragLink = link
        } else {
            dragLink?.invalidate()
            dragLink = nil
        }
    }

    // MARK: Tab grid zoom

    /// The bottom inset to apply: the live one, or while the tab grid holds the page, the one
    /// `zoomHold` carries along with the zoom (`TranscriptZoomHold`).
    private func heldBottom(live: CGFloat) -> CGFloat {
        if placement == .external, surface.holdsTranscript, positionedInitially {
            zoomHold.hold(pinnedBottom)
        } else if zoomHold.held != nil {
            zoomHold.release()
        }
        followZoom(zoomHold.follows(live: live))
        return zoomHold.bottom(live: live)
    }

    private func followZoom(_ on: Bool) {
        guard on != (zoomLink != nil) else { return }
        if on {
            let link = CADisplayLink(target: ZoomLinkTarget(self), selector: #selector(ZoomLinkTarget.tick(_:)))
            link.add(to: .main, forMode: .common)
            zoomLink = link
        } else {
            zoomLink?.invalidate()
            zoomLink = nil
        }
    }

    /// Each display frame while the held inset still has somewhere to go: how small the zoom draws the page.
    fileprivate func zoomFrame() {
        guard surface.holdsTranscript, let window = view.window, view.bounds.width > 0 else {
            followZoom(false)
            view.setNeedsLayout()
            return
        }
        let drawn = view.convert(view.bounds, to: window).width / view.bounds.width
        guard zoomHold.zoomed(drawnScale: drawn, cardScale: surface.zoomCardScale) else { return }
        UIView.performWithoutAnimation { updateInsets() }
    }

    fileprivate func draggedKeyboardFrame() {
        guard scrollView.isTracking, let top = MobileKeyboardProbe().drawnTop(in: view.window) else { return }
        let local = view.convert(CGPoint(x: 0, y: top), from: nil).y
        let constant = min(local, view.bounds.maxY) - view.bounds.maxY
        guard let constraint = notifiedKeyboardTop, abs(constraint.constant - constant) > 0.01 else { return }
        constraint.constant = constant
        UIView.performWithoutAnimation { view.layoutIfNeeded() }
    }

    /// The tap on the transcript that ends editing (`transcriptTapped`).
    let transcriptTap = UITapGestureRecognizer()

    @objc private func transcriptTapped(_ tap: UITapGestureRecognizer) {
        guard tap.state == .ended else { return }
        endEditingFromTranscriptTap()
    }

    /// A tap on the transcript while the composer is focused: the composer lets go of focus
    /// and the keyboard goes down, as Safari's address bar does on a tap on the page. Only
    /// the composer's focus changes (its binding resigns the field), never a text field in
    /// a row (the question card's "Other..." answer). Nothing happens when the composer is
    /// not focused, so a tap while reading moves nothing.
    func endEditingFromTranscriptTap() {
        guard surface.composerFocused else { return }
        surface.composerFocused = false
    }

    @objc private func dockPanned(_ pan: UIPanGestureRecognizer) {
        guard pan.state == .changed else { return }
        let t = pan.translation(in: view)
        if t.y > 14, t.y > abs(t.x) * 1.5 {
            surface.composerFocused = false
            view.endEditing(true)
            pan.isEnabled = false
            pan.isEnabled = true
        }
    }

    // MARK: Scrolling

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        // A finger takes the transcript from where the send's scroll has drawn it.
        if sendTarget != nil || sendScrollSnapshot != nil || scrollView.layer.animation(forKey: Self.sendScrollKey) != nil {
            let drawn = drawnOffsetY
            sendTarget = nil
            endSendScroll()
            scrollView.contentOffset.y = drawn
        }
        // The person's own scroll ends a disclosure's hold and the follow's chase.
        endFoldHold(force: true)
        stopChase()
        topIntent = false
        topLanding = false
        endTopSwap()
        endTopWait()
        followDraggedKeyboard(true)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        followDraggedKeyboard(false)
        #if DEBUG
        if decelerate, Self.jumpsMidFling { jumpMidFling() }
        #endif
    }

    /// A tap on the status bar is Jump to top, not UIKit's own scroll to the top. UIKit's scroll is
    /// neither a drag nor a deceleration, so a chat on its newest row went on following: each layout
    /// pass (a streamed token, an older page landing) started the follow's chase back down while
    /// UIKit's scroll pulled up, and the page bounced between the two for seconds and ended where it
    /// began (Aziz on a phone, 2026-12-05; the scroll bench's `toptap` pass: 23 turns back in 7 s,
    /// never at the top). From the middle it ran through older pages as they went in above it. The
    /// jump stops the follow, shows the chat's first page when it is on this phone's disk, and
    /// otherwise lands once on the first row loaded (older pages then go in above it, held).
    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        guard positionedInitially, !isEmpty else { return true }
        #if DEBUG
        if Self.benchUIKitTop { return true }
        #endif
        scrollTranscript(toTop: true, animated: true)
        return false
    }

    #if DEBUG
    /// `CMUX_MOBILE_CHAT_BENCH_UIKIT_TOP=1`: the status bar's tap is UIKit's own scroll again, as
    /// before 2026-12-05 (the scroll bench's `toptap` pass, to show what it catches).
    static let benchUIKitTop = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_UIKIT_TOP"] == "1"
    /// `CMUX_MOBILE_CHAT_BENCH_STALE_BOTTOM=1`: the distance from the bottom against this controller's
    /// own `contentHeight`, as before 2026-12-08 (the scroll bench's `topwait` pass, to show what it catches).
    static let benchStaleBottom = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_STALE_BOTTOM"] == "1"
    #endif

    #if DEBUG
    /// `-cmux-mobile-jump-mid-fling` (AgentJumpDuringMomentumUITests): a fling's release taps Jump to
    /// bottom 120 ms later, while the transcript still glides. A UI test's own tap waits for the app
    /// to go idle, so it only lands once the fling has stopped and never sees the momentum.
    static let jumpsMidFling = ProcessInfo.processInfo.arguments.contains("-cmux-mobile-jump-mid-fling")

    private func jumpMidFling() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, self.scrollView.isDecelerating else { return }
            self.surface.scrollToBottom()
        }
    }
    #endif

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        defer { updateBottomEdge() }
        let y = scrollView.contentOffset.y
        if scrollView.isTracking { onUserScroll?(lastOffsetY - y) }
        lastOffsetY = y
        updateJump()
        let away = scrolledDistanceFromBottom > 80
        // A disclosure's glide is not the reader's scroll: following is settled when it ends.
        if foldHolding, !scrollView.isTracking { return }
        // Nor is this controller's own placing (`place`).
        if placing { return }
        placedY = nil
        if scrollView.isTracking || scrollView.isDecelerating {
            surface.following = !away
        } else if !away, !awayByLiveHeight, surface.find?.currentMatch == nil, !topIntent, !topOwed, !topLanding {
            // A Find jump that lands near the bottom keeps the reader on its match: only the
            // person's own scroll resumes following while a match is shown.
            // Nor while the reader's ask for the top stands: a page that goes in above them moves
            // the offset down by its height before this controller has the new content height, and
            // in a list no taller than the page that read as "at the newest row", so the jump to
            // the top ended at the bottom (the bench's `jumptop` pass, 2026-12-08).
            surface.following = true
        }
    }

    /// The bottom edge shows while rows are under the stack. On the newest row (and on its way
    /// there with the follow) nothing is under it, and the soft edge would dim the last row's
    /// bottom, as the terminal found (user report 2026-10-14).
    private func updateBottomEdge() {
        let resting = surface.following && !scrollView.isTracking
        let under = !isEmpty && !resting && scrollView.contentOffset.y < bottomOffset.y - 1
        let alpha: CGFloat = under ? 1 : 0
        if bottomFade.alpha != alpha { bottomFade.alpha = alpha }
    }

    /// Shows the jump button only for a real scroll away from the newest
    /// turn: never for an empty chat, the rubber band, or a drag that is
    /// pulling the keyboard down (verify/jump-button.md).
    private func updateJump() {
        let shown: Bool
        if isEmpty {
            jumpVisibility = JumpToBottomVisibility()
            shown = false
        } else {
            // A following chat is on its newest row or on its way there (a chase, Jump to bottom).
            let following = surface.following && positionedInitially && !scrollView.isTracking
            shown = jumpVisibility.update(offsetY: following ? bottomOffset.y : scrollView.contentOffset.y, minOffsetY: -pinnedTop,
                                          maxOffsetY: bottomOffset.y + (list.endsBeforeNewest ? Self.farFromBottom : 0),
                                          keyboardDragging: keyboardDragging)
        }
        guard surface.showJump != shown else { return }
        // SwiftUI observes `showJump`, and this pass can run inside SwiftUI's graph update (the
        // stack's drawn-height report, `updateUIViewController`): the animated write waits for the
        // update to end and is worked out again then (`ChatGraphUpdate`). Written here it aborted
        // the app.
        guard !ChatGraphUpdate.isRunning else {
            ChatGraphUpdate.afterUpdate { [weak self] in self?.updateJump() }
            return
        }
        withAnimation(.cmuxMobileSnap.unlessReduceMotion) { surface.showJump = shown }
        jumpHost?.view.isUserInteractionEnabled = shown
    }

    func scrollTranscript(toTop: Bool, animated: Bool) {
        #if DEBUG
        noteMotion("jump", detail: String(format: "toTop=%d animated=%d from=%.2f bottom=%.2f by ", toTop ? 1 : 0, animated ? 1 : 0,
                                          scrollView.contentOffset.y, bottomOffset.y) + ChatMotionLog.callers())
        #endif
        // A jump ends the reader's own drag and fling first, before its layout pass.
        scrollView.haltScrollMomentum()
        endFoldHold(force: true)
        guard !toTop else {
            stopChase()
            let wasFollowing = surface.following
            surface.following = false
            topLanding = false
            endTopSwap()
            let heldForTop = topWait != nil
            endTopWait()
            guard ChatJumpTop.swaps(for: list.store) else {
                // `devswitch.chat.jumpTop` at `pages` (the default): the chat's first turns are on disk, and the
                // list becomes its first page, already laid out, with the reader on it; otherwise the list
                // goes to its top and on through each older page.
                if list.showOldest({ [weak self] in
                    guard let self else { return }
                    self.landAtTop()
                    // Turns before that page are still on the Mac: the jump goes on to them.
                    self.topIntent = self.list.readOlderForTop()
                    self.topIntentOldest = self.list.oldestTurnShown
                }) { return }
                list.prepareTop()
                view.layoutIfNeeded()
                // The top of the rows held: with room kept above them for turns not held
                // (`ChatListLength`), the jump still goes to the oldest row there is, not into the room.
                scroll(to: CGPoint(x: 0, y: list.topRest - pinnedTop), animated: animated)
                // Turns before the first one shown are still to come: the jump goes on to them.
                topIntent = list.readOlderForTop()
                topIntentOldest = list.oldestTurnShown
                paceTopIntent()
                return
            }
            // A second ask while the first holds for the chat's first page (`holdForTop`) ends the hold: the
            // reader stays where they are. (`endTopWait` above has ended it.)
            if heldForTop { return }
            if goToTop(animated: animated) { return }
            // The chat's first page is still on the Mac: the reader stays where they are until it is on
            // this phone, and then goes there in the one motion. Never to the oldest row held, never page by page.
            // A reader on the newest row goes on following it meanwhile.
            surface.following = wasFollowing
            holdForTop(animated: animated)
            return
        }
        topIntent = false
        topLanding = false
        endTopSwap()
        endTopWait()
        jumpToBottom(animated: animated)
    }

    /// Jump to top was asked while turns before the first one shown were still to come (on the
    /// Mac, or on this phone's disk short of the chat's first turn). The jump landed on the first
    /// row loaded and stopped there: the older page then went in above it, held, so the reader
    /// asked for the top and was left a page (or many) short of it, to tap again for each. While
    /// this is set, a page that lands above puts the reader on its first row in the same layout
    /// pass and the page before it is asked for, until the chat's first turn is shown. The
    /// reader's own drag, a jump to the newest row or another chat ends it.
    private var topIntent = false {
        didSet { list.placingAtTop = topIntent }
    }
    /// `followTopIntent` put the reader at the top in a layout pass that may be inside a reload.
    private var topOwed = false
    /// The oldest turn shown when the reader was last put at the top: an older page has landed
    /// when it is another (a streamed line below changes the content's height too, and must not
    /// cut the jump's own glide short).
    private var topIntentOldest: String?

    /// An older page went in above a reader who asked for the top (`topIntent`).
    private func followTopIntent() {
        guard topIntent else { return }
        guard !scrollView.isTracking, !scrollView.isDragging else {
            topIntent = false
            return
        }
        let top = list.topRest - pinnedTop
        let oldest = list.oldestTurnShown
        if oldest != topIntentOldest, scrollView.contentOffset.y > top + 0.5 {
            // No animation: the rows that were at the top a moment ago are a page below now.
            scrollView.layer.removeAllAnimations()
            UIView.performWithoutAnimation { scrollView.contentOffset = CGPoint(x: 0, y: top) }
            lastOffsetY = scrollView.contentOffset.y
            updateJump()
            // Owed until the reload this pass may be inside has ended (`keepTopIntent`), and no longer.
            topOwed = true
            Task { @MainActor [weak self] in self?.topOwed = false }
            #if DEBUG
            noteMotion("top", detail: String(format: "older page above: back to %.2f", top))
            #endif
        }
        topIntentOldest = oldest
        topIntent = list.olderForTop
        paceTopIntent()
    }

    /// The page before is asked for at a display frame's start, one a frame at most. Asked for
    /// from the layout pass that placed the reader, and again from the pass `keepTopIntent`'s
    /// offset caused, two pages went in within one frame and it ran over (39 to 42 ms frames in
    /// the bench's pause after Jump to top, 2026-12-09).
    private var topLink: CADisplayLink?

    private func paceTopIntent() {
        guard topIntent, topLink == nil else { return }
        let link = CADisplayLink(target: TopLinkTarget(self), selector: #selector(TopLinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        topLink = link
    }

    fileprivate func topFrame() {
        if topIntent, view.window != nil { topIntent = list.readOlderForTop() }
        guard !topIntent || view.window == nil else { return }
        topLink?.invalidate()
        topLink = nil
    }

    /// A reload ended while the reader's ask for the top stands. `followTopIntent` runs in the
    /// list's layout pass, and when that pass is inside the reload's own update UIKit ends the
    /// update by putting the offset back where the reader's rows were held, a page below the top:
    /// the jump then stayed there (seen with the bench's `jumptop` pass, 2026-12-08). Here the
    /// update is over, so the top holds.
    private func keepTopIntent() {
        guard topIntent || topOwed, !scrollView.isTracking, !scrollView.isDragging else { return }
        topOwed = false
        let top = list.topRest - pinnedTop
        guard scrollView.contentOffset.y > top + 0.5 else { return }
        scrollView.layer.removeAllAnimations()
        list.placingAtTop = true
        UIView.performWithoutAnimation { scrollView.contentOffset = CGPoint(x: 0, y: top) }
        list.placingAtTop = topIntent
        lastOffsetY = scrollView.contentOffset.y
        updateJump()
    }

    /// The list now holds the chat's first page (`ChatTranscriptList.showOldest`): the reader is
    /// on its first row.
    private func landAtTop(cover: UIView? = nil) {
        if topLanding, surface.following { surface.following = false }
        view.setNeedsLayout()
        view.layoutIfNeeded()
        UIView.performWithoutAnimation { scrollView.contentOffset = CGPoint(x: 0, y: list.topRest - pinnedTop) }
        lastOffsetY = scrollView.contentOffset.y
        topLanding = false
        updateJump()
        if ChatJumpTop.swaps(for: list.store) {
            // `pages` (the default) puts the reader on the first page with no motion, as before.
            runTopSwap(cover: cover, listArrives: true)
        }
    }

    // MARK: Jump to top: one bounded motion onto the first page
    //
    // What the reader sees is one fast scroll that ends on the chat's first turn. What happens:
    // the rows on screen are kept as a picture (`makeTopCover`), the list becomes the chat's
    // first page with its heights known (`ChatTranscriptList.showOldest`) and is put at its top,
    // and for `topSwapDuration` the picture travels one screen down and off while the first page
    // travels one screen down into place, the two edge to edge. Nothing between the two ends is
    // read, built or laid out, and the distance on screen is one screen however long the chat is
    // (as Telegram's far jumps: the list's content is replaced and the old and new rows move
    // together over a bounded offset). `fade` and `cut` (`ChatJumpTop.Route`) are shorter ways of the
    // same: the rows left dissolve (or are cut) as the page settles in from a third (or a fifth) of a
    // screen above, `topMotion`.

    /// How long the motion lasts.
    static let topSwapDuration: CFTimeInterval = 0.56
    /// `fade` and `cut`: starts fast and settles.
    static let topSwapTiming = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
    /// `swap` is a scroll: the rows speed up for `topSwapPush` seconds, as under a flick, and then slow
    /// at the rate a scroll view's own fling does (`UIScrollView.DecelerationRate.fast`, 0.99 a millisecond).
    static let topSwapPush: CFTimeInterval = 0.12
    /// How far along the motion is (0 to 1) at each sixtieth of a second, for a keyframe animation.
    static let topSwapPath: [Double] = {
        let push = topSwapPush, duration = topSwapDuration
        let slow = -1000 * log(Double(UIScrollView.DecelerationRate.fast.rawValue))
        // With a unit peak speed: the distance while speeding up, then while slowing.
        let whole = push / 2 + (1 - exp(-slow * (duration - push))) / slow
        let frames = Int((duration * 60).rounded(.up))
        return (0...frames).map { frame -> Double in
            guard frame < frames else { return 1 }
            let t = Double(frame) / 60
            let gone = t <= push ? t * t / (2 * push) : push / 2 + (1 - exp(-slow * (t - push))) / slow
            return min(1, gone / whole)
        }
    }()
    private static let topSwapKey = "cmux.topSwap"

    /// The rows the reader left, as they were drawn when the jump was asked.
    private var topCover: UIView?
    /// The picture of the rows left is travelling or dissolving on its own.
    private var topCoverLeaving = false
    /// The list is becoming the chat's first page for a jump (`goToTop`), until the reader is put on it
    /// (`landAtTop`). The list's reload in between moves the offset over content that is, for that pass,
    /// a screen or two tall: read as "at the newest row", the chat took up following and the jump ended at
    /// the bottom (a five-turn chat on a slot, 2026-12-12).
    private var topLanding = false
    /// A jump to the top holds the reader in place until the chat's first page is on this phone
    /// (`holdForTop`): its timeout, and whether the jump is animated when it goes.
    private var topWait: (timeout: Task<Void, Never>, animated: Bool)?
    /// How long a jump holds for the first page before it gives up, the reader where they were.
    static let topWaitLimit: Duration = .seconds(10)

    #if DEBUG
    /// The bench: whether a jump's motion is running, and whether one waits for the Mac.
    var topSwapRunning: Bool { topCover != nil }
    var topWaiting: Bool { topWait != nil }
    #endif

    private func makeTopCover() -> UIView? {
        guard let host = scrollView.superview, scrollView.bounds.width > 0, scrollView.bounds.height > 0 else { return nil }
        // Drawn here from the rows' own layers, not asked of the render server (`snapshotView`): on a phone
        // that picture came back empty and the jump began with a blank screen (Aziz's recording, 2026-12-11).
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = scrollView.backgroundColor.map { $0.cgColor.alpha >= 1 } ?? false
        let bounds = scrollView.bounds
        let image = UIGraphicsImageRenderer(size: bounds.size, format: format).image { context in
            if format.opaque, let ground = scrollView.backgroundColor {
                ground.setFill()
                context.fill(CGRect(origin: .zero, size: bounds.size))
            }
            context.cgContext.translateBy(x: -bounds.minX, y: -bounds.minY)
            scrollView.layer.render(in: context.cgContext)
        }
        // The picture shows from the top bar's bottom edge down: above it the rows are under the system's
        // scroll edge, which a picture over the list has none of (rows passed sharp under the clock, 2026-12-12).
        let under = max(0, headerBottom - scrollView.frame.minY)
        let cover = UIView(frame: scrollView.frame.inset(by: UIEdgeInsets(top: under, left: 0, bottom: 0, right: 0)))
        cover.clipsToBounds = true
        cover.isUserInteractionEnabled = false
        let picture = UIImageView(image: image)
        picture.frame = CGRect(x: 0, y: -under, width: bounds.width, height: bounds.height)
        // The picture has no background of its own (the rows are drawn on the list's): without one, the page
        // arriving shows through it and the two sets of rows overlap (seen in the frame sheets, 2026-12-10).
        picture.backgroundColor = scrollView.backgroundColor ?? .cmuxMobileBackground
        cover.addSubview(picture)
        host.insertSubview(cover, aboveSubview: scrollView)
        topCover = cover
        // The first page lands within a frame or two (it is on this phone); a picture that is
        // still standing after a second covers rows the reader could be reading.
        Task { @MainActor [weak self, weak cover] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, let cover, self.topCover === cover, !self.topCoverLeaving else { return }
            self.runTopSwap(cover: cover, listArrives: false)
        }
        return cover
    }

    /// What the route's motion is: how far above (in screens) the first page starts and how long it
    /// takes to settle, and what the picture of the rows left does (travel down with it, or dissolve).
    /// The page arrives however short it is (a first page is a few turns): nothing here needs rows
    /// to pass. Reduce Motion: no travel, the picture dissolves.
    private struct TopMotion {
        var arrive: CGFloat
        var duration: CFTimeInterval
        var coverTravels: Bool
        var coverFade: CFTimeInterval
    }

    private static func topMotion(_ route: ChatJumpTop.Route, still: Bool) -> TopMotion {
        if still { return TopMotion(arrive: 0, duration: 0, coverTravels: false, coverFade: 0.2) }
        switch route {
        case .fade: return TopMotion(arrive: 0.35, duration: 0.32, coverTravels: false, coverFade: 0.2)
        case .cut: return TopMotion(arrive: 0.2, duration: 0.22, coverTravels: false, coverFade: 0)
        default: return TopMotion(arrive: 1, duration: topSwapDuration, coverTravels: true, coverFade: 0)
        }
    }

    /// The picture of the rows left leaves (down and off, or dissolving), and with `listArrives` the
    /// list, already on its first page at its top, arrives from above it.
    private func runTopSwap(cover: UIView?, listArrives: Bool) {
        let route = ChatJumpTop.route(for: list.store)
        guard cover != nil || listArrives else { return }
        let motion = Self.topMotion(route, still: reducesMotion())
        let travel = scrollView.bounds.height
        if let cover, !motion.coverTravels {
            dissolveCover(cover, over: motion.coverFade)
        }
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak cover] in
            self?.hideTopVeil()
            guard motion.coverTravels else { return }
            cover?.removeFromSuperview()
            if let self, self.topCover === cover { self.topCover = nil }
            self?.topCoverLeaving = false
        }
        if motion.arrive > 0 || motion.coverTravels { showTopVeil() }
        if listArrives, motion.arrive > 0, motion.coverTravels {
            // The page and the picture of the rows left move as one sheet, edge to edge, along the scroll's path.
            let arrive = CAKeyframeAnimation(keyPath: "sublayerTransform.translation.y")
            arrive.values = Self.topSwapPath.map { -travel * motion.arrive * (1 - $0) }
            arrive.calculationMode = .linear
            arrive.duration = motion.duration
            scrollView.layer.add(arrive, forKey: Self.topSwapKey)
        } else if listArrives, motion.arrive > 0 {
            let arrive = CABasicAnimation(keyPath: "sublayerTransform")
            arrive.fromValue = CATransform3DMakeTranslation(0, -travel * motion.arrive, 0)
            arrive.toValue = CATransform3DIdentity
            arrive.duration = motion.duration
            arrive.timingFunction = Self.topSwapTiming
            scrollView.layer.add(arrive, forKey: Self.topSwapKey)
        }
        if let cover, motion.coverTravels {
            topCoverLeaving = true
            let leave = CAKeyframeAnimation(keyPath: "transform.translation.y")
            leave.values = Self.topSwapPath.map { travel * $0 }
            leave.calculationMode = .linear
            leave.duration = motion.duration
            leave.fillMode = .forwards
            leave.isRemovedOnCompletion = false
            (cover.subviews.first ?? cover).layer.add(leave, forKey: Self.topSwapKey)
        }
        CATransaction.commit()
        #if DEBUG
        noteMotion("top", detail: String(format: "%@ travel=%.0f list=%d", route.rawValue, travel, listArrives ? 1 : 0))
        #endif
    }

    /// The reader's touch (or another jump) ends the motion where it is: the rows under the
    /// finger stay where they are drawn, and the picture of the rows left goes.
    private func endTopSwap() {
        topCoverLeaving = false
        // The animation is asked for first: this runs at every drag start and jump, and the presentation
        // layer is only worth making while a top swap is moving.
        if scrollView.layer.animation(forKey: Self.topSwapKey) != nil, let moving = scrollView.layer.presentation() {
            let short = -moving.sublayerTransform.m42
            scrollView.layer.removeAnimation(forKey: Self.topSwapKey)
            if short > 0.5 {
                let most = max(scrollView.contentOffset.y, bottomOffset.y)
                UIView.performWithoutAnimation {
                    scrollView.contentOffset.y = min(scrollView.contentOffset.y + short, most)
                }
                lastOffsetY = scrollView.contentOffset.y
            }
        }
        hideTopVeil(at: true)
        topCover?.removeFromSuperview()
        topCover = nil
    }

    /// While the jump's motion runs, the strip under the top bar is the page's ground, fading out at the
    /// bar's bottom edge: rows that travel are not under the system's scroll edge (it belongs to the list at
    /// rest), and passed sharp under the clock and the bar's buttons (frame sheets, 2026-12-12).
    private var topVeil: EdgeFadeView?

    private func showTopVeil() {
        guard topVeil == nil, let host = scrollView.superview, headerBottom > 0 else { return }
        let veil = EdgeFadeView(edge: .top)
        veil.ground = bottomFade.ground
        veil.isUserInteractionEnabled = false
        veil.isAccessibilityElement = false
        veil.frame = host.convert(CGRect(x: 0, y: 0, width: view.bounds.width, height: headerBottom + 10), from: view)
        if let cover = topCover, cover.superview === host {
            host.insertSubview(veil, aboveSubview: cover)
        } else {
            host.insertSubview(veil, aboveSubview: scrollView)
        }
        topVeil = veil
    }

    private func hideTopVeil(at once: Bool = false) {
        guard let veil = topVeil else { return }
        topVeil = nil
        guard !once else { return veil.removeFromSuperview() }
        UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            veil.alpha = 0
        } completion: { _ in
            veil.removeFromSuperview()
        }
    }

    /// The picture of the rows left dissolves where it is.
    private func dissolveCover(_ cover: UIView, over duration: CFTimeInterval) {
        topCoverLeaving = true
        UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            cover.alpha = 0
        } completion: { [weak self, weak cover] _ in
            cover?.removeFromSuperview()
            if let self, self.topCover === cover { self.topCover = nil }
            self?.topCoverLeaving = false
        }
    }

    /// The chat's first turn is in the list: a short way goes as a scroll, a long one as the
    /// same one-screen motion.
    private func topInMemory(cover: UIView?, animated: Bool) {
        // The chat's first turns are in the store and wait above the list for their heights: the list opens
        // again from the first turn, measured before it shows, and the reader arrives there in the one
        // motion. (Scrolled to the oldest row in the list, the reader rested a turn short of the chat's
        // first, under the edge's spinner, until the waiting turns were put in 2.5 s later: Aziz, 2026-12-11.)
        topLanding = true
        if list.openAtTop({ [weak self] in self?.landAtTop(cover: cover) }) { return }
        topLanding = false
        list.prepareTop()
        view.layoutIfNeeded()
        // The top of the rows held: with room kept above them for turns not held
        // (`ChatListLength`), the jump still goes to the oldest row there is, not into the room.
        let top = list.topRest - pinnedTop
        if cover != nil || ChatJumpTop.route(for: list.store) == .cut, scrollView.contentOffset.y - top > scrollView.bounds.height * 1.5 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            UIView.performWithoutAnimation { scrollView.contentOffset = CGPoint(x: 0, y: top) }
            scrollView.layoutIfNeeded()
            CATransaction.commit()
            lastOffsetY = scrollView.contentOffset.y
            updateJump()
            runTopSwap(cover: cover, listArrives: true)
        } else {
            cover?.removeFromSuperview()
            if topCover === cover { topCover = nil }
            scroll(to: CGPoint(x: 0, y: top), animated: animated)
        }
    }

    /// Jump to top, when the list can go there now: the chat's first page is on this phone (on disk, or
    /// read ahead from the Mac and kept) or its first turn is in the store. False: it is still on the Mac.
    private func goToTop(animated: Bool) -> Bool {
        // After a hold the reader may be following the newest row again: the list's reload for the first
        // page would put a following chat back on its newest turns (`collapseToNewest`), and the jump
        // ended where it began (a slot, 2026-12-12).
        let wasFollowing = surface.following
        stopChase()
        surface.following = false
        let route = ChatJumpTop.route(for: list.store)
        // `swap` has no motion under Reduce Motion; the others dissolve, and `cut` has no picture of the rows left.
        let still = reducesMotion()
        // The first turn is in the list a short way off: it is the ordinary scroll, with no picture of the rows to take.
        let shortWay = !list.pagesToTop && !list.firstTurnWaits
            && scrollView.contentOffset.y - (list.topRest - pinnedTop) <= scrollView.bounds.height * 1.5
        let covers = animated && view.window != nil && !shortWay && (route == .swap ? !still : (route != .cut || still))
        // The picture of the rows left is taken once the jump is sure to go, and before the list changes
        // (a first page off disk reloads the list on a later turn of the main queue).
        let picture = TopCoverBox()
        topLanding = true
        if list.showOldest({ [weak self] in self?.landAtTop(cover: picture.view) }) {
            picture.view = covers ? makeTopCover() : nil
            return true
        }
        topLanding = false
        guard !list.pagesToTop else {
            // Not yet (the store is busy with another page): the reader is where they were.
            surface.following = wasFollowing
            return false
        }
        // The chat's first turn is in the store (or the list does not page): it goes there.
        topInMemory(cover: covers ? makeTopCover() : nil, animated: animated)
        return true
    }

    private final class TopCoverBox {
        var view: UIView?
    }

    /// Jump to top while the chat's first page is still on the Mac (a jump in the first moment of a
    /// chat, before the page asked for at the open has come, or a slow link). The reader does not move:
    /// the rows stay, the jump circle shows the wait (`AgentChatSurface.topHolds`), and the page is asked
    /// for at once. When it is on this phone the jump goes, in its one motion. The reader's drag, a
    /// second ask, a jump to the newest row or `topWaitLimit` ends the hold where the reader is.
    private func holdForTop(animated: Bool) {
        let timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.topWaitLimit)
            guard !Task.isCancelled else { return }
            #if DEBUG
            self?.noteMotion("top", detail: "hold gave up")
            #endif
            self?.endTopWait()
        }
        topWait = (timeout, animated)
        if !surface.topHolds {
            withAnimation(.cmuxMobileSnap.unlessReduceMotion) { surface.topHolds = true }
        }
        jumpHost?.view.isUserInteractionEnabled = true
        #if DEBUG
        noteMotion("top", detail: "hold for the first page")
        #endif
        resolveTopWait()
    }

    /// Something about the chat's history changed while a jump holds: it goes as soon as it can, and
    /// the first page is asked for until then.
    private func resolveTopWait() {
        guard let wait = topWait else { return }
        let store = list.store
        if !list.pagesToTop || store.oldestOnDisk || store.firstPageHeld {
            // On this phone now. (False still: the store is busy with another page for a moment.)
            if goToTop(animated: wait.animated) {
                endTopWait()
                return
            }
        } else {
            store.readFirstPageAhead()
        }
        withObservationTracking {
            _ = store.firstPageHeld
            _ = store.hasEarlierHistory
            _ = store.isLoadingEarlier
            _ = store.isLoadingNewer
            _ = store.turnsOnDisk
            _ = store.isFillingGap
            _ = store.isSeeking
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.resolveTopWait() }
        }
    }

    private func endTopWait() {
        guard let wait = topWait else { return }
        topWait = nil
        wait.timeout.cancel()
        if surface.topHolds {
            withAnimation(.cmuxMobileSnap.unlessReduceMotion) { surface.topHolds = false }
        }
        jumpHost?.view.isUserInteractionEnabled = surface.showJump
    }

    /// The jump circle's tap during the hold (`AgentChatSurface.cancelTopHold`).
    func cancelTopHold() {
        endTopWait()
    }

    /// Jump to bottom (I57, Aziz 2026-12-04: "jump to bottom must always work animatedly, sometimes
    /// it just snaps to the bottom which is unsightly"). It used to resume the follow, lay out, then
    /// animate the offset with a spring: the follow snapped the offset to the newest row in that
    /// layout pass whenever rows the jump measured changed the content height (the spring then ran
    /// from there to a stale target), and again under the spring whenever a streamed line came in.
    /// Now the jump is the follow's own chase (`ChatFollowChase.Mode.jump`) from where the reader is:
    /// laid out there first, then written each frame toward the newest row as it is that frame.
    private func jumpToBottom(animated: Bool) {
        stopChase()
        // Newer turns on disk: the list becomes the chat's newest turns first (nothing is read back).
        list.showNewest()
        // Laid out where the reader is, not following yet: a pending layout moves nothing.
        view.layoutIfNeeded()
        surface.following = true
        guard animated, !reducesMotion(), view.window != nil else {
            UIView.performWithoutAnimation { place(bottomOffset.y) }
            lastOffsetY = scrollView.contentOffset.y
            updateJump()
            return
        }
        // The chase is set before the cut's layout pass, which measures rows near the newest one:
        // the follow keeps the jump going instead of starting its own (or landing at once).
        chase = ChatFollowChase(mode: .jump)
        let screen = scrollView.bounds.height
        let distance = bottomOffset.y - scrollView.contentOffset.y
        #if DEBUG
        noteMotion("scroll", detail: String(format: "to=%.2f distance=%.1f cut=%d", bottomOffset.y, distance, abs(distance) > screen * 1.5 ? 1 : 0))
        #endif
        if abs(distance) > screen * 1.5 {
            // A long jump drew pages the list had not laid out yet in its frames (a blank band and
            // stale fragments for ~300 ms): it cuts to one screen short of the newest row, with no
            // implicit animations, and chases only that last screen.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            UIView.performWithoutAnimation { place(bottomOffset.y - (distance > 0 ? screen : -screen)) }
            scrollView.layoutIfNeeded()
            CATransaction.commit()
        }
        startChase(.jump)
        updateJump()
    }

    /// Room the find bar takes under the header (its 44 pt row and its margins).
    static let findBarClearance: CGFloat = 64

    func scrollTranscript(toContentY y: CGFloat, animated: Bool) {
        #if DEBUG
        ChatShiftRecorder.cause("seek", readerAsked: true)
        #endif
        // A jump ends the reader's own drag and fling first, before its layout pass.
        scrollView.haltScrollMomentum()
        endFoldHold(force: true)
        stopChase()
        surface.following = false
        view.layoutIfNeeded()
        let headerBottom = topInset ?? view.safeAreaInsets.top
        let wanted = y - headerBottom - Self.findBarClearance
        let target = CGPoint(x: 0, y: min(max(-pinnedTop, wanted), max(-pinnedTop, bottomOffset.y)))
        scroll(to: target, animated: animated)
    }

    /// Text and Width (per chat): the text size the transcript's rows draw at, and its column.
    /// The size is a trait override on the transcript only, so the rows (native and SwiftUI)
    /// lay out again at it, and the rest of the app keeps the person's own size.
    func applyDisplay(_ display: ChatDisplaySettings) {
        let system = traitCollection.preferredContentSizeCategory
        // Reading an override that was never set raises (UIKit asserts): the category applied is kept here.
        let category = display.category(system: system)
        // Every row is laid out again at the new size or column: a following chat lands on its newest row.
        if display != appliedDisplay || category != appliedCategory {
            landAtOnceForAWhile()
            #if DEBUG
            if appliedDisplay != nil { ChatShiftRecorder.cause("display", readerAsked: true) }
            #endif
        }
        appliedDisplay = display
        if category != appliedCategory {
            appliedCategory = category
            if let category {
                scrollView.traitOverrides.preferredContentSizeCategory = category
            } else if scrollView.traitOverrides.contains(UITraitPreferredContentSizeCategory.self) {
                scrollView.traitOverrides.remove(UITraitPreferredContentSizeCategory.self)
            }
        }
        list.setColumnCap(display.fullWidth ? nil : ChatDisplaySettings.standardColumn)
    }

    /// The last display applied, again when the person's own text size changes under it.
    private var appliedDisplay: ChatDisplaySettings?
    /// The text size override set on the transcript (nil: none).
    private var appliedCategory: UIContentSizeCategory?

    /// The prompt row of the turn being read: the last one whose top is at or above the top of
    /// what shows under the header (the Mac's minimap "current turn"). `turnIDs` in order.
    func readingTurn(among turnIDs: [String]) -> (index: Int, aboveTop: Bool)? {
        let headerBottom = topInset ?? view.safeAreaInsets.top
        let visibleTop = scrollView.contentOffset.y + headerBottom + Self.findBarClearance
        var found: (Int, Bool)?
        for (index, id) in turnIDs.enumerated() {
            guard let top = list.layout.top(of: "u-\(id)") else { continue }
            if top <= visibleTop + 1 { found = (index, top < visibleTop - 1) } else { break }
        }
        return found
    }

    func revealFindBlock(_ findBlock: String, position: Double, animated: Bool) {
        // A jump ends the reader's own drag and fling first, before its layout pass.
        scrollView.haltScrollMomentum()
        let id = ChatTranscriptList.rowID(findBlock: findBlock)
        list.layOutNow(id)
        view.layoutIfNeeded()
        guard let top = list.layout.top(of: id) else { return }
        // Within a row taller than the screen (a long paragraph or code card), the match's
        // place in the row's text, as a share of the row's height.
        let height = list.layout.height(of: id) ?? 0
        scrollTranscript(toContentY: top + max(0, height * CGFloat(position) - 24), animated: animated)
    }

    /// Reduce Motion: a jump lands at once, with the transcript shown
    /// throughout. Tests set it.
    var reducesMotion: () -> Bool = {
        #if DEBUG
        // `CMUX_MOBILE_CHAT_BENCH_FOLLOW_MOTION=1`: the follow moves as on a phone, on a simulator whose
        // Reduce Motion is on (the fleet's are: a bench run there landed every new turn at once).
        if ChatListEngine.benchFollowMotion { return false }
        #endif
        return UIAccessibility.isReduceMotionEnabled
    }

    /// Each step the chase draws, with the time it covers (its frame's, at most
    /// `ChatFollowChase.maxFrameSeconds`): the follow's speed by its own clock (tests).
    var chaseStepped: ((_ seconds: Double, _ step: CGFloat) -> Void)?

    /// The transcript's list and whether a tapped disclosure's line is held (tests).
    var transcriptList: ChatTranscriptList { list }
    var isHoldingFold: Bool { foldHolding }

    private func scroll(to target: CGPoint, animated: Bool) {
        // A flick's momentum kept moving the page under the animation, so Jump to Bottom
        // stopped short (Leo, 2026-11-12). Stop it first; the move starts from where it is now.
        scrollView.haltScrollMomentum()
        if animated, !reducesMotion() {
            // A long jump animated the offset across pages SwiftUI had not drawn yet (a
            // blank band and stale fragments for ~300 ms). Cut to one screen short of the
            // target, then animate only that last screen.
            let screen = scrollView.bounds.height
            let distance = target.y - scrollView.contentOffset.y
            #if DEBUG
            noteMotion("scroll", detail: String(format: "to=%.2f distance=%.1f cut=%d", target.y, distance, abs(distance) > screen * 1.5 ? 1 : 0))
            #endif
            // A target at the newest row means the newest row, wherever the cut's layout pass puts it.
            let toBottom = target.y >= bottomOffset.y - 0.5
            if abs(distance) > screen * 1.5 {
                // The cut lands with no implicit animations, and the transcript stays hidden
                // for the frame SwiftUI needs to draw the new rows (a tile was drawn over the
                // composer for one frame); it fades back in with the final animation.
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                scrollView.contentOffset = CGPoint(x: 0, y: target.y - (distance > 0 ? screen : -screen))
                scrollView.layoutIfNeeded()
                CATransaction.commit()
            }
            // The cut's layout pass measures the rows near the target and can move the content's end:
            // 43066 -> 43052 pt in a 120-turn chat, so the spring ran 15 pt past the newest row and
            // the list then put it back. The spring lands where the content ends now.
            let end = max(-pinnedTop, bottomOffset.y)
            let landing = CGPoint(x: target.x, y: toBottom ? end : min(target.y, end))
            UIView.animate(springDuration: 0.4, bounce: 0) { self.scrollView.contentOffset = landing }
        } else {
            scrollView.contentOffset = target
        }
    }

    // MARK: Trace

    #if DEBUG
    /// Per-frame geometry for `verify/keyboard.md` (window coordinates,
    /// presentation values, so what is on screen this frame).
    func traceLine() -> String {
        func pres(_ v: UIView?) -> CGRect? {
            guard let v, let window = v.window else { return nil }
            return ChatKeyboardTrace.onScreen(v, in: window)
        }
        let window = view.window
        let keyboardTop = ChatKeyboardTrace.keyboardTop(in: window)
        let scrollPres = scrollView.layer.presentation() ?? scrollView.layer
        let scrollBoundsY = scrollPres.bounds.origin.y
        let scrollFrame = pres(scrollView) ?? .zero
        let contentBottom = scrollFrame.minY + contentHeight - scrollBoundsY
        // The guide as laid out this frame: its bottom is the host's
        // presentation bottom (owned), its height the model height.
        let guideDock = window.map { view.convert(dockGuide.layoutFrame, to: $0) }
        let dock: CGRect? = placement == .owned ? pres(dockContainer).map {
            CGRect(x: $0.minX, y: $0.maxY - (guideDock?.height ?? 0), width: $0.width, height: guideDock?.height ?? 0)
        } : nil
        let empty = surfaceIsEmpty ? pres(emptyHost.view) : nil
        let navBar = ChatKeyboardTrace.navigationBar(in: window).flatMap { pres($0) }
        // The composer card as drawn (its glass view), in either placement.
        let card = window.flatMap { ChatKeyboardTrace.composerCard(in: $0) }.flatMap { pres($0) }
        let jumpFrame = pres(jumpHost?.view)
        func f(_ v: CGFloat?) -> String { v.map { String(format: "%.2f", $0) } ?? "-" }
        return [
            "kb=\(f(keyboardTop))",
            "guide=\(f(window.map { view.convert(view.keyboardLayoutGuide.layoutFrame, to: $0).minY }))",
            "dockTop=\(f(dock?.minY ?? guideDock?.minY))", "dockBottom=\(f(dock?.maxY ?? guideDock?.maxY))",
            "cardTop=\(f(card?.minY))", "cardBottom=\(f(card?.maxY))",
            "contentBottom=\(f(contentHeight > 0 ? contentBottom : nil))",
            "emptyMid=\(f(empty?.midY))",
            "nav=\(f(navBar?.minY)),\(f(navBar?.maxY))",
            "tracking=\(scrollView.isTracking ? 1 : 0)",
            "offset=\(f(scrollBoundsY))",
            "stackH=\(f(stackHeight))", "drawnH=\(f(surface.drawnStackHeight))", "reportedH=\(f(surface.stackHeight))",
            // verify/jump-button.md: the button's state, its host as drawn,
            // and the scroll range it is judged against.
            "jump=\(surface.showJump ? 1 : 0)",
            "jumpFrame=\(f(jumpFrame?.minX)),\(f(jumpFrame?.minY)),\(f(jumpFrame?.width)),\(f(jumpFrame?.height))",
            "minOffset=\(f(-scrollView.contentInset.top))", "maxOffset=\(f(bottomOffset.y))",
            "kbdrag=\(keyboardDragging ? 1 : 0)",
        ].joined(separator: " ")
    }
    #endif
}

/// What the DEBUG keyboard pin trace measures `ChatBottomPin` by: the transcript and the bottom
/// stack's top edge as drawn this frame (the stack's height is reported once per drawn frame,
/// `stackHeightFrame`).
#if DEBUG
extension ChatTranscriptController {
    /// What the scroll bench (`ChatScrollBench`) reads and drives: this controller's own list,
    /// geometry and jump entry points.
    fileprivate func benchPort() -> ChatScrollBench.Port {
        ChatScrollBench.Port(
            scrollView: scrollView, list: list, surface: surface,
            isPositioned: { [weak self] in self?.positionedInitially ?? false },
            headerBottom: { [weak self] in self?.headerBottom ?? 0 },
            stackTop: { [weak self] in self.map { $0.view.bounds.height - $0.pinnedBottom } ?? 0 },
            // Jump to bottom is the jump button's action; Jump to top the transcript's own entry point.
            jump: { [weak self] toTop in
                guard let self else { return }
                if toTop { self.scrollTranscript(toTop: true, animated: true) } else { self.surface.scrollToBottom() }
            },
            // `CMUX_MOBILE_CHAT_BENCH_REDUCE_MOTION=1`: the jumps go as they do under Reduce Motion.
            animateJumps: { [weak self] in
                let still = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_REDUCE_MOTION"] == "1"
                self?.reducesMotion = { still }
            },
            statusBarTap: { [weak self] in self?.benchStatusBarTap() ?? "gone" },
            goesToTop: { [weak self] in self?.topIntent ?? false },
            topBusy: { [weak self] in
                self.map { $0.topCover != nil || $0.topWait != nil || $0.scrollView.layer.animation(forKey: Self.topSwapKey) != nil } ?? false
            },
            setZoomStep: { [weak self] step in
                guard let self else { return }
                ChatDisplayPreferences.shared.update(self.list.store.summary) { $0.zoomStep = step }
            },
            rotate: { [weak self] landscape in
                guard let scene = self?.view.window?.windowScene else {
                    ChatScrollBench.rotateRefused = "no window scene"
                    return
                }
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .landscapeRight : .portrait)) { @Sendable error in
                    let message = String(describing: error)
                    Task { @MainActor in ChatScrollBench.rotateRefused = message }
                }
            },
            topHolding: { [weak self] in self?.topWait != nil })
    }

    /// What the shift recorder (`ChatShiftRecorder`) reads of this transcript.
    fileprivate func shiftPort() -> ChatShiftRecorder.Port {
        ChatShiftRecorder.Port(
            scrollView: scrollView, list: list, surface: surface,
            headerBottom: { [weak self] in self?.headerBottom ?? 0 },
            stackTop: { [weak self] in self.map { $0.view.bounds.height - $0.pinnedBottom } ?? 0 },
            moving: { [weak self] in self?.shiftMoving })
    }

    /// This controller is moving the transcript on purpose: a jump to the top going through its
    /// pages, the follow's chase or Jump to bottom's, a disclosure held on its line.
    private var shiftMoving: String? {
        if topIntent || topOwed { return "top" }
        if let chase { return chase.mode == .jump ? "jump" : "chase" }
        if foldHolding { return "fold" }
        return nil
    }

    /// A tap on the status bar, through UIKit's own handler for one (`-[UIScrollView _scrollToTopIfPossible:]`,
    /// which asks the delegate and scrolls): the bench's builds only, compiled out of Release.
    private func benchStatusBarTap() -> String {
        let selector = NSSelectorFromString("_scrollToTopIfPossible:")
        let before = scrollView.contentOffset.y
        if scrollView.responds(to: selector), let method = class_getInstanceMethod(UIScrollView.self, selector) {
            typealias Tap = @convention(c) (AnyObject, Selector, Bool) -> Bool
            let scrolls = unsafeBitCast(method_getImplementation(method), to: Tap.self)(scrollView, selector, true)
            return scrolls ? "uikit" : (scrollView.contentOffset.y != before || !surface.following ? "list" : "refused")
        }
        // No such handler in this system: what it does, by hand.
        guard scrollView.scrollsToTop, scrollView.delegate?.scrollViewShouldScrollToTop?(scrollView) ?? true else { return "list" }
        scrollView.setContentOffset(CGPoint(x: 0, y: -scrollView.adjustedContentInset.top), animated: true)
        return "offset"
    }
}
#endif

extension ChatTranscriptController: ChatBottomPinSource {
    var chatPinTranscript: UIScrollView? { scrollView }

    /// A chase that runs, or drew within the last two frames (the trace's tick and the chase's frame
    /// run in either order in a frame).
    /// A jump's cut (to one screen short of the newest row) is not part of its motion: until the cut is
    /// drawn (the drawn offset still half a screen or more from the offset set), the frame is `.none`.
    var chatPinMotion: ChatFollowMotion {
        if let chase {
            guard chase.mode == .jump else { return .follow }
            let drawn = (scrollView.layer.presentation() ?? scrollView.layer).bounds.minY
            return abs(drawn - scrollView.contentOffset.y) >= scrollView.bounds.height / 2 ? .none : .jump
        }
        return CACurrentMediaTime() - chaseDrawnAt < 0.04 ? lastChaseMotion : .none
    }

    /// The stack's height as the frame on screen has it. The trace's tick can run after SwiftUI's
    /// update set `stackHeight` (and the transcript's offset with it) but before that frame is
    /// committed: the offset it reads is the drawn one (`presentation()`), so the stack's height must
    /// be too, or a frame the screen draws whole reads as the content parting from the composer by
    /// one frame's growth (I36's accessory row and composer growth cells on a 16e, 2026-12-04).
    private var drawnStackHeight: CGFloat {
        #if DEBUG
        return (drawnStackMarker.presentation() ?? drawnStackMarker).bounds.height
        #else
        return stackHeight
        #endif
    }

    #if DEBUG
    /// The change rides the transaction already open, committed with the frame. Never a
    /// `CATransaction` of its own: this runs from `DrawnHeightReporter`'s `animatableData` setter,
    /// inside SwiftUI's graph update on a display-link frame, where no transaction is open, so
    /// its commit was the outermost one. Core Animation laid the window out there and then, and a
    /// hosting view rendered inside the update still running: `AG::precondition_failure` (a DEBUG
    /// simulator build, 2026-12-05). It also put the marker a commit ahead of the offset it is
    /// read beside (`DrawnStackHeightCommitTests`).
    fileprivate func markDrawnStackHeight() {
        drawnStackMarker.bounds = CGRect(x: 0, y: 0, width: 0, height: stackHeight)
    }
    #endif

    func chatPinComposerTop(in window: UIWindow) -> CGFloat? {
        guard view.window === window, !surfaceIsEmpty else { return nil }
        let probe = MobileKeyboardProbe()
        let stackHeight = drawnStackHeight
        if placement == .owned, let dock = dockContainer {
            return probe.onScreen(dock, in: window).maxY - stackHeight
        }
        // The external stack (a workspace tab's TabsKit accessory) rides the keyboard from its
        // resting place, `dockGap` above the keyboard as drawn.
        let rest = view.convert(CGPoint(x: 0, y: dockGuide.layoutFrame.maxY), to: window).y
        let resting = externalRest.map { view.convert(CGPoint(x: 0, y: $0), to: window).y } ?? rest
        let bottom = probe.drawnTop(in: window).map { min(resting, $0 - Self.dockGap) } ?? resting
        return bottom - stackHeight
    }
}

/// What the DEBUG scroll indicator probe measures the thumb against: the header's bottom edge and
/// the stack's top edge as drawn (`ScrollIndicatorEdges`).
extension ChatTranscriptController: ScrollIndicatorEdgesSource {
    var indicatorScrollView: UIScrollView? { scrollView }

    func indicatorEdges(in window: UIWindow) -> (chromeBottom: CGFloat, composerTop: CGFloat)? {
        guard let composerTop = chatPinComposerTop(in: window) else { return nil }
        return (MobileKeyboardProbe().onScreen(view, in: window).minY + indicatorTop(headerBottom: headerBottom), composerTop)
    }
}

/// Runs a block at the next display frame (after the current main-queue
/// turn and whatever it blocks), where SwiftUI starts the animations it was
/// asked for in that turn.
@MainActor
private final class NextFrame: NSObject {
    private var block: (() -> Void)?
    private var link: CADisplayLink?

    static func run(_ block: @escaping () -> Void) {
        let next = NextFrame()
        next.block = block
        let link = CADisplayLink(target: next, selector: #selector(tick))
        next.link = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func tick() {
        link?.invalidate()
        link = nil
        block?()
        block = nil
    }
}

/// Takes touches only in its bottom `interactiveHeight` (the stack); the
/// empty space above lets them through to the transcript. (SwiftUI handles
/// its gestures in the hosting view itself, so the hit view cannot tell.)
final class PassthroughView: UIView {
    var interactiveHeight: CGFloat = 0

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        point.y >= bounds.height - interactiveHeight && super.point(inside: point, with: event)
    }
}

/// The follow's chase link (`ChatFollowChase`), weak to the controller.
@MainActor
private final class ChaseLinkTarget: NSObject {
    private weak var owner: ChatTranscriptController?
    init(_ owner: ChatTranscriptController) { self.owner = owner }
    @objc func tick(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        owner.chaseFrame(link)
    }

    @objc func sendTick(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        owner.sendFrame(at: link.targetTimestamp)
    }
}

/// Breaks the display link's retain of the controller.
@MainActor
private final class DragLinkTarget: NSObject {
    weak var owner: ChatTranscriptController?
    init(_ owner: ChatTranscriptController) { self.owner = owner }
    @objc func tick() { owner?.draggedKeyboardFrame() }
}

/// Breaks the top link's retain of the controller.
@MainActor
private final class TopLinkTarget: NSObject {
    weak var owner: ChatTranscriptController?
    init(_ owner: ChatTranscriptController) { self.owner = owner }
    @objc func tick(_ link: CADisplayLink) {
        guard let owner else { return link.invalidate() }
        owner.topFrame()
    }
}

/// Breaks the zoom's display link's retain of the controller.
@MainActor
private final class ZoomLinkTarget: NSObject {
    weak var owner: ChatTranscriptController?
    init(_ owner: ChatTranscriptController) { self.owner = owner }
    @objc func tick(_ link: CADisplayLink) {
        guard let owner else { return link.invalidate() }
        owner.zoomFrame()
    }
}

/// The transcript's end-editing tap runs beside the rows' own taps, and never takes a touch
/// on a text input in a row (tapping into it must keep the focus it gets).
private final class TranscriptTapDelegate: NSObject, UIGestureRecognizerDelegate {
    @MainActor static let shared = TranscriptTapDelegate()
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var view = touch.view
        while let current = view {
            if current is UITextInput { return false }
            view = current.superview
        }
        return true
    }
}

/// Lets the composer's swipe-down recognizer run beside the text view's own.
private final class DockPanDelegate: NSObject, UIGestureRecognizerDelegate {
    @MainActor static let shared = DockPanDelegate()
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// SwiftUI wrapper for `ChatTranscriptController`.
struct ChatTranscriptRepresentable: UIViewControllerRepresentable {
    let placement: ChatDockPlacement
    let surface: AgentChatSurface
    var topInset: CGFloat?
    /// A workspace tab's side safe-area insets (directional), for `ChatTranscriptController.sideInsets`.
    var leadingInset: CGFloat = 0
    var trailingInset: CGFloat = 0
    var chromeBottom: CGFloat?
    var onUserScroll: ((CGFloat) -> Void)?
    var isEmpty: Bool
    /// The store shown (see `ChatTranscriptController.update`).
    let store: AgentChatStore
    /// Sets the rows' environment (open a diff or a file, attachments, links).
    let configureRows: (ChatRowContext) -> Void
    let empty: AnyView
    let dock: AnyView?
    let jump: AnyView?

    func makeUIViewController(context: Context) -> ChatTranscriptController {
        let openMark = ChatOpenTrace.mark()
        defer { ChatOpenTrace.end("rep.make", openMark) }
        let controller = ChatTranscriptController(placement: placement, surface: surface, store: store, empty: empty, dock: dock, jump: jump)
        controller.topInset = topInset
        controller.sideInsets = sideInsets(context)
        controller.chromeBottom = chromeBottom
        controller.onUserScroll = onUserScroll
        controller.isEmpty = isEmpty
        controller.update(store: store, empty: empty, dock: dock, jump: jump)
        configureRows(controller.rowContext)
        return controller
    }

    func updateUIViewController(_ controller: ChatTranscriptController, context: Context) {
        let openMark = ChatOpenTrace.mark()
        defer { ChatOpenTrace.end("rep.update", openMark) }
        controller.topInset = topInset
        controller.sideInsets = sideInsets(context)
        controller.chromeBottom = chromeBottom
        controller.onUserScroll = onUserScroll
        // Read here so SwiftUI calls update when they change.
        _ = (surface.stackHeight, surface.stackMaxY, surface.composerFocused, surface.showJump)
        // This runs inside SwiftUI's graph update: what the controller tells SwiftUI waits for it
        // to end (`ChatGraphUpdate`).
        ChatGraphUpdate.run {
            controller.isEmpty = isEmpty
            controller.update(store: store, empty: empty, dock: dock, jump: jump)
        }
        configureRows(controller.rowContext)
        // Read here so SwiftUI calls update when the chat's Text and Width change.
        controller.applyDisplay(ChatDisplayPreferences.shared.settings(for: store.summary))
        // Read here so SwiftUI calls update when the Mac's chat look changes.
        controller.applyChatLook(CmuxMobileChatLook.current)
    }

    /// The side insets as UIKit's left and right.
    private func sideInsets(_ context: Context) -> UIEdgeInsets {
        UIEdgeInsets(EdgeInsets(top: 0, leading: leadingInset, bottom: 0, trailing: trailingInset),
                     layoutDirection: context.environment.layoutDirection)
    }
}

#if DEBUG
/// `-cmux-mobile-kbd-trace`: one line per display frame to
/// `Documents/kbd-trace.txt` (verify/keyboard.md).
@MainActor
final class ChatKeyboardTrace {
    static var isEnabled: Bool { CommandLine.arguments.contains("-cmux-mobile-kbd-trace") }
    private weak var owner: ChatTranscriptController?
    private var link: CADisplayLink?
    private let handle: FileHandle?
    private let start = CACurrentMediaTime()

    init(owner: ChatTranscriptController) {
        self.owner = owner
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("kbd-trace.txt")
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        guard owner.view.window != nil else { return }
        let line = String(format: "t=%.4f ", link.targetTimestamp - start) + "mode=\(owner.placement == .owned ? "pushed" : "tab") " + owner.traceLine() + "\n"
        handle?.write(Data(line.utf8))
    }

    static func keyboardTop(in window: UIWindow?) -> CGFloat? {
        MobileKeyboardProbe().drawnTop(in: window) ?? window?.bounds.maxY
    }

    static func onScreen(_ view: UIView, in window: UIView) -> CGRect {
        MobileKeyboardProbe().onScreen(view, in: window)
    }

    /// The composer's glass card: the widest glass view in the window.
    static func composerCard(in window: UIWindow) -> UIView? {
        var best: UIView?
        func walk(_ v: UIView) {
            if v.bounds.width > 300, v.bounds.height < 400, NSStringFromClass(type(of: v)).contains("Glass") {
                if best == nil || v.bounds.width > best!.bounds.width { best = v }
            }
            for sub in v.subviews { walk(sub) }
        }
        walk(window)
        return best
    }

    static func navigationBar(in window: UIWindow?) -> UIView? {
        guard let window else { return nil }
        return find(in: window) { $0 is UINavigationBar && !$0.isHidden && $0.window != nil && $0.frame.height > 0 }
    }

    private static func find(in view: UIView, where match: (UIView) -> Bool) -> UIView? {
        MobileKeyboardProbe().find(in: view, where: match)
    }
}
#endif
#endif

#if os(iOS)
/// Clear at the stack's top, then solid to the page's bottom (`bottomFade`). The top is the
/// system's edge (`TopBarEdgeShelf`).
@MainActor
private final class EdgeFadeView: UIView {
    private static let tail: CGFloat = 18
    private let edge: UIRectEdge

    override class var layerClass: AnyClass { CAGradientLayer.self }

    private var gradient: CAGradientLayer { layer as! CAGradientLayer }

    init(edge: UIRectEdge) {
        self.edge = edge
        super.init(frame: .zero)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: EdgeFadeView, _: UITraitCollection) in
            view.updateColors()
        }
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = max(bounds.height, 1)
        let turn = edge == .bottom ? min(bounds.height, Self.tail) / height : max(0, bounds.height - Self.tail) / height
        gradient.locations = [0, NSNumber(value: Double(turn)), 1]
    }

    /// The chat look's ground while the chat follows the Mac (``CmuxMobileChatLook/groundColor``).
    var ground: UIColor? {
        didSet { if ground != oldValue { updateColors() } }
    }

    private func updateColors() {
        let color = (ground ?? UIColor(Color.cmuxMobileBackground)).resolvedColor(with: traitCollection)
        let solid = color.cgColor, clear = color.withAlphaComponent(0).cgColor
        gradient.colors = edge == .bottom ? [clear, solid, solid] : [solid, solid, clear]
    }
}
#endif
