#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit
import WebKit

/// Engine E's transcript: the Mac's chat page in a web view (``EngineEWebHost``) under the app's own header,
/// composer, jump button and keyboard.
///
/// The keyboard moves the web view, never resizes it: the web view is as tall as this view and its bottom
/// rides the composer stack's bottom (pinned to the keyboard layout guide), so UIKit carries the page inside the
/// keyboard's own animation frame by frame and the page lays nothing out for it. The newest row stays on the
/// composer and the top of the page is what the keyboard covers, as the current engine does. The room the
/// composer takes at the page's bottom (`--cmux-phone-dock`) and the header's at its top go to the page as
/// insets; the page's own transcript scroller is a native UIScrollView (WebKit's), so momentum and rubber band
/// are UIKit's.
@MainActor
final class EngineEController: UIViewController, ChatTranscriptScrolling, ChatBenchProbe, UIGestureRecognizerDelegate {
    let placement: ChatDockPlacement
    let surface: AgentChatSurface
    private(set) var store: AgentChatStore
    var topInset: CGFloat? { didSet { if oldValue != topInset { view.setNeedsLayout() } } }
    var onUserScroll: ((CGFloat) -> Void)?

    private let host: EngineEWebHost
    private var webView: WKWebView { host.webView }
    private let emptyHost: UIHostingController<AnyView>
    private var dockHost: UIHostingController<AnyView>?
    private var dockContainer: PassthroughView?
    private var jumpHost: UIHostingController<AnyView>?
    private let dockGuide = UILayoutGuide()
    private let openArea = UILayoutGuide()
    private var openAreaTop: NSLayoutConstraint?
    private var dockHeight: NSLayoutConstraint?
    private var externalRest: NSLayoutConstraint?
    private var externalRestMax: NSLayoutConstraint?
    private var keyboardPin: NSLayoutConstraint?
    /// The web view's bottom below the stack's top: the page's bottom room less the gap over the stack, so the
    /// page's newest row rests on the stack wherever the stack is (the keyboard, a growing draft) with no
    /// message to the page; at rest the web view's bottom is the view's.
    private var webBottom: NSLayoutConstraint?
    private var stackHeight: CGFloat = 96
    private var restGap: CGFloat = 0
    /// The stack's height at rest (keyboard down, composer not focused, settled): the page's room is cut to it.
    /// A focused composer's growth and the keyboard move the web view instead (lockstep in the same frame).
    private var restStack: CGFloat?
    private var restSettle: Task<Void, Never>?
    /// The page's insets as last sent (CSS px = points).
    private var sentTop: CGFloat = -1
    private var sentDock: CGFloat = -1
    private var jumpVisibility: JumpToBottomVisibility
    private var place = EngineEPlace(atLatest: true, position: 1, scrollTop: 0, range: 0)
    /// Where the bench's moves sent the page's scroller before the page reported its place (no child scroll
    /// view to move directly): successive moves in one turn add up and stop at an end.
    private var benchScrollTop: CGFloat?
    /// The page's transcript scroller as UIKit draws it (WebKit's child scroll view), once found.
    private weak var childScroll: UIScrollView?
    private var lastChildOffset: CGFloat?
    private var drawnRows: EngineEDrawnRows?
    private var childWatch: CADisplayLink?
    private let tap = UITapGestureRecognizer()
    private var appliedTraits: (dark: Bool, scale: Double, reduceMotion: Bool)?

    static let dockGap: CGFloat = 8
    static let contentGap: CGFloat = 8
    static let dockHostHeight: CGFloat = 640
    static let jumpHostSize: CGFloat = 44

    init(placement: ChatDockPlacement, surface: AgentChatSurface, store: AgentChatStore, host: EngineEWebHost,
         empty: AnyView, dock: AnyView?, jump: AnyView) {
        self.placement = placement
        self.surface = surface
        self.store = store
        self.host = host
        emptyHost = UIHostingController(rootView: empty)
        if let dock {
            dockHost = UIHostingController(rootView: AnyView(
                ProposedWidthLayout { dock }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)))
        }
        jumpHost = UIHostingController(rootView: jump)
        jumpVisibility = JumpToBottomVisibility(isShown: surface.showJump)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    isolated deinit {
        childWatch?.invalidate()
        ChatBench.detach(self)
        if surface.scroller === self { surface.scroller = nil }
        // The next chat on engine E opens on a page that is loaded already.
        EngineEPool.warm(after: .seconds(1))
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .cmuxMobileBackground
        view.keyboardLayoutGuide.followsUndockedKeyboard = false
        view.keyboardLayoutGuide.usesBottomSafeArea = false
        view.addLayoutGuide(dockGuide)
        view.addLayoutGuide(openArea)

        webView.translatesAutoresizingMaskIntoConstraints = false
        revealed = host.painted
        webView.alpha = 0
        view.addSubview(webView)
        let bottom = webView.bottomAnchor.constraint(equalTo: dockGuide.topAnchor)
        webBottom = bottom
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.heightAnchor.constraint(equalTo: view.heightAnchor),
            bottom,
        ])
        // A tap on the transcript while the composer is focused lowers the keyboard (Safari's page tap);
        // the tap still reaches the page (a link, a disclosure).
        tap.addTarget(self, action: #selector(transcriptTapped(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        webView.addGestureRecognizer(tap)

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
            dockGuide.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            dockGuide.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            openTop,
            openArea.bottomAnchor.constraint(equalTo: dockGuide.topAnchor),
            openArea.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            openArea.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            emptyHost.view.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyHost.view.centerYAnchor.constraint(equalTo: openArea.centerYAnchor),
            emptyHost.view.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -40),
        ])
        // Above a docked keyboard: the stack's bottom rides the keyboard layout guide (the guide's top is the
        // view's bottom while the keyboard is down).
        let pin = dockGuide.bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor, constant: -Self.dockGap)
        pin.isActive = true
        keyboardPin = pin

        switch placement {
        case .owned:
            if let hosted = dockHost?.view {
                // A tall, clear host whose bottom rides the keyboard; the stack grows inside it on its own
                // (SwiftUI) animation and touches above it reach the page (PassthroughView).
                let dock = PassthroughView()
                dock.translatesAutoresizingMaskIntoConstraints = false
                dock.addSubview(hosted)
                view.addSubview(dock)
                dockContainer = dock
                dock.interactiveHeight = stackHeight
                let height = dockGuide.heightAnchor.constraint(equalToConstant: stackHeight)
                dockHeight = height
                let rest = dock.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -Self.dockGap)
                rest.priority = .defaultLow
                NSLayoutConstraint.activate([
                    hosted.topAnchor.constraint(equalTo: dock.topAnchor),
                    hosted.bottomAnchor.constraint(equalTo: dock.bottomAnchor),
                    hosted.leadingAnchor.constraint(equalTo: dock.leadingAnchor),
                    hosted.trailingAnchor.constraint(equalTo: dock.trailingAnchor),
                    dock.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                    dock.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                    dock.heightAnchor.constraint(equalToConstant: Self.dockHostHeight),
                    dock.bottomAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -Self.dockGap),
                    rest,
                    height,
                    dockGuide.bottomAnchor.constraint(equalTo: dock.bottomAnchor),
                ])
            }
        case .external:
            let height = dockGuide.heightAnchor.constraint(equalToConstant: stackHeight)
            dockHeight = height
            let restMax = dockGuide.bottomAnchor.constraint(lessThanOrEqualTo: view.topAnchor, constant: 0)
            let rest = dockGuide.bottomAnchor.constraint(equalTo: view.topAnchor, constant: 0)
            rest.priority = .defaultLow
            externalRest = rest
            externalRestMax = restMax
            NSLayoutConstraint.activate([height, restMax, rest])
        }

        if let jump = jumpHost?.view {
            view.addSubview(jump)
            jump.isUserInteractionEnabled = surface.showJump
            NSLayoutConstraint.activate([
                jump.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                jump.bottomAnchor.constraint(equalTo: dockGuide.topAnchor, constant: -8),
                jump.widthAnchor.constraint(equalToConstant: Self.jumpHostSize),
                jump.heightAnchor.constraint(equalToConstant: Self.jumpHostSize),
            ])
        }
        for host in [emptyHost] + [dockHost, jumpHost].compactMap({ $0 }) { host.didMove(toParent: self) }

        host.onPlace = { [weak self] in self?.placeChanged($0) }
        host.onRows = { [weak self] in self?.drawnRows = $0 }
        host.onPainted = { [weak self] in self?.reveal() }
        host.openURL = { url in UIApplication.shared.open(url) }
        surface.scroller = self
        surface.stackHeightFrame = { [weak self] in self?.stackHeightChanged($0) }
        if let height = surface.drawnStackHeight { stackHeightChanged(height) }
        if placement == .external { externalMetricsChanged() }
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self]) { (controller: EngineEController, _: UITraitCollection) in
            controller.applyTraits()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(reduceMotionChanged),
                                               name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
        applyTraits()
        updateEmpty()
        // The page names the chat last, once its look and insets are in its seed: it attaches and draws once.
        host.claim(store, seed: seed())
        // A page that never reports its first frame still shows (an older bundle, a lost report).
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            self?.reveal()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        ChatBench.attach(self)
        watchChildScroll(true)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        watchChildScroll(false)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if view.bounds.width > 0, view.bounds.height > 0 { EngineEWebHost.lastSize = view.bounds.size }
        if placement == .external { externalMetricsChanged() }
        // The stack's resting gap to the view's bottom: the web view's bottom stays that far below the stack's,
        // so at rest it is the view's bottom and with the keyboard up it rides above it.
        let gap: CGFloat
        switch placement {
        case .owned: gap = view.safeAreaInsets.bottom + Self.dockGap
        case .external: gap = max(0, view.bounds.height - (externalRest?.constant ?? view.bounds.height))
        }
        if abs(gap - restGap) > 0.5 { restGap = gap }
        noteRestStack()
        let top = headerBottom
        if openAreaTop?.constant != top { openAreaTop?.constant = top }
        let padding = max(0, dockGuide.layoutFrame.height + Self.dockGap)
        if abs(view.keyboardLayoutGuide.keyboardDismissPadding - padding) > 0.5 {
            view.keyboardLayoutGuide.keyboardDismissPadding = padding
        }
        sendInsets()
    }

    // MARK: Chat

    func update(store: AgentChatStore) {
        guard store !== self.store else { return updateEmpty() }
        self.store = store
        host.claim(store, seed: seed())
        updateEmpty()
    }

    private func updateEmpty() {
        let empty = !store.hasTurns
        emptyHost.view.isHidden = !empty
        if empty, surface.showJump { setJump(false) }
        // A chat with no turns shows the app's own empty state; the page shows once it has rows to draw.
        let shown = !empty && revealed
        if (webView.alpha == 1) != shown { webView.alpha = shown ? 1 : 0 }
    }

    /// The page drew its first chat frame (or the wait for its report ran out).
    private var revealed = false

    private func reveal() {
        guard !revealed else { return }
        revealed = true
        updateEmpty()
    }

    // MARK: Insets

    /// The header's bottom in this view: the navigation bar (pushed chat) or the tab's status bar inset.
    private var headerBottom: CGFloat {
        var top = max(topInset ?? 0, view.safeAreaInsets.top)
        if let window = view.window {
            top = max(top, view.convert(CGPoint(x: 0, y: window.safeAreaInsets.top), from: window).y)
        }
        if placement == .owned, let navigation = navigationController, !navigation.isNavigationBarHidden {
            let bar = navigation.navigationBar
            top = max(top, view.convert(bar.bounds, from: bar).maxY)
        }
        return max(0, top)
    }

    /// The room the native stack takes at the page's bottom: its resting gap, its resting height and the gap
    /// over it.
    private var dockRoom: CGFloat { restGap + (restStack ?? stackHeight) + Self.contentGap }

    private func sendInsets() {
        // The header's room only: with the keyboard up the page's top rides under the header (the newest row
        // stays on the composer), and changing the page's top inset then would move a scrolled-up reader's rows.
        let top = headerBottom.rounded()
        let dock = dockRoom.rounded()
        // The web view's bottom sits the room (less the gap over the stack) under the stack's top.
        let below = dock - Self.contentGap
        if let webBottom, abs(webBottom.constant - below) > 0.25 { webBottom.constant = below }
        guard top != sentTop || dock != sentDock else { return }
        sentTop = top
        sentDock = dock
        host.updateSeed(["top": top, "dock": dock])
    }

    private func seed() -> EngineEJSON {
        let traits = traitCollection
        return [
            "theme": EngineETheme.json(traits),
            "textScale": EngineETheme.textScale(traits),
            "top": headerBottom.rounded(),
            "dock": dockRoom.rounded(),
            "bench": ChatBenchRecording.isOn,
        ]
    }

    private func applyTraits() {
        let traits = traitCollection
        let now = (traits.userInterfaceStyle == .dark, EngineETheme.textScale(traits), UIAccessibility.isReduceMotionEnabled)
        if let applied = appliedTraits, applied == now { return }
        let first = appliedTraits == nil
        appliedTraits = now
        let background = UIColor.cmuxMobileBackground.resolvedColor(with: traits)
        webView.backgroundColor = background
        webView.underPageBackgroundColor = background
        guard !first else { return }
        host.updateSeed(["theme": EngineETheme.json(traits), "textScale": now.1])
    }

    @objc private func reduceMotionChanged() {
        applyTraits()
    }

    /// The stack's height as SwiftUI draws it this frame (`AgentChatBottomStack`): the guide and the page's room
    /// follow it in the same frame.
    private func stackHeightChanged(_ height: CGFloat) {
        guard abs(stackHeight - height) > 0.01 else { return }
        stackHeight = height
        dockContainer?.interactiveHeight = height
        dockHeight?.constant = height
        view.setNeedsLayout()
        noteRestStack()
    }

    /// The keyboard is down and the composer is not being typed in: the stack's height is its resting one.
    private var stackAtRest: Bool {
        !surface.composerFocused && view.keyboardLayoutGuide.layoutFrame.minY >= view.bounds.maxY - 1
    }

    /// Takes the stack's height as its resting one: at once before the page shows (its first frame has the
    /// room), else once the stack has kept it a moment (a fold or the keyboard's drop plays first). The page's
    /// room then changes with the web view's place in one step.
    private func noteRestStack() {
        guard stackAtRest else {
            restSettle?.cancel()
            restSettle = nil
            return sendInsets()
        }
        if restStack == nil || !revealed {
            restStack = stackHeight
            return sendInsets()
        }
        guard abs((restStack ?? 0) - stackHeight) > 0.5 else { return sendInsets() }
        restSettle?.cancel()
        restSettle = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled, self.stackAtRest else { return }
            self.restSettle = nil
            self.restStack = self.stackHeight
            self.sendInsets()
        }
    }

    /// The external stack's place from the surface (a workspace tab's accessory draws it): its resting bottom
    /// in this view, and its height.
    private func externalMetricsChanged() {
        guard placement == .external, isViewLoaded else { return }
        if let maxY = surface.stackMaxY, !surface.composerFocused, view.window != nil {
            let rest = view.convert(CGPoint(x: 0, y: maxY), from: nil).y
            if externalRest?.constant != rest {
                externalRest?.constant = rest
                externalRestMax?.constant = rest
                view.setNeedsLayout()
            }
        } else if externalRest?.constant == 0 {
            let stack = surface.placementStack
            let rest = view.bounds.height - stack.bottomGap
            externalRest?.constant = rest
            externalRestMax?.constant = rest
            if surface.drawnStackHeight == nil { stackHeightChanged(stack.height) }
        }
        if let height = surface.stackHeight, height > 0, surface.drawnStackHeight == nil { stackHeightChanged(height) }
    }

    func surfaceChanged() {
        if placement == .external { externalMetricsChanged() }
        jumpHost?.view.isUserInteractionEnabled = surface.showJump
    }

    // MARK: Reading place

    private func placeChanged(_ next: EngineEPlace) {
        let moved = next.scrollTop - place.scrollTop
        place = next
        benchScrollTop = nil
        if let scroll = childScroll, scroll.isTracking, abs(moved) > 0 { onUserScroll?(-moved) }
        let distance = max(0, next.range - next.scrollTop)
        surface.following = distance <= 80
        guard store.hasTurns else { return setJump(false) }
        let shown = jumpVisibility.update(offsetY: next.scrollTop, minOffsetY: 0, maxOffsetY: next.range,
                                          keyboardDragging: keyboardDragging)
        setJump(shown)
    }

    private func setJump(_ shown: Bool) {
        if !shown { jumpVisibility = JumpToBottomVisibility() }
        guard surface.showJump != shown else { return }
        withAnimation(.cmuxMobileSnap.unlessReduceMotion) { surface.showJump = shown }
        jumpHost?.view.isUserInteractionEnabled = shown
    }

    /// The finger is pulling a docked keyboard down from the transcript.
    private var keyboardDragging: Bool {
        guard let scroll = childScroll, scroll.isTracking else { return false }
        guard view.keyboardLayoutGuide.layoutFrame.minY < view.bounds.maxY - 1 else { return false }
        return scroll.panGestureRecognizer.location(in: view).y >= dockGuide.layoutFrame.minY
    }

    // MARK: The page's scroller

    /// WebKit draws an overflow scroller as its own UIScrollView in the web view; the transcript's is the
    /// tallest. Found once it exists (the page builds it after the chat attaches) and checked each frame for
    /// the bench and the keyboard's interactive dismissal.
    private func watchChildScroll(_ on: Bool) {
        if on, childWatch == nil {
            let link = CADisplayLink(target: EngineELinkTarget(self), selector: #selector(EngineELinkTarget.tick))
            link.add(to: .main, forMode: .common)
            childWatch = link
        } else if !on {
            childWatch?.invalidate()
            childWatch = nil
        }
    }

    fileprivate func tick() {
        if childScroll?.window == nil { childScroll = Self.findChildScroll(in: webView) }
        guard let scroll = childScroll else { return }
        if scroll.keyboardDismissMode != .interactive { scroll.keyboardDismissMode = .interactive }
    }

    static func findChildScroll(in webView: WKWebView) -> UIScrollView? {
        var best: UIScrollView?
        var stack: [UIView] = [webView.scrollView]
        while let next = stack.popLast() {
            for sub in next.subviews {
                if let scroll = sub as? UIScrollView, scroll !== webView.scrollView,
                   scroll.bounds.height > (best?.bounds.height ?? 120) {
                    best = scroll
                }
                stack.append(sub)
            }
        }
        return best
    }

    // MARK: ChatTranscriptScrolling

    func scrollTranscript(toTop: Bool, animated: Bool) {
        surface.following = !toTop
        if let scroll = childScroll { _ = scroll.haltScrollMomentum() }
        let motion = animated && !UIAccessibility.isReduceMotionEnabled
        host.evaluate(toTop ? "window.cmuxPhoneHost?.scrollToTop(\(motion))" : "window.cmuxPhoneHost?.scrollToLatest(\(motion))")
        if !toTop { setJump(false) }
    }

    /// Find in Chat's matches are the native rows' (`AgentChatFind` keys): the page draws its own rows, so
    /// engine E has no row to bring under the bar yet (a known gap of v1).
    func scrollTranscript(toContentY y: CGFloat, animated: Bool) {}
    func revealFindBlock(_ findBlock: String, position: Double, animated: Bool) {}
    func readingTurn(among turnIDs: [String]) -> (index: Int, aboveTop: Bool)? { nil }

    // MARK: Keyboard and taps

    @objc private func transcriptTapped(_ tap: UITapGestureRecognizer) {
        guard tap.state == .ended, surface.composerFocused else { return }
        surface.composerFocused = false
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    // MARK: ChatBenchProbe

    /// The bench moves the page's scroller itself (``benchScroll(by:)``): WebKit's child scroll view is UIKit's,
    /// but it is not the engine's to lend out by offset alone.
    var benchScrollView: UIScrollView? { nil }

    /// The chat's own view (the web view is hidden until the page paints): the bench measures the attached chat
    /// that covers the window's centre, so the tab pager's neighbour chats are skipped.
    var benchView: UIView? { viewIfLoaded }

    func benchVisibleRows(in window: UIWindow) -> [ChatBenchRow] {
        guard let drawn = drawnRows else { return [] }
        let origin = ChatBenchRows.drawnFrame(webView, in: window).origin
        // Rows were read at the page's last frame; the UI process may have scrolled since (a finger, a coast).
        let shift = childScroll.map { drawn.scrollTop - $0.contentOffset.y } ?? 0
        return drawn.rows.map { row in
            ChatBenchRow(id: row.id, frame: row.frame.offsetBy(dx: origin.x, dy: origin.y + shift))
        }
    }

    func benchScroll(by dy: CGFloat) -> CGFloat {
        guard let scroll = childScroll else {
            let from = benchScrollTop ?? place.scrollTop
            let to = min(max(from + dy, 0), place.range)
            guard to != from else { return 0 }
            benchScrollTop = to
            host.evaluate("window.cmuxPhoneHost?.scrollBy(\(Double(to - from)))")
            return to - from
        }
        let top = -scroll.adjustedContentInset.top
        let bottom = max(top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
        let from = scroll.contentOffset.y
        let to = min(max(from + dy, top), bottom)
        scroll.contentOffset.y = to
        return to - from
    }

    var benchPosition: CGFloat {
        guard let scroll = childScroll else { return place.position }
        let range = scroll.contentSize.height - scroll.bounds.height
        return range < 1 ? 1 : min(1, max(0, scroll.contentOffset.y / range))
    }

    var benchIsUserMoving: Bool {
        guard let scroll = childScroll else { return false }
        return scroll.isTracking || scroll.isDecelerating || scroll.isDragging
    }
}

/// Breaks the display link's retain of the controller.
@MainActor
private final class EngineELinkTarget: NSObject {
    weak var owner: EngineEController?
    init(_ owner: EngineEController) { self.owner = owner }
    @objc func tick() { owner?.tick() }
}

/// Whether the chat engines bench records this launch (the page then posts its drawn rows every frame).
enum ChatBenchRecording {
    static let isOn: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH"] == "1"
        #else
        false
        #endif
    }()
}

/// Engine E in SwiftUI: the controller for the chat's store and surface.
struct EngineETranscript: UIViewControllerRepresentable {
    let context: ChatEngineContext

    func makeUIViewController(context: Context) -> UIViewController {
        let chat = self.context
        let traits = UITraitCollection.current
        guard let host = EngineEPool.take(seed: [
            "theme": EngineETheme.json(traits), "textScale": EngineETheme.textScale(traits),
            "bench": ChatBenchRecording.isOn,
        ]) else { return UIViewController() }
        return EngineEController(placement: chat.placement, surface: chat.surface, store: chat.store, host: host,
                                 empty: chat.empty, dock: chat.dock, jump: chat.jump)
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        guard let controller = controller as? EngineEController else { return }
        controller.topInset = self.context.topInset
        controller.onUserScroll = self.context.onUserScroll
        // Read here so SwiftUI calls update when they change.
        _ = (self.context.surface.stackHeight, self.context.surface.stackMaxY, self.context.surface.composerFocused,
             self.context.surface.showJump, self.context.store.hasTurns)
        controller.update(store: self.context.store)
        controller.surfaceChanged()
    }
}
#endif
