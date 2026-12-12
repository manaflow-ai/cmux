import AppKit
import CmuxNextDesign

/// The fork's in-tree page calls (fork API 39, `include/cef_cmux.h` "In-tree pages"), resolved as optional shim
/// symbols: nil on an older engine, where the mode stays inert (``InTreePages/engineResolved(_:)``). Every name the
/// app uses lives here, so a rename touches one place.
struct CEFInTreeCalls {
    /// The shim's symbol names.
    nonisolated enum Symbol {
        static let setInTreeHosting = "cmux_shim_browser_set_in_tree_hosting"
        static let contentView = "cmux_shim_browser_in_tree_content_view"
        static let widgetDrawing = "cmux_shim_browser_in_tree_widget_drawing"
        static let drawNow = "cmux_shim_browser_in_tree_draw_now"
    }

    /// The first fork API with the in-tree calls.
    nonisolated static let forkAPI: Int32 = 39
    /// The first fork API with ``drawNow``.
    nonisolated static let drawNowForkAPI: Int32 = 40

    /// Puts the page into `container` (its `WebContentsViewCocoa` as the container's bottom subview) and returns the
    /// page's view; nil when the fork refused. A nil container ends it.
    let setInTreeHosting: (_ browser: Int32, _ container: NSView?) -> NSView?
    /// The current main-frame `RenderWidgetHostViewCocoa`; it changes with the renderer, so it is read each time.
    let contentView: (_ browser: Int32) -> NSView?
    /// 0: the headless widget's compositor is stopped; 1: it still draws; -1: not in tree.
    let widgetDrawing: (_ browser: Int32) -> Int32
    /// The window resize fence (``CEFLayerHosting/Fork/resizeFence``), nil when the engine lacks it.
    let resizeFence: ((_ browser: Int32, _ port: mach_port_t, _ timeoutMs: Int32,
                       _ done: @escaping @MainActor (Bool) -> Void) -> Bool)?
    /// Fork API 40 (``drawNowForkAPI``, `cmux_browser_in_tree_draw_now`): after a layout gave the page a new size, its
    /// compositor's frame at that size starts now instead of at its next BeginFrame. Never waits: 1 it began one, 0 it
    /// declined (a frame unacked, nothing to commit), -1 not in tree. Nil below fork API 40.
    let drawNow: ((_ browser: Int32) -> Int32)?

    init(setInTreeHosting: @escaping (_ browser: Int32, _ container: NSView?) -> NSView?,
         contentView: @escaping (_ browser: Int32) -> NSView?,
         widgetDrawing: @escaping (_ browser: Int32) -> Int32 = { _ in 0 },
         resizeFence: ((_ browser: Int32, _ port: mach_port_t, _ timeoutMs: Int32,
                        _ done: @escaping @MainActor (Bool) -> Void) -> Bool)? = nil,
         drawNow: ((_ browser: Int32) -> Int32)? = nil) {
        self.setInTreeHosting = setInTreeHosting
        self.contentView = contentView
        self.widgetDrawing = widgetDrawing
        self.resizeFence = resizeFence
        self.drawNow = drawNow
    }

    /// The shim's calls; nil without a shim, below fork API 39, or when a symbol is missing.
    init?(shim: CEFShimLibrary?, apiVersion: Int32) {
        guard Self.support(shim: shim, apiVersion: apiVersion) == .supported, let shim,
              let set = shim.browserSetInTreeHosting, let view = shim.browserInTreeContentView else { return nil }
        let drawing = shim.browserInTreeWidgetDrawing
        setInTreeHosting = { browser, container in
            set(browser, container.map { Unmanaged.passUnretained($0).toOpaque() })
                .map { Unmanaged<NSView>.fromOpaque($0).takeUnretainedValue() }
        }
        contentView = { browser in view(browser).map { Unmanaged<NSView>.fromOpaque($0).takeUnretainedValue() } }
        widgetDrawing = { browser in drawing?(browser) ?? -1 }
        resizeFence = CEFLayerHosting.Fork(shim: shim, apiVersion: apiVersion)?.resizeFence
        drawNow = apiVersion >= Self.drawNowForkAPI ? shim.browserInTreeDrawNow.map { call in { call($0) } } : nil
    }

    /// Whether an engine can host pages in the tree, and why not.
    static func support(shim: CEFShimLibrary?, apiVersion: Int32) -> InTreePages.Engine {
        guard let shim else { return .unsupported("no engine") }
        guard apiVersion >= forkAPI else { return .unsupported("fork API \(apiVersion) < \(forkAPI)") }
        guard shim.browserSetInTreeHosting != nil, shim.browserInTreeContentView != nil else {
            return .unsupported("shim lacks \(Symbol.setInTreeHosting)")
        }
        return .supported
    }
}

/// In-tree hosting of the page over one ``CEFHostView`` (fork API 39): the page's own view is a subview of the host,
/// in the cmux window, and draws itself. Its page window is headless; no layer hosting, detached hosting or resize
/// sync runs for it.
///
/// Like ``CEFLayerHosting``, a new page window's request runs at the end of the run-loop turn (the fork has no page
/// window inside Chromium's creation stack), and a refusal retries once, at the next show or the end of the next turn,
/// whichever comes first. A second refusal hands the
/// page back to layer hosting (`fallBack`), so a page never shows blank.
///
/// Tests drive it through ``CEFInTreeCalls`` and the `schedule` seam, without Chromium.
final class CEFInTreeHosting {
    /// Explicit hosting lifecycle state (replaces the implicit bool/optional cluster).
    enum Phase: CustomStringConvertible {
        case disabled, idle
        case scheduled(browser: Int32, calls: CEFInTreeCalls)
        case retryArmed(browser: Int32, calls: CEFInTreeCalls)
        case attached(browser: Int32, calls: CEFInTreeCalls, page: NSView)
        case fellBack(browser: Int32)
        nonisolated var description: String {
            switch self {
            case .disabled: "disabled"
            case .idle: "idle"
            case .scheduled: "scheduled"
            case .retryArmed: "retryArmed"
            case .attached: "attached"
            case .fellBack: "fellBack"
            }
        }
    }

    weak var view: CEFHostView?
    /// The page container, made on the first request and kept for the host's life.
    private(set) var container: CEFInTreePageView?
    private(set) var phase: Phase = .idle { didSet { if page == nil { container?.cover(nil) } } }
    /// Accessibility / diagnostic label for the current lifecycle phase.
    var phaseLabel: String { phase.description }
    /// Requests the fork refused (`debug.cef` `tracker.in_tree_refused`).
    private(set) var refusals = 0
    /// Runs a block at the end of this run-loop turn (`CEFLayerHosting.atEndOfTurn`); tests override it.
    var schedule: CEFLayerHosting.Scheduler
    private let resizeFences: CEFResizeFences
    /// The page goes back to layer hosting after a second refusal.
    var fallBack: (() -> Void)?
    /// Whether this host's pages may go in the tree; setting false transitions to `.disabled` (keeps layer hosting).
    var isAllowed: Bool {
        get { if case .disabled = phase { false } else { true } }
        set { if !newValue { end(to: .disabled) } else if case .disabled = phase { phase = .idle } }
    }
    /// The page's view entered or uncovered in the container: retries `visibleTab?.grantPendingFocusIfShown()`.
    var onAttached: (() -> Void)?
    /// Suppresses `didAddSubview` callbacks while `setInTreeHosting` is updating `phase`.
    var isUpdatingPage = false

    init(schedule: @escaping CEFLayerHosting.Scheduler = { CEFLayerHosting.atEndOfTurn($0) },
         resizeFences: CEFResizeFences? = nil) {
        self.schedule = schedule
        self.resizeFences = resizeFences ?? CEFRuntime.shared.resizeFences
    }

    /// A new page window over the view; `calls` nil: the engine has no in-tree calls.
    /// - Returns: Whether in-tree hosting owns this page window (the caller then gives layer hosting no fork).
    @discardableResult
    func pageWindowCreated(browser: Int32, calls: CEFInTreeCalls?) -> Bool {
        end()
        guard let calls, isAllowed, InTreePages.shared.isActive else { return false }
        phase = .scheduled(browser: browser, calls: calls)
        schedule { [weak self] in
            guard let self, case .scheduled(let browser, let calls) = self.phase else { return }
            self.attach(browser: browser, calls: calls, retry: false)
        }
        return true
    }

    /// A tab of the page window shows: an armed retry runs; a page whose content view left the container is put back.
    func pageShown(browser: Int32) { // perf-hot: 10ms tab-switch (every Chromium tab show)
        let wasCovered = container?.isHidden == true
        container?.cover(nil)
        switch phase {
        case .disabled, .idle, .fellBack:
            if wasCovered { onAttached?() }
        case .scheduled(_, let calls):
            phase = .scheduled(browser: browser, calls: calls)
        case .retryArmed(_, let calls):
            attach(browser: browser, calls: calls, retry: true)
        case .attached(let shownBefore, let calls, var page):
            guard let container else { phase = .attached(browser: browser, calls: calls, page: page); return }
            var pageChanged = false
            if browser != shownBefore, !page.isDescendant(of: container), let shown = callSetInTree(calls, browser: browser, container: container) {
                page = shown; pageChanged = true
            }
            phase = .attached(browser: browser, calls: calls, page: page)
            let content = calls.contentView(browser)
            if let content { CEFInTreePageView.quietPageLayers(of: content) }
            if let content, !content.isDescendant(of: container) { return attach(browser: browser, calls: calls, retry: true) }
            if wasCovered || pageChanged || content?.isDescendant(of: container) == true { onAttached?() }
        }
    }

    /// The page window's tabs changed; a live one names the window from now on.
    func windowBrowsersChanged(_ browsers: [Int32]) {
        guard let current = browser, !browsers.contains(current) else { return }
        guard let next = browsers.first else { phase = isAllowed ? .idle : .disabled; return } // tab may have moved windows; never tear down destination
        switch phase {
        case .scheduled(_, let c): phase = .scheduled(browser: next, calls: c)
        case .retryArmed(_, let c): phase = .retryArmed(browser: next, calls: c)
        case .attached(_, let c, let p): phase = .attached(browser: next, calls: c, page: p)
        case .fellBack: phase = .fellBack(browser: next)
        case .disabled, .idle: break
        }
    }

    /// The host view goes away or its page window closed: the page leaves the tree.
    func stop() { end() }

    private func end(to target: Phase? = nil) {
        if case .attached(let browser, let calls, _) = phase {
            _ = callSetInTree(calls, browser: browser, container: nil)
        }
        phase = target ?? (isAllowed ? .idle : .disabled)
    }

    /// Runs `body` with Core Animation's implicit actions off in this thread's current transaction, then puts the
    /// setting back. No transaction of its own, so nothing commits before the run-loop turn's own commit. For this
    /// hosting's fork calls that move the page's views (``CEFInTreePageView/quietActionKeys``) and, with `active`,
    /// ``movingPage(_:)``.
    @discardableResult
    static func withoutImplicitActions<T>(if active: Bool = true, _ body: () throws -> T) rethrows -> T {
        guard active else { return try body() }
        let was = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(was) }
        return try body()
    }

    /// Runs `body`, a call that makes one of this host's tabs Chromium's active tab (`tab_activate`, each of
    /// `CEFPaneHost`'s), with implicit actions off while the page is in tree: Chromium's activation runs the fork's
    /// adoption inside it (`-inTreeAdopt` moves the incoming page's views into this host), and an implicit action faded
    /// the page in at every tab show. A tab that joins with activate (`tab_add`) or moves in (`tab_move_to_window`) is
    /// adopted inside that call, unwrapped (cmux's own attach runs inside `tab_add`): the container's insertion and the
    /// page's actions map cover it. In tree off, `body` runs as before.
    @discardableResult
    func movingPage<T>(_ body: () throws -> T) rethrows -> T {
        try Self.withoutImplicitActions(if: isInTree, body)
    }

    private func attach(browser: Int32, calls: CEFInTreeCalls, retry: Bool) {
        guard let view else { phase = isAllowed ? .idle : .disabled; return }
        let container = self.container ?? makeContainer(in: view)
        if let page = callSetInTree(calls, browser: browser, container: container) {
            phase = .attached(browser: browser, calls: calls, page: page)
            CEFHostView.trackerStats.inTreeAttaches += 1
            onAttached?()
            return
        }
        refusals += 1; CEFHostView.trackerStats.inTreeRefused += 1
        if retry {
            phase = .fellBack(browser: browser)
            fallBack?()
        } else {
            phase = .retryArmed(browser: browser, calls: calls)
            schedule { [weak self] in
                guard let self, case .retryArmed(let browser, let calls) = self.phase else { return }
                self.attach(browser: browser, calls: calls, retry: true)
            }
        }
    }

    private func makeContainer(in view: CEFHostView) -> CEFInTreePageView {
        let made = CEFInTreePageView(frame: CEFInTreePageView.wholePointFrame(in: view.bounds, flipped: view.isFlipped))
        made.census = { [weak self, weak made] in
            guard let self, let made else { return (false, -1) }
            let content = self.contentView
            return (content != nil && content?.window === made.window, Int(self.widgetDrawing ?? -1))
        }
        made.hole = view.layerHosting.pageHole
        made.onSubviewShown = { [weak self] in self?.handleSubviewShown() }
        made.onUncoveredByRemoval = { [weak self] in self?.scheduleFocusRetry() }
        // Below every other subview of the host (the tracker's probe), as the hosted page was.
        view.addSubview(made, positioned: .below, relativeTo: nil)
        container = made
        return made
    }

    /// The page's current main-frame view (re-read each time: it changes with the renderer).
    var contentView: NSView? {
        guard page != nil, let browser else { return nil }
        return calls?.contentView(browser)
    }

    /// `cmux_browser_in_tree_widget_drawing`; nil while not in tree.
    var widgetDrawing: Int32? {
        guard page != nil, let browser else { return nil }
        return calls?.widgetDrawing(browser)
    }

    /// The window's size when this page last resized (``pageViewResized()``): a resize with the window at another size
    /// is a resize of the window itself.
    private var windowSizeAtLastResize: CGSize?

    /// The host view took a new size in this turn: the page's compositor resized in that layout, and the page joins the
    /// window's resize fence for this turn with the wait ``fenceTimeoutMs(windowResized:fullScreenTransition:refreshMs:)``
    /// gives, so the render server shows the window's commit with the page's first frame at the new size. The main thread
    /// waits for nothing; a miss shows the last frame, pinned top-left and clipped by the container.
    ///
    /// Chrome's rule (`NativeWidgetNSWindowBridge::ShouldWaitInPreCommit`): its window's commit waits for a compositor
    /// frame only while the window's content size differs from its last frame's, and never in a full screen transition
    /// ("no need for updates during such transition", crbug.com/875707). A resize inside the window (a divider drag, a
    /// pane spring) never waits: Chrome's `DelegatedFrameHost` embeds the new surface with a zero deadline and shows the
    /// last frame until it comes. Before this every resize joined: each divider drag frame held the window's commit for
    /// every page's frame (the user's recording: the window at about 28 of 60 frames a second, defects.md 8), and the
    /// full screen transitions held theirs (defects.md 5, 6).
    ///
    /// Then the page's frame at the new size starts in this step (``drawNow(browser:)``), after any fence join, so the
    /// frame a fence waits for is the one the call starts.
    func pageViewResized() { // perf-hot: 0.05ms cef-geometry (each in-tree page, each motion frame)
        // The page's drawing layer follows its view exactly in the fork (cef#48 one window, `cmux_in_tree_display`).
        guard page != nil, let browser else { return }
        joinResizeFence(browser: browser)
        drawNow(browser: browser)
    }

    /// The window resize fence's join for this page's resize (``pageViewResized()``); off unless `CMUX_CEF_RESIZE_FENCE=1`.
    private func joinResizeFence(browser: Int32) {
        guard let fence = calls?.resizeFence, let view, let window = view.window,
              let layer = view.layer else { return }
        let windowSize = window.frame.size
        let windowResized = windowSizeAtLastResize.map { $0 != windowSize } ?? false
        windowSizeAtLastResize = windowSize
        let refreshMs = (NSScreen.screens.map(\.minimumRefreshInterval).min() ?? 1.0 / 60) * 1_000
        guard let wait = Self.fenceTimeoutMs(windowResized: windowResized || window.inLiveResize,
                                             fullScreenTransition: Motion.isFullScreenTransitioning(window),
                                             refreshMs: refreshMs) else { return }
        let timeout = CEFLayerHosting.resizeFenceTimeoutOverrideMs > 0 ? CEFLayerHosting.resizeFenceTimeoutOverrideMs : wait
        resizeFences.join(window: window, layer: layer, timeoutMs: timeout, refreshMs: refreshMs) { port, done in
            fence(browser, port, timeout, done)
        }
    }

    /// Page catch-up lever 1 (fork API 40, ``CEFInTreeCalls/drawNow``): the step that gave the page its new size asks
    /// its compositor for the frame at that size now, in the step, instead of at the compositor's next BeginFrame,
    /// which waited behind the rest of a window step (the page 46 ms behind its pane at p50, 169 ms at p95, on the
    /// other Mac's window-edge drags). The fork's call never waits: its compositor is single-threaded on this thread
    /// (it declines any other), sends its frame to viz asynchronously, and declines (0) while a frame is unacked, so
    /// with the GPU process stopped one frame at most is in flight and every later step goes on at once. Nothing
    /// retries a declined call. The resize log's `draw_now` line has the call's time and result per page.
    private func drawNow(browser: Int32) { // perf-hot: 0.05ms cef-geometry (each in-tree page, each resize step)
        guard let draw = calls?.drawNow else { return }
        let start = DispatchTime.now().uptimeNanoseconds
        let result = draw(browser)
        let ms = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000
        ResizeStepTimes.note("draw_now", ms: ms, detail: " acted=\(result) browser=\(browser)")
    }

    /// How long a page resize holds the window's commit for the page's frame (``pageViewResized()``), in ms; nil holds
    /// nothing.
    /// - A full screen transition holds nothing: AppKit animates a snapshot, and Chrome's window waits for no frame in
    ///   it either (`ShouldWaitInPreCommit`, crbug.com/875707).
    /// - A resize of the window itself waits up to one display frame (at least 8 ms), as before: the window and the page
    ///   take the new size in one frame.
    /// - A resize inside the window (a divider drag, a pane spring) waits at most half a display frame
    ///   (``CEFResizeSyncDeadline/frameShare``, the layer-hosted pages' cap): a page that draws in time shows with its
    ///   pane, and a slow one shows its last frame, pinned top-left and clipped, instead of making the window miss its
    ///   frame. Measured on the other Mac (c76917cb, 120 fps recorder): no wait, 189 of 504 divider-drag frames a frame
    ///   stale; the full wait, 10 of 503 at the same frame count, but the user's heavy page dropped to about 28 of 60
    ///   frames a second with it (defects.md 8).
    nonisolated static func fenceTimeoutMs(windowResized: Bool, fullScreenTransition: Bool, refreshMs: Double) -> Int32? {
        if fullScreenTransition { return nil }
        if windowResized { return Int32(max(8, refreshMs.rounded(.up))) }
        return Int32(max(1, (refreshMs * CEFResizeSyncDeadline.frameShare).rounded(.down)))
    }

    /// Whether the page is in the tree and has its window's keyboard (``InTreePageFocus/holdsTheKeyboard(_:in:)``):
    /// Chromium's own ask to focus it is allowed then (`CEFTab.chromiumRequestsFocus`).
    var hasTheKeyboard: Bool {
        guard page != nil, let container, let window = container.window else { return false }
        return InTreePageFocus.holdsTheKeyboard(container, in: window)
    }

    /// cmux took the page's focus away (`CEFTab.setFocused(false)`, Chromium's `SetFocus(false)`): the page's view gives
    /// up its window's first responder too (CMUX-1256). In tree Chromium's focus follows that responder, and a page that
    /// kept it with its focus gone never got it back: a grant finds the view holding the keyboard and skips
    /// (``viewHasTheKeyboard(_:)``), the focus model sees the responder in the page and asks nothing, and a press in it
    /// changes no responder, so `becomeFirstResponder` never focuses it. The page's own Chromium window did this before
    /// in-tree pages: it lost the key, and the next press made it key again.
    /// Only `browser`'s own view gives it up: the pane's other tabs share the container, and a blur of a hidden tab
    /// never takes the keyboard from the shown one.
    func resignKeyboard(browser: Int32) {
        guard let container, let window = container.window, let responder = window.firstResponder as? NSView,
              let view = calls?.contentView(browser) ?? (browser == self.browser ? page : nil),
              view.isDescendant(of: container),
              responder === view || responder.isDescendant(of: view) else { return }
        _ = FocusRoute(.system, "cmux took an in-tree page's focus").moveKeyboard(in: window, to: nil)
    }

    /// Whether `browser`'s main-frame view (its `RenderWidgetHostViewCocoa`) is in the container and has its window's
    /// keyboard.
    func viewHasTheKeyboard(_ browser: Int32) -> Bool {
        guard page != nil, let container, let window = container.window,
              let responder = window.firstResponder as? NSView,
              let view = calls?.contentView(browser), view.isDescendant(of: container) else { return false }
        return responder.isDescendant(of: view)
    }

    /// Gives `browser`'s page the keyboard on cmux's behalf (`CEFTab.grantFocus`): Chromium's focus call and the move of
    /// the window's first responder to that page's own view, both inside one grant the window's gate lets through.
    ///
    /// The view is that browser's, never the one of the page the container showed before: a tab that joins its pane's
    /// live Chromium window (`tab_add`) is granted inside Chromium's OnAfterCreated, before Chromium shows it there, and a
    /// grant to the container's page then went to the page it replaced. The keyboard left the window with that page's
    /// view and the ask was dropped (other-Mac runs flf-after-tabterm1, flf-after-tabterm2 and flf-after-tabchat2).
    /// A grant before the page's first navigation finds no main-frame view and leaves the keyboard on the page's
    /// `WebContentsViewCocoa`; Chromium's ask after that navigation moves it to the new view (``hasTheKeyboard``).
    /// - Returns: Whether the page's main-frame view is the window's first responder after it. False while the page has
    ///   no view there yet (no navigation made one, or Chromium shows another tab in the container): the caller keeps
    ///   the ask.
    func grantFocus(browser: Int32, _ focus: () -> Void) -> Bool {
        guard let container, !container.isHidden, let window = container.window, let page, let calls else { return false }
        return InTreePages.shared.focus.granting(container) {
            focus()
            let route = FocusRoute(.person, "cmux grants an in-tree page the keyboard")
            if let view = calls.contentView(browser), view.isDescendant(of: container) {
                // The move's own answer is not the outcome: a move made while AppKit adds the page's view (an attach's
                // retry, inside `didAddSubview`) answers true and leaves the window its own first responder. Counted as a
                // grant, it dropped the ask, and a popup's grant after its move found none (CEFInTreePopupFocusTests).
                if !Self.keyboard(of: window, isIn: view) { _ = route.moveKeyboard(in: window, to: view) }
                return Self.keyboard(of: window, isIn: view)
            }
            if browser == self.browser, page.isDescendant(of: container), !Self.keyboard(of: window, isIn: page) {
                _ = route.moveKeyboard(in: window, to: page)
            }
            return false
        }
    }

    /// Gives the hosting's page the keyboard on cmux's behalf (a docked DevTools' own host): Chromium's focus call and
    /// the move of the window's first responder to the page view, both inside one grant the window's gate lets through.
    /// - Returns: Whether the page view is the window's first responder after it.
    @discardableResult
    func grantFocus(_ focus: () -> Void) -> Bool {
        guard let container, let window = container.window else { return false }
        return InTreePages.shared.focus.granting(container) {
            focus()
            guard let target = contentView ?? page else { return false }
            if !Self.keyboard(of: window, isIn: target) {
                _ = FocusRoute(.person, "cmux grants an in-tree page the keyboard").moveKeyboard(in: window, to: target)
            }
            return Self.keyboard(of: window, isIn: target)
        }
    }

    /// Whether `window`'s first responder is `view` or a view inside it.
    private static func keyboard(of window: NSWindow, isIn view: NSView) -> Bool {
        (window.firstResponder as? NSView)?.isDescendant(of: view) == true
    }
}

extension CEFHostView {
    /// Read by the fork (`-cmuxHoldsPageWindow`, cef#82) on each window-path update: never order the page window in
    /// while in-tree hosting holds it (an empty page window showed for a frame at each page creation, as the request
    /// runs at the end of that turn, and when in-tree hosting ended). An engine without cef#82 never asks.
    @objc func cmuxHoldsPageWindow() -> Bool { inTree.holdsPageWindow }

    /// A new page window over this view (a pane's Chromium window, a docked DevTools): in the tree when in-tree pages
    /// are on and the engine has the calls (no layer hosting, detached hosting or resize sync for it), else hosted in
    /// the window's layers as before. A page the fork refuses twice goes back to layer hosting.
    func pageWindowCreated(browser: Int32, shim: CEFShimLibrary?, apiVersion: Int32) {
        let fork = CEFLayerHosting.Fork(shim: shim, apiVersion: apiVersion)
        guard inTree.pageWindowCreated(browser: browser, calls: CEFInTreeCalls(shim: shim, apiVersion: apiVersion)) else {
            return layerHosting.pageWindowCreated(browser: browser, fork: fork)
        }
        layerHosting.pageWindowCreated(browser: browser, fork: nil)
        inTree.fallBack = { [weak self] in
            guard let self else { return }
            self.layerHosting.pageWindowCreated(browser: self.inTree.browser ?? browser, fork: fork)
            // The fork kept the page window out while in-tree hosting held it (`cmuxHoldsPageWindow`): it shows now.
            self.postGeometryChange()
        }
    }
}
