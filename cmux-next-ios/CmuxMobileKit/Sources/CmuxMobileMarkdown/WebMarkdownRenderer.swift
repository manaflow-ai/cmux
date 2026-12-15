#if os(iOS)
import CmuxMobileModel
import SwiftUI
import Synchronization
import UIKit
import WebKit

#if DEBUG
/// PROBE ONLY: the main thread's CPU time (s) by part.
@MainActor enum SettleProbe {
    static var parts: [String: Double] = [:]
    static var counts: [String: Int] = [:]
    static func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9 }
    static func add(_ key: String, since start: Double) {
        parts[key, default: 0] += cpu() - start
        counts[key, default: 0] += 1
    }
}
#endif

/// The Feed's markdown renderer (PLAN, SPEC 8.2): full GFM + TeX in a non-scrolling `WKWebView`. Each live
/// `WKWebView` is its own `com.apple.WebKit.WebContent` process (130 to 300 MB resident each in the simulator,
/// summed over its processes), so the renderer is the one owner of every web view and holds at most `engineCap`:
/// - a web view is shown only through a `WebMarkdownUIView` host. Each host says how much it needs one
///   (`Demand`): its body is on screen (`visible`), within about a screen of it (`near`), or its list is out of
///   the window (`kept`: a tab switch, a pushed chat), or it needs none. Hosts that need one ask (`want`), and
///   the renderer grants, in order of demand, then most recently asked;
/// - under the cap a host keeps its web view, and what it drew, while it is `kept`: back on screen it shows at
///   once, with no text stand-in and no new render. At the cap the host with the least demand, least recently
///   used, gives its web view up for a host with more;
/// - a web view that comes free goes at once to the host waiting with the most demand, or else to a measurement,
///   or else waits ready (`maxIdle`), its template loaded: new content is a JS call, never a page load;
/// - heights measured in JS (sync on render, then `ResizeObserver`) and cached by (content, style, width, text
///   size); `prefetchHeights` and `measure` measure ahead off screen with one web view, the measurer, so a row
///   the Feed prefetches comes in at its height and its paint never resizes it.
@MainActor
public final class WebMarkdownRenderer {
    public static let shared = WebMarkdownRenderer()

    public enum Style: String, Sendable {
        /// Body 17, line pitch ~27 (Feed cells, transcript math).
        case body
        /// Subheadline (compact previews).
        case compact
    }

    /// How much a host needs a web view, most first. The renderer grants in this order and takes back in the
    /// reverse one.
    public enum Demand: Int, Comparable, Sendable {
        /// Needs none: off its list's screen, parked for reuse, made by an accessibility walk or a sizing pass.
        case none = 0
        /// Its list is out of the window (another tab, a pushed screen): keeps what it holds until a host with more
        /// demand needs it.
        case kept = 1
        /// Within about a screen of its list's visible part: drawn before it scrolls in.
        case near = 2
        /// On screen.
        case visible = 3

        public static func < (a: Demand, b: Demand) -> Bool { a.rawValue < b.rawValue }
    }

    /// One configuration family for every view. A shared pool does not share a WebContent process
    /// (each live `WKWebView` gets its own since iOS 15): the cap below is what bounds them.
    let processPool = WKProcessPool()
    private var idle: [PooledWebView] = []
    private var heights: [HeightKey: CGFloat] = [:]
    /// Given-back web views kept ready; the rest are released, and their processes exit.
    private let maxIdle = 6
    private var measurer: PooledWebView?
    /// The most web views the app may hold at once.
    public static let engineCap = 16
    /// Hosts holding a web view now (weak: a host that goes takes its web view with it).
    private let holders = NSHashTable<WebMarkdownUIView>.weakObjects()
    /// Hosts that asked for one and hold none (weak).
    private let waiters = NSHashTable<WebMarkdownUIView>.weakObjects()
    /// Hosts that need one and may not take it yet, their list moving (weak): the pool keeps as many free web views
    /// as they are (past `maxIdle`, under the cap), so they take one once it rests instead of new ones being made.
    private let waitingForRest = NSHashTable<WebMarkdownUIView>.weakObjects()
    /// Each host's last ask, for "least recently used" (a counter, not a clock).
    private var clock = 0
    /// Web views put into a host so far (a lend, a hand-off or a new one): `WebMarkdownPlaces` counts a pass's.
    fileprivate(set) var attaches = 0

    private static var live: Int { PooledWebView.alive.load(ordering: .relaxed) }

    private init() {
        // Memory is short: web views no host shows go (`trim`), and their processes exit.
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.trim() }
        }
    }

    /// When the kept hosts are checked next, and the wait after that (it doubles while they stay kept, up to
    /// `keptCheckMax`; a host newly kept starts it again).
    private var keptCheck: DispatchWorkItem?
    private var keptCheckDelay: TimeInterval = 0.5
    private static let keptCheckMax: TimeInterval = 8

    /// A host holding a web view is kept (its list left the window): soon, and then less and less often while any
    /// host is kept, each kept host whose screen closed for good (`screenClosed`: its controller went) needs none.
    func checkKept() {
        keptCheckDelay = 0.5
        scheduleKeptCheck()
    }

    private func scheduleKeptCheck() {
        keptCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.sweepKept() }
        }
        keptCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + keptCheckDelay, execute: work)
    }

    private func sweepKept() {
        keptCheck = nil
        let kept = holders.allObjects.filter { $0.demand == .kept }
        for host in kept where host.screenClosed { host.demand = .none }
        guard holders.allObjects.contains(where: { $0.demand == .kept }) else { return }
        keptCheckDelay = min(keptCheckDelay * 2, Self.keptCheckMax)
        scheduleKeptCheck()
    }

    /// Lets go of every web view no host shows: the ready ones, and those lists out of the window keep. Those
    /// bodies show their text until they are on screen again.
    func trim() {
        idle.removeAll()
        for host in holders.allObjects where host.demand <= .kept {
            guard let view = host.surrender() else { continue }
            holders.remove(host)
            view.removeFromSuperview()
        }
    }

    /// What a new web view is made for: a host that asked, the measurer, or the ready pool (`prewarm`).
    private enum Purpose {
        case host(WebMarkdownUIView)
        case measuring
        case ready
    }

    /// Every web view is made here, under the cap. DEBUG notes each one where it went (the host's `madeWebViews`,
    /// `measurersMade`): the census counts every web view of the process, and a test counts its own hosts'.
    private func make(_ purpose: Purpose) -> PooledWebView? {
        guard Self.live < Self.engineCap else { return nil }
        let view = PooledWebView(renderer: self)
        #if DEBUG
        peak = max(peak, Self.live)
        switch purpose {
        case .host(let host): host.noteMade(PooledWebView.made.load(ordering: .relaxed))
        case .measuring: measurersMade &+= 1
        case .ready: break
        }
        #endif
        return view
    }

    private var measureQueue: [(String, Style, CGFloat)] = []
    private var measureWaiters: [HeightKey: [(CGFloat) -> Void]] = [:]
    private var measuring = false
    /// Notifies cells whose height arrived from the prefetcher.
    public private(set) var heightRevision = 0
    /// The last column width a web markdown view laid out at; new views start
    /// from it so their first layout already uses the cached height.
    public var lastWidth: CGFloat = 0

    /// Cached height at the last known width (cells read it before their first layout).
    public func cachedHeight(markdown: String, style: Style) -> CGFloat? {
        cachedHeight(markdown: markdown, style: style, width: lastWidth)
    }

    struct HeightKey: Hashable {
        let content: Int
        let style: Style
        let width: Int
        /// Heights depend on the text size: a Dynamic Type change misses every cached height.
        let textSize: String
    }

    /// The current Dynamic Type size, part of every height key.
    static var textSizeKey: String {
        UIApplication.shared.preferredContentSizeCategory.rawValue
    }

    static var resourceDirectory: URL? {
        Bundle.module.url(forResource: "web", withExtension: nil)
    }

    /// Creates up to `count` ready web views so the first Feed screen does not pay page loads.
    public func prewarm(count: Int = 6) {
        let missing = max(0, min(count, maxIdle) - idle.count)
        for _ in 0..<missing {
            guard let view = make(.ready) else { return }
            idle.append(view)
        }
    }

    // MARK: Lending web views

    /// `host` needs a web view now (its demand above `none`): one if one is ready or can be made under the cap,
    /// else one taken from the holder with the least demand below `host`'s, least recently used. Nil: every web
    /// view is held by a host with as much demand; `host` waits, and gets the next one that comes free.
    func want(_ host: WebMarkdownUIView) -> PooledWebView? {
        clock &+= 1
        host.lastAsked = clock
        waitingForRest.remove(host)
        #if DEBUG
        let probeWant = SettleProbe.cpu()
        defer { SettleProbe.add("want.all", since: probeWant) }
        if !idle.isEmpty { SettleProbe.counts["want.idle", default: 0] += 1 }
        #endif
        if let view = idle.popLast() ?? make(.host(host)) ?? evict(below: host.demand, sparing: host) {
            waiters.remove(host)
            holders.add(host)
            return view
        }
        waiters.add(host)
        return nil
    }

    /// `host` needs none now (its demand is `none`, or it went): it stops waiting.
    func unwant(_ host: WebMarkdownUIView) {
        waiters.remove(host)
        if waitingForRest.contains(host) {
            waitingForRest.remove(host)
            trimIdle()
        }
    }

    /// `host` needs one once its list rests (it may not take one now): a web view given back meanwhile waits in the
    /// pool for it.
    func wantAtRest(_ host: WebMarkdownUIView) {
        waiters.remove(host)
        waitingForRest.add(host)
    }

    /// How many free web views the pool keeps: `maxIdle`, or one for each host waiting for its list to rest.
    private var idleLimit: Int {
        max(maxIdle, waitingForRest.allObjects.filter { !$0.isShowing && $0.demand >= .near }.count)
    }

    /// Free web views past the pool's limit go (their processes exit).
    private func trimIdle() {
        let limit = idleLimit
        if idle.count > limit { idle.removeFirst(idle.count - limit) }
    }

    /// `host` has used its web view (shown or kept it) now: least recently used is counted from here.
    func touch(_ host: WebMarkdownUIView) {
        clock &+= 1
        host.lastAsked = clock
    }

    /// `host` no longer shows `view`: it goes to the host waiting with the most demand, a measurement, or the
    /// ready pool, in that order; past the pool it is released (its process exits).
    func giveBack(_ view: PooledWebView, from host: WebMarkdownUIView) {
        holders.remove(host)
        hand(view)
    }

    /// Takes a web view from the holder with the least demand below `demand`, least recently used, for a host
    /// with more. Nil when every holder needs one as much.
    private func evict(below demand: Demand, sparing host: WebMarkdownUIView) -> PooledWebView? {
        guard let victim = holders.allObjects.filter({ $0 !== host && $0.demand < demand })
            .min(by: { ($0.demand, $0.lastAsked) < ($1.demand, $1.lastAsked) }), let view = victim.surrender() else { return nil }
        holders.remove(victim)
        stillWants(victim)
        view.reset()
        #if DEBUG
        let probeRemove = SettleProbe.cpu()
        #endif
        view.removeFromSuperview()
        #if DEBUG
        SettleProbe.add("evict.remove", since: probeRemove)
        #endif
        return view
    }

    /// A host that gave its web view up to one with more demand, and still needs one, waits for the next that
    /// comes free.
    private func stillWants(_ host: WebMarkdownUIView) {
        guard host.demand >= .near else { return }
        if host.mayTake { waiters.add(host) } else { waitingForRest.add(host) }
    }

    /// `host`'s demand fell (its row left the screen, its list left the window) while it holds a web view: a host
    /// waiting with more demand takes it now, rather than when something next frees one.
    func offer(from host: WebMarkdownUIView) {
        guard let next = bestWaiter(above: host.demand), let view = host.surrender() else { return }
        holders.remove(host)
        stillWants(host)
        view.reset()
        view.removeFromSuperview()
        waiters.remove(next)
        holders.add(next)
        next.receive(view)
    }

    /// Hosts waiting for a web view take ready ones, and new ones while the cap allows, most demand first.
    func serveWaiters() {
        while let next = bestWaiter(above: .kept), let view = idle.popLast() ?? make(.host(next)) {
            waiters.remove(next)
            holders.add(next)
            next.receive(view)
        }
    }

    /// The waiting host with the most demand above `demand` that may take one now, most recently asked first.
    private func bestWaiter(above demand: Demand) -> WebMarkdownUIView? {
        waiters.allObjects.filter { $0.demand > demand && $0.mayTake }
            .max { ($0.demand, $0.lastAsked) < ($1.demand, $1.lastAsked) }
    }

    /// A free web view's next place.
    private func hand(_ view: PooledWebView) {
        view.reset()
        view.removeFromSuperview()
        // The host waiting with the most demand, most recently asked, first: a row on screen never stays on its
        // text while a web view is free.
        if let next = bestWaiter(above: .kept) {
            waiters.remove(next)
            holders.add(next)
            next.receive(view)
            return
        }
        if measurer == nil, !measureQueue.isEmpty {
            measurer = view
            return pumpMeasure()
        }
        if idle.count < idleLimit { idle.append(view) }
    }

    // MARK: Heights

    public func cachedHeight(markdown: String, style: Style, width: CGFloat) -> CGFloat? {
        heights[Self.heightKey(markdown, style, width)]
    }

    static func heightKey(_ markdown: String, _ style: Style, _ width: CGFloat) -> HeightKey {
        HeightKey(content: markdown.hashValue, style: style, width: Int(width.rounded()), textSize: textSizeKey)
    }

    func store(height: CGFloat, markdown: String, style: Style, width: CGFloat) {
        let key = Self.heightKey(markdown, style, width)
        if heights[key] != height {
            heights[key] = height
        }
    }

    /// Measures heights off screen ahead of display, with one web view; never one a host waits for.
    public func prefetchHeights(_ markdowns: [String], style: Style, width: CGFloat) {
        guard width > 0 else { return }
        for markdown in markdowns where cachedHeight(markdown: markdown, style: style, width: width) == nil {
            measureQueue.append((markdown, style, width))
        }
        pumpMeasure()
    }

    /// Measures `markdown` at `width` off screen (the one measurer) and calls `completion` with its height:
    /// at once when it is cached, never when it cannot be measured.
    public func measure(_ markdown: String, style: Style, width: CGFloat, completion: @escaping (CGFloat) -> Void) {
        guard width > 0 else { return }
        if let height = cachedHeight(markdown: markdown, style: style, width: width) { return completion(height) }
        let key = Self.heightKey(markdown, style, width)
        if measureWaiters[key] == nil { measureQueue.append((markdown, style, width)) }
        measureWaiters[key, default: []].append(completion)
        // A fast scroll asks for more than the measurer keeps up with: the oldest asks (rows long passed) go,
        // and those rows measure when they show.
        while measureQueue.count > Self.measureQueueLimit {
            let (old, oldStyle, oldWidth) = measureQueue.removeFirst()
            measureWaiters.removeValue(forKey: Self.heightKey(old, oldStyle, oldWidth))
        }
        pumpMeasure()
    }

    /// The most bodies waiting to be measured ahead (about two screens of rows).
    static let measureQueueLimit = 32

    private func pumpMeasure() {
        guard !measuring else { return }
        guard !measureQueue.isEmpty else {
            // Done: the measurer is an ordinary free web view again.
            if let measurer {
                self.measurer = nil
                hand(measurer)
            }
            return
        }
        // Only a web view no host needs: one that is ready, or one the cap still allows.
        if measurer == nil {
            guard bestWaiter(above: .kept) == nil else { return }
            measurer = idle.popLast() ?? make(.measuring)
        }
        guard let measurer else { return }
        let (markdown, style, width) = measureQueue.removeFirst()
        let key = Self.heightKey(markdown, style, width)
        if let height = heights[key] {
            measureWaiters.removeValue(forKey: key)?.forEach { $0(height) }
            pumpMeasure()
            return
        }
        measuring = true
        measurer.frame = CGRect(x: 0, y: 0, width: width, height: 100)
        // Off screen nothing lays it out: the page must have the column's width before it renders.
        measurer.layoutIfNeeded()
        measurer.measure(markdown: markdown, style: style) { [weak self] height in
            guard let self else { return }
            self.measuring = false
            let waiters = self.measureWaiters.removeValue(forKey: key) ?? []
            if let height {
                self.store(height: height, markdown: markdown, style: style, width: width)
                self.heightRevision &+= 1
                waiters.forEach { $0(height) }
            }
            self.pumpMeasure()
        }
    }

    // MARK: Census (DEBUG)

    #if DEBUG
    /// What the renderer's web views are doing now (tests and the census probe read it).
    struct Census: Sendable, Equatable, CustomStringConvertible {
        /// Web views alive (made and not yet deallocated): one WebContent process each.
        var live: Int
        /// The most alive at once since the last `resetPeak()`.
        var peak: Int
        /// Ready in the pool, held by nothing else.
        var idle: Int
        /// The off-screen measurer (0 or 1).
        var measuring: Int
        /// Made and deallocated since launch.
        var created: Int
        var destroyed: Int
        /// Hosts holding one now; hosts waiting for one.
        var hosts: Int
        var waiting: Int
        /// Held by a host (a Feed row, a transcript block): alive, not idle, not the measurer.
        var held: Int { live - idle - measuring }

        var description: String {
            "live=\(live) peak=\(peak) held=\(held) hosts=\(hosts) waiting=\(waiting) idle=\(idle) measuring=\(measuring) created=\(created) destroyed=\(destroyed)"
        }
    }

    private var peak = 0
    /// Web views made to measure ahead since launch (a ready one taken for it is not counted).
    private(set) var measurersMade = 0

    var census: Census {
        let live = Self.live
        peak = max(peak, live)
        let made = PooledWebView.made.load(ordering: .relaxed)
        return Census(live: live, peak: peak, idle: idle.count, measuring: measurer == nil ? 0 : 1, created: made,
                      destroyed: made - live, hosts: holders.allObjects.count,
                      waiting: waitingHosts.count)
    }

    /// Starts the peak again from the web views alive now.
    func resetPeak() {
        peak = Self.live
    }

    /// The hosts holding a web view now, and those waiting for one.
    var hostViews: [WebMarkdownUIView] { holders.allObjects }
    /// Those that may take one now, and those whose list must rest first.
    var waitingHosts: [WebMarkdownUIView] {
        waiters.allObjects.filter { $0.demand > .kept && $0.mayTake }
            + waitingForRest.allObjects.filter { !$0.isShowing && $0.demand >= .near && !$0.mayTake }
    }

    /// The census probe's line (the Feed's `feed.webCensus` element).
    public static func censusLine() -> String { shared.census.description }
    #endif
}

/// One reusable web view. Holds the template, routes height messages to the current owner.
@MainActor
final class PooledWebView: UIView, WKNavigationDelegate {
    /// Web views alive: the renderer's cap counts these.
    nonisolated static let alive = Atomic<Int>(0)
    #if DEBUG
    /// Made since launch (`WebMarkdownRenderer.census`).
    nonisolated static let made = Atomic<Int>(0)
    /// What this view's page did (tests: cmux#72002): renders asked, its messages (current render's / an earlier
    /// one's), and the paint snapshots asked, answered and dropped.
    struct PageTrace: Sendable {
        var renders = 0
        var ready = 0
        var heights = 0
        var staleHeights = 0
        var painted = 0
        var stalePainted = 0
        var answers = 0
        var dropped = 0
        /// Loads of the template finished, failed (the last error's code), and web processes that ended.
        var loaded = 0
        var failed = 0
        var lastError = 0
        var terminated = 0
    }
    private(set) var pageTrace = PageTrace()
    var pageTraceLine: String {
        let t = pageTrace
        return "ready=\(isReady)/\(t.ready) renders=\(t.renders) heights=\(t.heights)/\(t.staleHeights) "
            + "painted=\(t.painted)/\(t.stalePainted) snaps=\(t.answers)/\(t.dropped) alpha=\(webView.alpha) "
            + "loads=\(t.loaded)/\(t.failed)(\(t.lastError)) ended=\(t.terminated) loading=\(webView.isLoading) "
            + "inWindow=\(window != nil) hidden=\(window?.isHidden == true)"
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { pageTrace.loaded += 1 }
    #endif

    let webView: WKWebView
    private var isReady = false
    private var pending: (() -> Void)?
    var onHeight: ((CGFloat) -> Void)?
    /// The body last asked for has drawn: WebKit has put the frame that draws it on screen.
    var onPainted: (() -> Void)?
    /// The web process ended and the page reloads: what it showed is gone.
    var onLostContent: (() -> Void)?
    /// Set when the host wants taps (and side-scrolling code and tables); nil keeps the
    /// web view inert so the cell's own gestures win.
    var onTap: (() -> Void)? {
        didSet {
            let interactive = onTap != nil
            webView.isUserInteractionEnabled = interactive
            isUserInteractionEnabled = interactive
        }
    }
    private(set) var renderedKey: String?
    private var renderToken = 0
    /// The last render has drawn.
    private(set) var isPainted = false
    /// Its drawing shows (its host decides: only once it is painted and fits the body's height).
    var reveals = false {
        didSet { webView.alpha = reveals && isPainted ? 1 : 0 }
    }
    /// VoiceOver reads the web view's own tree (links, MathML) once its host shows it; until then the host
    /// speaks for it.
    var exposesAccessibility = false {
        didSet { accessibilityElementsHidden = !exposesAccessibility }
    }

    init(renderer: WebMarkdownRenderer) {
        let configuration = WKWebViewConfiguration()
        configuration.processPool = renderer.processPool
        configuration.suppressesIncrementalRendering = false
        configuration.dataDetectorTypes = []
        let controller = WKUserContentController()
        configuration.userContentController = controller
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 360, height: 100), configuration: configuration)
        super.init(frame: .zero)
        controller.add(MessageProxy(owner: self), name: "cmuxMobile")
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isUserInteractionEnabled = false
        webView.navigationDelegate = self
        webView.alpha = 0
        accessibilityElementsHidden = true
        clipsToBounds = true
        isUserInteractionEnabled = false
        addSubview(webView)
        loadTemplate()
        Self.alive.add(1, ordering: .relaxed)
        #if DEBUG
        Self.made.add(1, ordering: .relaxed)
        #endif
    }

    deinit {
        Self.alive.subtract(1, ordering: .relaxed)
        // Under the cap again (a host that went took this one with it, or the ready pool was full): a host waiting
        // for one gets one now, not when another comes free.
        DispatchQueue.main.async {
            MainActor.assumeIsolated { WebMarkdownRenderer.shared.serveWaiters() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The web view keeps its full content height; the container clips (Show more animates the clip).
    var contentHeight: CGFloat = 0 {
        didSet { setNeedsLayout() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = max(contentHeight, bounds.height, 1)
        if webView.frame.size != CGSize(width: bounds.width, height: height) {
            webView.frame = CGRect(x: 0, y: 0, width: bounds.width, height: height)
        }
    }

    func handle(_ body: Any) {
        guard let message = body as? [String: Any], let type = message["type"] as? String else { return }
        #if DEBUG
        let probeAt = SettleProbe.cpu()
        defer { SettleProbe.add("msg." + type, since: probeAt) }
        #endif
        switch type {
        case "ready":
            isReady = true
            failedLoads = 0
            #if DEBUG
            pageTrace.ready += 1
            #endif
            let work = pending
            pending = nil
            work?()
        case "tap":
            onTap?()
        case "height":
            // The height of this view's current render only: not the page's first layout (posted before any
            // render, empty: 0), and not an earlier body's (posted as the view went to another host).
            #if DEBUG
            if (message["token"] as? NSNumber)?.intValue == renderToken { pageTrace.heights += 1 } else { pageTrace.staleHeights += 1 }
            #endif
            if let value = message["height"] as? Double, (message["token"] as? NSNumber)?.intValue == renderToken {
                onHeight?(CGFloat(value))
            }
        case "painted":
            if let token = (message["token"] as? NSNumber)?.intValue { painted(token) }
        default:
            break
        }
    }

    func render(markdown: String, style: WebMarkdownRenderer.Style, completion: ((CGFloat?) -> Void)? = nil) {
        let key = Self.key(markdown: markdown, style: style)
        renderedKey = key
        renderToken &+= 1
        #if DEBUG
        pageTrace.renders += 1
        #endif
        let token = renderToken
        isPainted = false
        // A recycled view still shows its previous body until the new one paints: hidden until then (the host's
        // fallback shows meanwhile).
        webView.alpha = 0
        let work = { [weak self] in
            guard let self else { return }
            let json = (try? JSONEncoder().encode([markdown])).flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
            let script = "cmuxMobileRender(\(json)[0], \(style == .compact), \(token))"
            self.webView.evaluateJavaScript(script) { result, _ in
                let height = (result as? Double).map { CGFloat($0) } ?? (result as? Int).map { CGFloat($0) }
                MainActor.assumeIsolated { completion?(height) }
            }
        }
        if isReady { work() } else { pending = work }
    }

    /// Measures `markdown` at the view's width (no window needed): its height once the math font has loaded.
    func measure(markdown: String, style: WebMarkdownRenderer.Style, completion: @escaping (CGFloat?) -> Void) {
        renderedKey = nil
        isPainted = false
        webView.alpha = 0
        let work = { [weak self] in
            guard let self else { return }
            self.webView.callAsyncJavaScript("return await cmuxMobileMeasure(markdown, compact)",
                                             arguments: ["markdown": markdown, "compact": style == .compact],
                                             in: nil, in: .page) { result in
                let value = try? result.get()
                let height = (value as? Double).map { CGFloat($0) } ?? (value as? Int).map { CGFloat($0) }
                    ?? (value as? NSNumber).map { CGFloat($0.doubleValue) }
                MainActor.assumeIsolated { completion(height) }
            }
        }
        if isReady { work() } else { pending = work }
    }

    /// The page drew render `token` (`painted`, posted two animation frames after it, once the math font has
    /// loaded): WebKit's next presentation update puts that frame on screen, and only then does the view show.
    /// A page that draws no frame (its process throttled, out of a window) keeps its host's text until it does.
    private func painted(_ token: Int) {
        #if DEBUG
        if token == renderToken, !isPainted { pageTrace.painted += 1 } else { pageTrace.stalePainted += 1 }
        #endif
        guard token == renderToken, !isPainted else { return }
        let configuration = WKSnapshotConfiguration()
        configuration.rect = CGRect(x: 0, y: 0, width: 1, height: 1)
        configuration.snapshotWidth = 1
        configuration.afterScreenUpdates = true
        #if DEBUG
        let asked = CACurrentMediaTime()
        defer { Self.paintCost.ask(CACurrentMediaTime() - asked) }
        #endif
        webView.takeSnapshot(with: configuration) { [weak self] _, _ in
            MainActor.assumeIsolated {
                #if DEBUG
                let answered = CACurrentMediaTime()
                defer { Self.paintCost.answer(CACurrentMediaTime() - answered) }
                self?.pageTrace.answers += 1
                if let self, token != self.renderToken || self.isPainted { self.pageTrace.dropped += 1 }
                #endif
                guard let self, token == self.renderToken, !self.isPainted else { return }
                self.isPainted = true
                self.webView.alpha = self.reveals ? 1 : 0
                self.onPainted?()
            }
        }
    }

    #if DEBUG
    /// The paint signal's main-thread cost (tests): each `takeSnapshot` call (`asks`) and its answer (`answers`,
    /// one per drawing that shows), in seconds.
    struct PaintCost: Sendable {
        var asks = 0
        var askSeconds: Double = 0
        var askMax: Double = 0
        var answers = 0
        var answerSeconds: Double = 0
        var answerMax: Double = 0

        mutating func ask(_ seconds: Double) {
            asks += 1
            askSeconds += seconds
            askMax = max(askMax, seconds)
        }

        mutating func answer(_ seconds: Double) {
            answers += 1
            answerSeconds += seconds
            answerMax = max(answerMax, seconds)
        }
    }
    static var paintCost = PaintCost()
    #endif

    #if DEBUG
    // PROBE ONLY
    var probeStart = 0.0
    #endif

    func reset() {
        onHeight = nil
        onTap = nil
        onPainted = nil
        onLostContent = nil
        renderedKey = nil
        isPainted = false
        reveals = false
        exposesAccessibility = false
        contentHeight = 0
        // No clearing render: the next `render` hides the view until its own
        // content paints, and a JavaScript call per recycled cell cost the
        // scroll a round trip to the web process.
    }

    /// What the view shows: content, style and the text size it laid out at.
    static func key(markdown: String, style: WebMarkdownRenderer.Style) -> String {
        "\(style.rawValue)\u{0}\(WebMarkdownRenderer.textSizeKey)\u{0}\(markdown)"
    }

    #if DEBUG
    /// Tests: the next web views made load a page that is not there first (a template load that fails).
    static var failingTemplateLoads = 0
    #endif

    /// Template loads that failed in a row (none once the page is ready).
    private var failedLoads = 0
    /// Loads after the first that a view tries before it stays as it is (its host shows its text).
    static let templateLoadRetries = 3

    /// Loads the page template. Until it posts `ready`, renders wait (`pending`).
    private func loadTemplate() {
        guard let directory = WebMarkdownRenderer.resourceDirectory else { return }
        var page = directory.appendingPathComponent("template.html")
        #if DEBUG
        if Self.failingTemplateLoads > 0 {
            Self.failingTemplateLoads -= 1
            page = directory.appendingPathComponent("no-such-template.html")
        }
        #endif
        webView.loadFileURL(page, allowingReadAccessTo: directory)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        loadFailed(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        loadFailed(error)
    }

    /// A load failed. Before the page is ready that is the template's: it loads again (a few times), or the view
    /// would never render, measure or paint, and its host would show its text for good (cmux#72002). Once ready, a
    /// failed navigation (a link the policy cancelled) leaves the page as it is, and a load a newer one replaced
    /// (cancelled) is not a failure: the newer one reports its own.
    private func loadFailed(_ error: any Error) {
        #if DEBUG
        pageTrace.failed += 1
        pageTrace.lastError = (error as NSError).code
        #endif
        let error = error as NSError
        guard !isReady, failedLoads < Self.templateLoadRetries,
              !(error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled) else { return }
        failedLoads += 1
        // Not inside WebKit's callback: the next turn of the run loop.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isReady else { return }
                self.loadTemplate()
            }
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        #if DEBUG
        pageTrace.terminated += 1
        #endif
        isReady = false
        renderedKey = nil
        isPainted = false
        webView.alpha = 0
        webView.reload()
        onLostContent?()
    }

    /// A tapped link never navigates the pooled view (it left the template
    /// and the cell blank). A web link opens in Safari; a file link opens the
    /// event, whose chat previews the file.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard action.navigationType == .linkActivated, let url = action.request.url else {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        // An in-page anchor stays put.
        if url.fragment != nil, url.path == webView.url?.path, url.scheme == webView.url?.scheme { return }
        if !Self.open(url) { onTap?() }
    }

    /// Opens a link from a web body (its drawing, or its host's accessibility action): a cmux link in the app, a
    /// web, mail or phone link outside it. False: neither (a file link; the body's own tap opens its event).
    @discardableResult
    static func open(_ url: URL) -> Bool {
        // A cmux link (`cmux://tab/…`) opens what it names in the app.
        if CmuxLinkOpener.shared.open(url) { return true }
        guard let scheme = url.scheme?.lowercased(), ["http", "https", "mailto", "tel", "sms", "facetime"].contains(scheme) else { return false }
        UIApplication.shared.open(url)
        return true
    }
}

/// Breaks the WKUserContentController → handler retain cycle.
private final class MessageProxy: NSObject, WKScriptMessageHandler {
    weak var owner: PooledWebView?

    init(owner: PooledWebView) {
        self.owner = owner
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            owner?.handle(message.body)
        }
    }
}

/// The one place a web body shows (Feed rows, transcript math). It holds at most one of the renderer's web
/// views, as much as its owner says it needs one (`demand`: the Feed list for its rows, the host's own place for
/// SwiftUI). Until its web view has drawn the current body, at a height that fits it, or while it holds none, a
/// native fallback (the body's text) stands in at the same height, so neither the attach nor the swap moves
/// anything, blanks a frame, or cuts the body off. Until it shows its drawing, VoiceOver reads the body from the
/// host: its text, math in words, links as actions; then the web view's own tree.
@MainActor
public final class WebMarkdownUIView: UIView {
    /// How much this host needs a web view (`WebMarkdownRenderer.Demand`). Above `kept` it asks for one; `kept`
    /// keeps one it holds; `none` gives it back.
    public var demand: WebMarkdownRenderer.Demand = .none {
        didSet {
            guard demand != oldValue else { return }
            sync()
            // Less demand than a host waiting: what it holds goes there.
            if demand < oldValue, web != nil { WebMarkdownRenderer.shared.offer(from: self) }
            // Kept for a screen that may come back: the renderer checks that it still can (`screenClosed`).
            if demand == .kept, web != nil { WebMarkdownRenderer.shared.checkKept() }
            // Off the screen: a height it held for the reader's scroll goes in (its row changes size out of sight).
            if demand < .visible, heldHeight != nil { giveHeldHeight() }
        }
    }
    /// Its screen is gone for good: out of every window, and the top of its view tree is no view controller's view
    /// (the controller that showed it went; a cell its list parked). A list out of the window for another tab or a
    /// pushed screen is still its controller's view: it may come back.
    var screenClosed: Bool {
        guard window == nil else { return false }
        var top: UIView = self
        while let up = top.superview { top = up }
        return !(top.next is UIViewController)
    }
    /// It may take a web view now. False while its list moves (the Feed's rows; SwiftUI hosts, `WebMarkdownPlaces`),
    /// so nothing attaches mid-scroll; it keeps one it holds either way.
    public var mayTake = true {
        didSet { if mayTake != oldValue { sync() } }
    }
    /// When it last asked for or used a web view (the renderer's least recently used).
    var lastAsked = 0

    public var onHeight: ((CGFloat) -> Void)?
    /// A tap on the body (nil: the web view takes no touches).
    public var onTap: (() -> Void)? {
        didSet { if (onTap == nil) != (oldValue == nil) { web.map(wireTap) } }
    }
    public var style: WebMarkdownRenderer.Style = .body
    private var web: PooledWebView?
    private var markdown: String?
    private var contentHeight: CGFloat = 0
    /// The height the web view drew the current body at (nil: not yet reported).
    private var drawnHeight: CGFloat?
    /// A drawn height not yet given to the body's owner: its scroll view moved when it came (SwiftUI hosts,
    /// `WebMarkdownPlaces`). It goes in once the scroll view rests; until then the drawing shows only if it fits.
    fileprivate var heldHeight: CGFloat?
    private let fallback = UILabel()
    /// The text the fallback was last given (its own `attributedText` reads back a copy).
    private var fallbackSource: NSAttributedString?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        fallback.numberOfLines = 0
        fallback.isAccessibilityElement = false
        fallback.layer.drawsAsynchronously = true
        fallback.isHidden = true
        addSubview(fallback)
        isAccessibilityElement = true
        accessibilityTraits = .staticText
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Shows `markdown` at `contentHeight` (its measured or cached height, else an estimate): its web view
    /// renders it when the host holds one, the fallback (`fallback`, else the body's text) shows it meanwhile.
    public func show(_ markdown: String, contentHeight: CGFloat, fallback text: NSAttributedString? = nil) {
        self.contentHeight = contentHeight
        if self.markdown != markdown || (text != nil && fallbackSource !== text) {
            fallbackSource = text
            fallbackRevision &+= 1
            fallback.attributedText = text ?? Self.fallbackText(markdown, style: style)
            if self.markdown != markdown {
                speak(markdown)
                heldHeight = nil
            }
        }
        self.markdown = markdown
        layoutParts()
        sync()
    }

    /// Shows nothing and holds no web view.
    public func clear() {
        markdown = nil
        heldHeight = nil
        fallbackSource = nil
        accessibilityLabel = nil
        accessibilityHint = nil
        accessibilityCustomActions = nil
        WebMarkdownRenderer.shared.unwant(self)
        release()
        fallback.isHidden = true
    }

    /// Holds a web view.
    var isShowing: Bool { web != nil }
    /// The native fallback shows (it does until a web view has drawn the body at a height that fits it).
    var isShowingFallback: Bool { !fallback.isHidden }
    /// Its web view's drawing of the current body shows (the fallback is hidden).
    var isPainted: Bool { web?.isPainted == true && fallback.isHidden }
    #if DEBUG
    /// The height its web view drew the current body at (tests: a drawing taller than its row stays hidden).
    var drawnBodyHeight: CGFloat? { drawnHeight }
    /// A drawn height waiting for its scroll view to rest (tests: none goes in while the list moves).
    var waitingHeight: CGFloat? { heldHeight }
    /// The web view it holds now (tests: its page's height message, injected).
    var heldWebView: PooledWebView? { web }
    /// Web views it has taken since it was made (tests: a cell built for a row off screen never takes one).
    private(set) var attachCount = 0
    /// Each web view made for it (a new WebContent process; one ready in the pool, or taken from another host, is
    /// not), by its number in the census's `created`, the last 32: a test counts those its own hosts got since it
    /// began, while other suites' Feeds, transcripts and warm-ups in the same process make theirs.
    private(set) var madeWebViews: [Int] = []

    fileprivate func noteMade(_ number: Int) {
        madeWebViews.append(number)
        if madeWebViews.count > 32 { madeWebViews.removeFirst(madeWebViews.count - 32) }
    }
    #endif

    /// Takes, keeps or gives back a web view as `demand` says, and renders the body into the one it holds.
    private func sync() {
        let renderer = WebMarkdownRenderer.shared
        guard markdown != nil, demand > .none else {
            renderer.unwant(self)
            return release()
        }
        if web == nil {
            // Only a host that may take one asks: one kept (its list out of the window) waits, one whose list moves
            // waits for it to rest.
            if demand < .near {
                renderer.unwant(self)
            } else if !mayTake {
                renderer.wantAtRest(self)
            } else if let view = renderer.want(self) {
                attach(view)
            }
        } else if demand >= .near {
            renderer.touch(self)
        }
        render()
    }

    /// The renderer hands this waiting host a web view that came free.
    func receive(_ view: PooledWebView) {
        #if DEBUG
        let probeAt = SettleProbe.cpu()
        defer { SettleProbe.add("receive", since: probeAt) }
        #endif
        attach(view)
        render()
    }

    /// The renderer takes this host's web view for a host with more demand: its text shows again.
    func surrender() -> PooledWebView? {
        guard let web else { return nil }
        self.web = nil
        drawnHeight = nil
        fallback.isHidden = markdown == nil
        updateAccessibility()
        return web
    }

    private func attach(_ view: PooledWebView) {
        WebMarkdownRenderer.shared.attaches &+= 1
        #if DEBUG
        attachCount &+= 1
        #endif
        web = view
        drawnHeight = nil
        #if DEBUG
        let probeInsert = SettleProbe.cpu()
        SettleProbe.counts[view.window == nil ? "insert.fromNoWindow" : "insert.fromWindow", default: 0] += 1
        SettleProbe.counts[view.webView.frame.width == bounds.width ? "insert.sameWidth" : "insert.newWidth", default: 0] += 1
        #endif
        insertSubview(view, belowSubview: fallback)
        #if DEBUG
        SettleProbe.add("attach.insert", since: probeInsert)
        #endif
        view.onHeight = { [weak self] height in
            guard let self, self.markdown != nil else { return }
            self.drawnHeight = height
            self.updateReveal()
            // On screen while its scroll view moves, the height waits (the row would change size under the reader's
            // finger). Off screen (drawn ahead, near it) it goes in now: the row comes in at its height, drawn.
            if self.followsGeometry, self.demand == .visible, WebMarkdownPlaces.shared.isMoving(self.scroller) {
                self.heldHeight = height
                WebMarkdownPlaces.shared.hold(self)
            } else {
                self.give(height)
            }
        }
        wireTap(view)
        view.onPainted = { [weak self] in self?.updateReveal() }
        view.onLostContent = { [weak self] in
            self?.drawnHeight = nil
            self?.updateReveal()
            self?.sync()
        }
    }

    /// Gives the body's owner its drawn height (and the renderer's cache).
    private func give(_ height: CGFloat) {
        heldHeight = nil
        guard let markdown else { return }
        WebMarkdownRenderer.shared.store(height: height, markdown: markdown, style: style, width: bounds.width)
        onHeight?(height)
    }

    /// Its scroll view rests: the height held while it moved goes in.
    fileprivate func giveHeldHeight() {
        if let heldHeight { give(heldHeight) }
    }

    /// Renders the body into the web view it holds, when that view does not already show it.
    private func render() {
        #if DEBUG
        let probeRender = SettleProbe.cpu()
        defer { SettleProbe.add("host.render", since: probeRender) }
        #endif
        guard let markdown, let web else {
            fallback.isHidden = markdown == nil
            updateAccessibility()
            return
        }
        #if DEBUG
        let probeFrame = SettleProbe.cpu()
        #endif
        web.contentHeight = contentHeight
        web.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(contentHeight, bounds.height))
        if web.renderedKey != PooledWebView.key(markdown: markdown, style: style) {
            drawnHeight = nil
            // The page lays out at the column's width before it renders, not at the view's last one.
            web.layoutIfNeeded()
            #if DEBUG
            SettleProbe.add("render.frameLayout", since: probeFrame)
            let probeJS = SettleProbe.cpu()
            #endif
            web.render(markdown: markdown, style: style)
            #if DEBUG
            SettleProbe.add("render.js", since: probeJS)
            #endif
        }
        updateReveal()
    }

    /// The drawing shows once it is painted and fits the height the body has. Taller (the row still waits for its
    /// measured height while its list moves), the text stands in until the row has it: a drawing cut off at the
    /// row's end, or over the next row, is never shown.
    private func updateReveal() {
        guard let web else {
            fallback.isHidden = markdown == nil
            updateAccessibility()
            return
        }
        let fits = drawnHeight.map { $0 <= max(contentHeight, bounds.height) + 0.5 } ?? true
        let reveal = web.isPainted && fits
        web.reveals = reveal
        fallback.isHidden = reveal || markdown == nil
        updateAccessibility()
    }

    private func wireTap(_ view: PooledWebView) {
        view.onTap = onTap == nil ? nil : { [weak self] in self?.onTap?() }
    }

    /// Gives the web view back to the renderer (the fallback shows instead).
    private func release() {
        guard let web else { return }
        self.web = nil
        drawnHeight = nil
        fallback.isHidden = markdown == nil
        updateAccessibility()
        WebMarkdownRenderer.shared.giveBack(web, from: self)
    }

    // MARK: Accessibility

    /// What VoiceOver reads before the drawing shows: the body's text with its math in words (the TeX source as
    /// the hint), and each link as an action.
    private func speak(_ markdown: String) {
        let spoken = WebMarkdownSpeech.spoken(markdown)
        accessibilityLabel = spoken.label
        accessibilityHint = spoken.math.isEmpty ? nil : spoken.math.joined(separator: "; ")
        accessibilityCustomActions = spoken.links.compactMap { link in
            guard let url = URL(string: link.url) else { return nil }
            return UIAccessibilityCustomAction(name: link.text.isEmpty ? link.url : link.text) { _ in
                PooledWebView.open(url)
            }
        }
    }

    /// The drawing shows: VoiceOver reads the web view's tree. Else the host speaks.
    private func updateAccessibility() {
        let drawn = web?.isPainted == true && fallback.isHidden
        if isAccessibilityElement == drawn { isAccessibilityElement = !drawn }
        web?.exposesAccessibility = drawn
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        layoutParts()
        if web != nil { updateReveal() }
        // Its size changed: its place may have.
        if followsGeometry { WebMarkdownPlaces.shared.setNeedsPlace() }
    }

    /// The fallback's text height at a width (measured once per text and width, not per layout pass).
    private var fallbackFit: (text: Int, width: CGFloat, height: CGFloat)?
    /// Counts the fallback's texts (its `attributedText` reads back a new copy each time).
    private var fallbackRevision = 0

    private func layoutParts() {
        if let web { web.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(contentHeight, bounds.height)) }
        // The fallback starts where the body's first line does, as the web view's text will.
        let width = bounds.width
        let text = fallbackRevision
        if fallbackFit?.text != text || fallbackFit?.width != width {
            let fit = width > 0 ? ceil(fallback.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height) : 0
            fallbackFit = (text, width, fit)
        }
        fallback.frame = CGRect(x: 0, y: 0, width: width, height: min(fallbackFit?.height ?? 0, max(contentHeight, bounds.height)))
    }

    /// The fallback for a body with no Feed layout of its own (SwiftUI): the body's text in the style's font.
    static func fallbackText(_ markdown: String, style: WebMarkdownRenderer.Style) -> NSAttributedString {
        let font = UIFont.preferredFont(forTextStyle: style == .compact ? .subheadline : .body)
        return NSAttributedString(string: WebMarkdownSpeech.standIn(markdown), attributes: [.font: font, .foregroundColor: UIColor.label])
    }

    // MARK: Its own place (SwiftUI)

    /// SwiftUI's host (transcript math) decides for itself, from where it is after each layout pass
    /// (`WebMarkdownPlaces`): on screen, within a screen of it, its screen out of the window, or none.
    var followsGeometry = false {
        didSet {
            guard followsGeometry != oldValue else { return }
            if followsGeometry, window != nil { WebMarkdownPlaces.shared.follow(self) } else { WebMarkdownPlaces.shared.stop(self) }
        }
    }
    /// The scroll view it moves in, found when it came into its window.
    weak var scroller: UIScrollView?

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        guard followsGeometry else { return }
        if window != nil {
            var view = superview
            scroller = nil
            while let current = view, scroller == nil {
                scroller = current as? UIScrollView
                view = current.superview
            }
            WebMarkdownPlaces.shared.follow(self)
        } else {
            WebMarkdownPlaces.shared.stop(self)
            // Its whole screen left the window (another tab, a screen pushed over it): it keeps what it holds
            // until a host with more demand needs it. Alone out of the window (its list let it go): none.
            let screenLeft = scroller.map { $0.window == nil } ?? true
            demand = screenLeft && web != nil && demand >= .near ? .kept : .none
        }
    }

    /// Where it is now, as a demand: on screen (in its window, not hidden, meeting its scroll view's visible part
    /// and the window), within one screen of that, or none.
    func placeDemand() -> WebMarkdownRenderer.Demand {
        guard let window, bounds.width > 0, bounds.height > 0 else { return .none }
        var view: UIView? = self
        while let current = view {
            if current.isHidden { return .none }
            view = current.superview
        }
        let frame = convert(bounds, to: window)
        if let scroller, scroller.window === window {
            let visible = scroller.convert(scroller.bounds, to: window).intersection(window.bounds)
            guard !visible.isNull else { return .none }
            if frame.intersects(visible) { return .visible }
            return frame.intersects(visible.insetBy(dx: 0, dy: -visible.height)) ? .near : .none
        }
        if frame.intersects(window.bounds) { return .visible }
        return frame.intersects(window.bounds.insetBy(dx: 0, dy: -window.bounds.height)) ? .near : .none
    }
}

/// Every SwiftUI web body in a window, placed after the run-loop turn's layout (before Core Animation commits it):
/// a body a keyboard, a Show more or an inset moved on or off screen asks for or gives back its web view in that
/// same frame. One the reader's scroll moved waits until the list rests (`rest`): no web view goes into a host
/// while the reader moves the list, and the hand-offs it rests with take a few frames, each within
/// `settleBudget`. A turn in which no host's place can have changed costs O(1) in the hosts: it compares each
/// of their few scroll views with where it was (offset, size, content size, place in its window) and stops there;
/// only a turn in which one moved, or a host came, went or changed size, places every host (a rect conversion
/// each). The observer goes as soon as no host follows.
///
/// A drawn height that comes for a body on screen while its scroll view moves waits until it rests (`rest` without
/// the reader's motion), or until the body leaves the screen, and every waiting height goes in together, in one
/// pass: no row on screen changes size under the reader's finger. A body drawn ahead, off screen, takes its height
/// at once, so it scrolls in at its height, drawn.
@MainActor
final class WebMarkdownPlaces {
    static let shared = WebMarkdownPlaces()
    /// How long a scroll view is still before the heights drawn while it moved go in (the Feed's settle time).
    static let rest: CFTimeInterval = 0.15

    private let hosts = NSHashTable<WebMarkdownUIView>.weakObjects()
    private var observer: CFRunLoopObserver?
    /// A host came, went or changed size: the next pass places every host.
    private var needsPlace = false
    /// The windows and scroll views the hosts are in, rebuilt when a host comes or goes.
    private var regionsStale = true
    private var windows: [WeakWindow] = []
    private var tracks: [Track] = []
    /// Hosts in no scroll view (few), each with where it was in its window.
    private var loose: [Loose] = []
    /// Hosts whose drawn height waits for their scroll view to rest.
    private let held = NSHashTable<WebMarkdownUIView>.weakObjects()
    private var flushScheduled = false

    private struct WeakWindow { weak var window: UIWindow? }

    private struct Loose {
        weak var host: WebMarkdownUIView?
        var frame: CGRect?
    }

    /// Where a scroll view was at the last pass, and when the reader last moved it.
    private struct Track {
        weak var scroller: UIScrollView?
        var place: Place?
        var lastMoved: CFTimeInterval = 0
    }

    private struct Place: Equatable {
        var offset: CGPoint
        var size: CGSize
        var content: CGSize
        var frame: CGRect
        var inset: UIEdgeInsets
        /// From the visible bottom to the content's end.
        var belowBottom: CGFloat { content.height - offset.y - size.height }
    }

    func follow(_ host: WebMarkdownUIView) {
        // Placed in the next pass, once its first layout has put it where it goes (a new view sits at the
        // origin until then).
        hosts.add(host)
        regionsStale = true
        needsPlace = true
        start()
        // A height it drew before it left (its screen went away while it moved) still waits.
        if host.heldHeight != nil { hold(host) }
    }

    func stop(_ host: WebMarkdownUIView) {
        hosts.remove(host)
        held.remove(host)
        regionsStale = true
        if hosts.allObjects.isEmpty { end() }
    }

    func setNeedsPlace() { needsPlace = true }

    /// The reader moves `scroller` (dragging, flinging, or its offset moved within `rest`, other than to keep a
    /// following reader at the bottom as the content grew).
    func isMoving(_ scroller: UIScrollView?) -> Bool {
        guard let scroller else { return false }
        if scroller.isTracking || scroller.isDecelerating { return true }
        guard let track = tracks.first(where: { $0.scroller === scroller }) else { return false }
        return CACurrentMediaTime() - track.lastMoved < Self.rest
    }

    /// `host`'s drawn height waits for its scroll view to rest.
    func hold(_ host: WebMarkdownUIView) {
        held.add(host)
        scheduleFlush()
    }

    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.rest) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.flushScheduled = false
                self.flush()
            }
        }
    }

    /// Every held height whose scroll view rests goes in, in this one turn (SwiftUI lays them out together).
    private func flush() {
        let waiting = held.allObjects
        var moving = false
        // This turn's motion first: an offset changed since the last pass counts.
        track(at: CACurrentMediaTime())
        for host in waiting {
            guard host.heldHeight != nil else {
                held.remove(host)
                continue
            }
            if host.demand == .visible, isMoving(host.scroller) {
                moving = true
                continue
            }
            held.remove(host)
            #if DEBUG
            let probeAt = SettleProbe.cpu()
            #endif
            host.giveHeldHeight()
            #if DEBUG
            SettleProbe.add("flush.give", since: probeAt)
            #endif
        }
        #if DEBUG
        if waiting.contains(where: { !held.contains($0) }) { cost.flushes += 1 }
        #endif
        if moving { scheduleFlush() }
    }

    private func start() {
        guard observer == nil else { return }
        // Before Core Animation's commit (order 2,000,000): what changes is drawn in this frame.
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 1_999_000) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.turn() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }

    private func end() {
        if let observer { CFRunLoopObserverInvalidate(observer) }
        observer = nil
        windows = []
        tracks = []
        loose = []
    }

    private func rebuildRegions() -> Bool {
        regionsStale = false
        let all = hosts.allObjects
        guard !all.isEmpty else {
            end()
            return false
        }
        var seenWindows = Set<ObjectIdentifier>(), seenScrollers = Set<ObjectIdentifier>()
        var newWindows: [WeakWindow] = [], newTracks: [Track] = [], newLoose: [Loose] = []
        for host in all {
            if let window = host.window, seenWindows.insert(ObjectIdentifier(window)).inserted { newWindows.append(WeakWindow(window: window)) }
            if let scroller = host.scroller {
                if seenScrollers.insert(ObjectIdentifier(scroller)).inserted {
                    newTracks.append(tracks.first { $0.scroller === scroller } ?? Track(scroller: scroller))
                }
            } else {
                newLoose.append(loose.first { $0.host === host } ?? Loose(host: host))
            }
        }
        windows = newWindows
        tracks = newTracks
        loose = newLoose
        return true
    }

    /// Reads where each scroll view is: true when one changed since the last pass (and notes the reader's motion).
    @discardableResult
    private func track(at now: CFTimeInterval) -> Bool {
        var changed = false
        for index in tracks.indices {
            guard let scroller = tracks[index].scroller else {
                regionsStale = true
                changed = true
                continue
            }
            let place = Place(offset: scroller.contentOffset, size: scroller.bounds.size, content: scroller.contentSize,
                              frame: scroller.superview.map { $0.convert(scroller.frame, to: nil) } ?? .null,
                              inset: scroller.adjustedContentInset)
            guard let old = tracks[index].place else {
                tracks[index].place = place
                changed = true
                continue
            }
            guard old != place else { continue }
            changed = true
            // A following reader kept at the bottom as the content grew (or rows above changed and the place was
            // kept) is not the reader's motion.
            let kept = old.content.height != place.content.height && abs(old.belowBottom - place.belowBottom) < 1
            if old.offset != place.offset, !kept { tracks[index].lastMoved = now }
            tracks[index].place = place
        }
        for index in loose.indices {
            guard let host = loose[index].host else {
                regionsStale = true
                changed = true
                continue
            }
            let frame = host.convert(host.bounds, to: nil)
            if loose[index].frame != frame {
                loose[index].frame = frame
                changed = true
            }
        }
        return changed
    }

    /// Once per run-loop turn: nothing when no host's place can have changed, else every host placed.
    private func turn() {
        #if DEBUG
        let probeTurn = SettleProbe.cpu()
        defer { SettleProbe.add("turn.all", since: probeTurn) }
        #endif
        #if DEBUG
        var began = CACurrentMediaTime()
        var placed = false
        defer {
            let seconds = CACurrentMediaTime() - began
            cost.turns += 1
            if placed {
                cost.passes += 1
                cost.passSeconds += seconds
                cost.passMax = max(cost.passMax, seconds)
            } else {
                cost.idleSeconds += seconds
                cost.idleMax = max(cost.idleMax, seconds)
            }
        }
        #endif
        guard hosts.anyObject != nil else { return end() }
        if regionsStale, !rebuildRegions() { return }
        // This turn's layout first (Core Animation would do it in its commit, after this): each host where it is.
        // A window with nothing to lay out returns at once.
        #if DEBUG
        let laying = CACurrentMediaTime()
        #endif
        #if DEBUG
        let probeLayout = SettleProbe.cpu()
        #endif
        for entry in windows { entry.window?.layoutIfNeeded() }
        #if DEBUG
        SettleProbe.add("turn.layout", since: probeLayout)
        #endif
        #if DEBUG
        // The turn's layout is Core Animation's commit's work, done earlier: not the observer's own.
        let laid = CACurrentMediaTime()
        cost.layoutSeconds += laid - laying
        began += laid - laying
        #endif
        let moved = track(at: CACurrentMediaTime())
        guard moved || needsPlace || regionsStale else { return }
        if regionsStale, !rebuildRegions() { return }
        needsPlace = false
        #if DEBUG
        placed = true
        #endif
        let placing = CACurrentMediaTime()
        let all = hosts.allObjects
        let demands = all.map { ($0, $0.placeDemand()) }
        #if DEBUG
        let applying = CACurrentMediaTime()
        cost.placeSeconds += applying - began
        cost.placeMax = max(cost.placeMax, applying - began)
        defer {
            let seconds = CACurrentMediaTime() - applying
            cost.applySeconds += seconds
            cost.applyMax = max(cost.applyMax, seconds)
        }
        #endif
        var moving: [ObjectIdentifier: Bool] = [:]
        var still: [(host: WebMarkdownUIView, demand: WebMarkdownRenderer.Demand)] = []
        var waitsForRest = false
        for (host, demand) in demands {
            let moves = host.scroller.map { scroller in
                if let known = moving[ObjectIdentifier(scroller)] { return known }
                let moves = isMoving(scroller)
                moving[ObjectIdentifier(scroller)] = moves
                return moves
            } ?? false
            guard moves else {
                still.append((host, demand))
                continue
            }
            // While the reader moves its list, no web view goes into a host (a re-parent and a render cost most of
            // a frame): a body coming on screen keeps its text until the list rests, then takes one, a few a frame
            // (`settle`), as in the Feed. One more than a screen away gives its web view back now, to the pool,
            // where it waits for them.
            host.mayTake = false
            if demand != host.demand { host.demand = demand }
            if demand >= .near, !host.isShowing {
                waitsForRest = true
                #if DEBUG
                cost.waitedForRest += 1
                #endif
            }
        }
        if settle(still, since: placing) { wakeNextFrame() }
        if waitsForRest { wakeAtRest() }
        #if DEBUG
        cost.hostsPlaced += all.count
        #endif
    }

    /// How many hosts get a web view in one frame, and the main-thread time a pass may spend on its changes; past
    /// either, what is left waits for the next frame. A web view going into a host costs its frame more than the
    /// pass sees (the re-parent, the render, and Core Animation's commit of the web view's layers after it: 7
    /// hand-offs and their releases in one pass made an 18 ms frame), so a list that rests with many bodies
    /// waiting fills them two a frame, none of its frames over budget.
    static let settleTakes = 2
    static let settleBudget: CFTimeInterval = 0.004
    /// This frame's takes: when its first came, and how many (a frame can run several passes).
    private var frameTakes: (start: CFTimeInterval, count: Int) = (0, 0)

    /// Applies the demands of hosts whose list is still. First, without lending: each host coming on waits for a web
    /// view (the pool keeps one for each), and each host leaving lets go of its own, all in this pass, so a body
    /// more than a screen away holds none once a pass has seen it there (as when its list moves); what they give back
    /// waits in the pool. Then, up to `settleTakes` hosts taking a web view a frame and within `settleBudget` of
    /// `began` (at least one a pass): the hosts coming on (on screen first, top down), then the rest. A host that
    /// finds none (every web view held by a body with as much demand) waits for the next pass, not for a web view
    /// coming free: only a pass lends to these hosts, so only `settleTakes` a frame. True when some wait for the
    /// next frame.
    private func settle(_ still: [(host: WebMarkdownUIView, demand: WebMarkdownRenderer.Demand)], since began: CFTimeInterval) -> Bool {
        typealias Change = (host: WebMarkdownUIView, demand: WebMarkdownRenderer.Demand)
        var losses: [Change] = [], gains: [(change: Change, top: CGFloat)] = [], others: [Change] = []
        for change in still {
            let host = change.host
            if host.isShowing, change.demand < host.demand {
                losses.append(change)
            } else if !host.isShowing, change.demand >= .near, change.demand != host.demand || !host.mayTake {
                gains.append((change, host.convert(host.bounds, to: nil).minY))
            } else if change.demand != host.demand || !host.mayTake {
                others.append(change)
            }
        }
        guard !(losses.isEmpty && gains.isEmpty && others.isEmpty) else { return false }
        if began - frameTakes.start >= 1.0 / 60 { frameTakes = (began, 0) }
        let renderer = WebMarkdownRenderer.shared
        for gain in gains {
            gain.change.host.mayTake = false
            gain.change.host.demand = gain.change.demand
        }
        for change in losses {
            // A web view let go goes to the pool, or to a host elsewhere that may take one now: counted as a take.
            let attaches = renderer.attaches
            change.host.demand = change.demand
            frameTakes.count += renderer.attaches &- attaches
            #if DEBUG
            cost.settleChanges += 1
            #endif
        }
        guard !(gains.isEmpty && others.isEmpty) else { return false }
        guard frameTakes.count < Self.settleTakes else { return true }
        gains.sort { ($0.change.demand, -$0.top) > ($1.change.demand, -$1.top) }
        let order = gains.map(\.change) + others
        for (index, change) in order.enumerated() {
            let attaches = renderer.attaches
            #if DEBUG
            let probeAt = SettleProbe.cpu()
            #endif
            // A host that may not take one is told what it needs first, then that it may take one.
            change.host.demand = change.demand
            change.host.mayTake = true
            #if DEBUG
            SettleProbe.add(renderer.attaches != attaches ? "settle.attach" : "settle.other", since: probeAt)
            #endif
            frameTakes.count += renderer.attaches &- attaches
            if !change.host.isShowing, change.demand >= .near { change.host.mayTake = false }
            #if DEBUG
            cost.settleChanges += 1
            #endif
            if index + 1 < order.count, frameTakes.count >= Self.settleTakes || CACurrentMediaTime() - began > Self.settleBudget {
                #if DEBUG
                cost.settleCuts += 1
                #endif
                return true
            }
        }
        return false
    }

    private var frameWakeScheduled = false
    private var restWakeScheduled = false

    /// What `settle` left goes in the next frame's pass.
    private func wakeNextFrame() {
        guard !frameWakeScheduled else { return }
        frameWakeScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.frameWakeScheduled = false
                self.needsPlace = true
            }
        }
    }

    /// A pass once the moving lists can have come to rest (the soonest of them), for what waited for it.
    private func wakeAtRest() {
        guard !restWakeScheduled else { return }
        restWakeScheduled = true
        let now = CACurrentMediaTime()
        let rests = tracks.compactMap { track -> CFTimeInterval? in
            guard let scroller = track.scroller, isMoving(scroller) else { return nil }
            return scroller.isTracking || scroller.isDecelerating ? now + Self.rest : track.lastMoved + Self.rest
        }.min() ?? now + Self.rest
        DispatchQueue.main.asyncAfter(deadline: .now() + max(rests - now, 1.0 / 60) + 0.001) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.restWakeScheduled = false
                self.needsPlace = true
            }
        }
    }

    #if DEBUG
    /// The observer's main-thread cost (tests): every turn, the turns that placed every host (`passes`), and the
    /// ones that stopped at the scroll views (`idle`), in seconds, less the turn's layout (`layoutSeconds`, the
    /// commit's own work, done before it); the held heights' flushes.
    struct Cost: Sendable {
        var layoutSeconds: Double = 0
        var turns = 0
        var passes = 0
        var passSeconds: Double = 0
        var passMax: Double = 0
        var idleSeconds: Double = 0
        var idleMax: Double = 0
        var hostsPlaced = 0
        /// Of a pass: finding each host's demand (`place`), and the renderer's work for the demands that changed
        /// (`apply`: lending, rendering, giving back).
        var placeSeconds: Double = 0
        var placeMax: Double = 0
        var applySeconds: Double = 0
        var applyMax: Double = 0
        var flushes = 0
        /// Hosts whose web view waited for their list to rest (summed over passes), the changes `settle` made, and
        /// the passes it left work for the next frame.
        var waitedForRest = 0
        var settleChanges = 0
        var settleCuts = 0
    }
    var cost = Cost()
    var isObserving: Bool { observer != nil }
    var followed: Int { hosts.allObjects.count }
    var heldCount: Int { held.allObjects.filter { $0.heldHeight != nil }.count }
    #endif
}

/// SwiftUI host. `collapsedHeight` caps the visible height; `isExpanded`
/// lifts the cap (the frame change animates; the web view never re-lays out).
public struct WebMarkdownView: View {
    let markdown: String
    let style: WebMarkdownRenderer.Style
    var collapsedHeight: CGFloat?
    var isExpanded: Bool
    var onContentHeight: ((CGFloat) -> Void)?
    var onTap: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var measured: CGFloat?
    @State private var width: CGFloat = WebMarkdownRenderer.shared.lastWidth

    public init(
        markdown: String, style: WebMarkdownRenderer.Style = .body, collapsedHeight: CGFloat? = nil,
        isExpanded: Bool = false, onTap: (() -> Void)? = nil, onContentHeight: ((CGFloat) -> Void)? = nil
    ) {
        self.onTap = onTap
        self.markdown = markdown
        self.style = style
        self.collapsedHeight = collapsedHeight
        self.isExpanded = isExpanded
        self.onContentHeight = onContentHeight
    }

    private var contentHeight: CGFloat {
        measured ?? WebMarkdownRenderer.shared.cachedHeight(markdown: markdown, style: style, width: width) ?? estimate
    }

    private var estimate: CGFloat {
        let chars = CGFloat(markdown.count)
        let perLine = max(width / 9, 30)
        return min(max(27, (chars / perLine).rounded(.up) * 27 + CGFloat(markdown.filter { $0 == "\n" }.count) * 6), 2000)
    }

    public var body: some View {
        let full = contentHeight
        let shown = (collapsedHeight.map { isExpanded ? full : min(full, $0) }) ?? full
        WebMarkdownRepresentable(markdown: markdown, style: style, contentHeight: full, textSize: dynamicTypeSize, onTap: onTap) { height in
            guard measured != height else { return }
            WebMarkdownRenderer.shared.store(height: height, markdown: markdown, style: style, width: width)
            measured = height
            onContentHeight?(height)
        }
        .frame(height: shown, alignment: .top)
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
            if newWidth > 0 { WebMarkdownRenderer.shared.lastWidth = newWidth }
            if abs(newWidth - width) > 0.5 {
                width = newWidth
                measured = WebMarkdownRenderer.shared.cachedHeight(markdown: markdown, style: style, width: newWidth)
                if let measured { onContentHeight?(measured) }
            }
        }
        // Streaming text changes every tick: keep the last measured height until the new
        // one arrives (a cached one if known) instead of an estimate, so no blank gap opens.
        .onChange(of: markdown) {
            if let cached = WebMarkdownRenderer.shared.cachedHeight(markdown: markdown, style: style, width: width) {
                measured = cached
            }
        }
        // A Dynamic Type change re-renders at the new size; hold the old height until the
        // new one is known instead of falling back to an estimate.
        .onChange(of: dynamicTypeSize) {
            if let cached = WebMarkdownRenderer.shared.cachedHeight(markdown: markdown, style: style, width: width) {
                measured = cached
                onContentHeight?(cached)
            }
        }
        .onAppear { if let cached = WebMarkdownRenderer.shared.cachedHeight(markdown: markdown, style: style, width: width) { onContentHeight?(cached) } }
    }
}

/// A `WebMarkdownUIView` that follows its own place on screen (`WebMarkdownPlaces`).
struct WebMarkdownRepresentable: UIViewRepresentable {
    let markdown: String
    let style: WebMarkdownRenderer.Style
    let contentHeight: CGFloat
    var textSize: DynamicTypeSize = .large
    var onTap: (() -> Void)?
    let onHeight: (CGFloat) -> Void

    func makeUIView(context: Context) -> WebMarkdownUIView {
        let view = WebMarkdownUIView()
        view.followsGeometry = true
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: WebMarkdownUIView, context: Context) {
        view.style = style
        view.onHeight = onHeight
        view.onTap = onTap
        view.show(markdown, contentHeight: contentHeight)
    }

    static func dismantleUIView(_ view: WebMarkdownUIView, coordinator: ()) {
        view.followsGeometry = false
        view.clear()
    }
}
#endif
