#if os(iOS)
import CmuxMobileModel
import SwiftUI
import Synchronization
import UIKit
import WebKit

/// The Feed's markdown renderer (PLAN, SPEC 8.2): full GFM + TeX in a
/// non-scrolling `WKWebView`. Each live `WKWebView` is its own
/// `com.apple.WebKit.WebContent` process (about 13 MB), so the renderer is the
/// one owner of every web view and holds at most `engineCap` of them:
/// - a web view is shown only through a `WebMarkdownUIView` host, which takes
///   one (`lease`) only while its owner lets it (on screen) and gives it back
///   (`giveBack`) when it leaves; at the cap, one held by a host off screen
///   is taken back first;
/// - a few given-back web views stay ready (`maxIdle`), the template loaded
///   (scripts parsed once per view): new content is a JS call, never a page load;
/// - heights measured in JS (sync on render, then `ResizeObserver`) and cached
///   by (content, style, width, text size); `prefetchHeights` and `measure`
///   measure ahead off screen with one web view, the measurer, so a row the
///   Feed prefetches comes in at its height and its paint never resizes it.
@MainActor
public final class WebMarkdownRenderer {
    public static let shared = WebMarkdownRenderer()

    public enum Style: String, Sendable {
        /// Body 17, line pitch ~27 (Feed cells, transcript math).
        case body
        /// Subheadline (compact previews).
        case compact
    }

    /// One configuration family for every view. A shared pool does not share a WebContent process
    /// (each live `WKWebView` gets its own since iOS 15): the cap below is what bounds them.
    let processPool = WKProcessPool()
    private var idle: [PooledWebView] = []
    private var heights: [HeightKey: CGFloat] = [:]
    /// Given-back web views kept ready; the rest are released, and their processes exit.
    private let maxIdle = 6
    private var measurer: PooledWebView?
    /// The most web views the app may hold at once. Each live `WKWebView` is its own
    /// `com.apple.WebKit.WebContent` process (about 13 MB), whatever the process pool says.
    public static let engineCap = 16
    /// Hosts holding a web view now (weak: a host that goes takes its web view with it).
    private let holders = NSHashTable<WebMarkdownUIView>.weakObjects()
    /// The hosts holding a web view now (tests).
    var hostViews: [WebMarkdownUIView] { holders.allObjects }

    /// What the renderer's web views are doing now (tests and the DEBUG census read it).
    public struct Census: Sendable, Equatable, CustomStringConvertible {
        /// Web views alive (made and not yet deallocated): one WebContent process each.
        public var live: Int
        /// The most alive at once since the last `resetPeak()`.
        public var peak: Int
        /// Ready in the pool, held by nothing else.
        public var idle: Int
        /// The off-screen measurer (0 or 1).
        public var measuring: Int
        /// Made and deallocated since launch.
        public var created: Int
        public var destroyed: Int
        /// Hosts holding one now (`WebMarkdownUIView`); `held` above it is web views no host holds that are
        /// not yet deallocated (a JavaScript call in flight keeps one a moment).
        public var hosts: Int
        /// Held by a host (a Feed row, a transcript block): alive, not idle, not the measurer.
        public var held: Int { live - idle - measuring }

        public var description: String {
            "live=\(live) peak=\(peak) held=\(held) hosts=\(hosts) idle=\(idle) measuring=\(measuring) created=\(created) destroyed=\(destroyed)"
        }
    }

    private var peak = 0

    public var census: Census {
        let live = Self.live
        peak = max(peak, live)
        return Census(live: live, peak: peak, idle: idle.count, measuring: measurer == nil ? 0 : 1,
                      created: PooledWebView.made.load(ordering: .relaxed),
                      destroyed: PooledWebView.made.load(ordering: .relaxed) - live,
                      hosts: holders.allObjects.count)
    }

    /// Starts the peak again from the web views alive now.
    public func resetPeak() {
        peak = Self.live
    }

    private static var live: Int { PooledWebView.alive.load(ordering: .relaxed) }

    /// Every web view is made here, under the cap, so the peak sees each one.
    private func make() -> PooledWebView? {
        guard Self.live < Self.engineCap else { return nil }
        let view = PooledWebView(renderer: self)
        peak = max(peak, Self.live)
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
            guard let view = make() else { return }
            idle.append(view)
        }
    }

    // MARK: Lending web views

    /// A web view for `host` to show, or nil when the app holds `engineCap` and none comes free (the host
    /// keeps its native fallback). At the cap a web view held by a host that is not on screen is taken back.
    func lease(for host: WebMarkdownUIView) -> PooledWebView? {
        if idle.isEmpty, Self.live >= Self.engineCap { reclaim(sparing: host) }
        guard let view = idle.popLast() ?? make() else { return nil }
        holders.add(host)
        return view
    }

    /// `host` no longer shows `view`: it is ready for the next host, or released (its process exits).
    func giveBack(_ view: PooledWebView, from host: WebMarkdownUIView) {
        holders.remove(host)
        recycle(view)
    }

    private func recycle(_ view: PooledWebView) {
        view.reset()
        view.removeFromSuperview()
        if idle.count < maxIdle { idle.append(view) }
        // A measurement may be waiting for a web view.
        pumpMeasure()
    }

    /// At the cap: hosts that are not on screen give theirs back until one is free.
    private func reclaim(sparing host: WebMarkdownUIView?) {
        for holder in holders.allObjects where holder !== host && !holder.isOnScreen {
            holder.engine = .none
            if !idle.isEmpty { return }
        }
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

    /// Measures heights off screen ahead of display.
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
            // Done: the measurer is an ordinary ready web view again.
            if let measurer {
                self.measurer = nil
                recycle(measurer)
            }
            return
        }
        // At the cap the queue waits for a web view to come back.
        if measurer == nil {
            if idle.isEmpty, Self.live >= Self.engineCap { reclaim(sparing: nil) }
            measurer = idle.popLast() ?? make()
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

    // MARK: Native stand-in

    /// What a web body says as plain text (VoiceOver, and the fallback before its web view paints):
    /// the markdown with its math delimiters dropped.
    public nonisolated static func plainText(_ markdown: String) -> String {
        markdown.replacingOccurrences(of: "$$", with: "").replacingOccurrences(of: "$", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// WebKit owns range selection in rendered math. Append the same surrounding message actions
/// as a native label when WebKit asks its responder chain to build the edit menu.
private final class MarkdownWebView: WKWebView {
    var selectionMenuRows: SelectionMenuRows?

    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .context, let rows = selectionMenuRows?(self), !rows.isEmpty else { return }
        builder.insertChild(UIMenu(options: .displayInline, children: rows), atEndOfMenu: .root)
    }
}

/// One reusable web view. Holds the template, routes height messages to the current owner.
@MainActor
final class PooledWebView: UIView, WKNavigationDelegate {
    /// Web views alive and made since launch (`WebMarkdownRenderer.census`).
    nonisolated static let alive = Atomic<Int>(0)
    nonisolated static let made = Atomic<Int>(0)

    fileprivate let webView: MarkdownWebView
    private var isReady = false
    private var pending: (() -> Void)?
    var onHeight: ((CGFloat) -> Void)?
    /// The body last asked for has drawn (two frames after its render): the view shows from then on.
    var onPainted: (() -> Void)?
    /// The web process ended and the page reloads: what it showed is gone.
    var onLostContent: (() -> Void)?
    var onTap: (() -> Void)? { didSet { updateInteraction() } }
    var allowsTextSelection = false {
        didSet {
            webView.allowsLinkPreview = !allowsTextSelection
            updateInteraction()
        }
    }

    var selectionMenuRows: SelectionMenuRows? {
        get { webView.selectionMenuRows }
        set { webView.selectionMenuRows = newValue }
    }

    private func updateInteraction() {
        let interactive = allowsTextSelection || onTap != nil
        webView.isUserInteractionEnabled = interactive
        isUserInteractionEnabled = interactive
    }
    private(set) var renderedKey: String?
    private var renderToken = 0
    /// The last render has drawn.
    private(set) var isPainted = false

    init(renderer: WebMarkdownRenderer) {
        let configuration = WKWebViewConfiguration()
        configuration.processPool = renderer.processPool
        configuration.suppressesIncrementalRendering = false
        configuration.dataDetectorTypes = []
        let controller = WKUserContentController()
        configuration.userContentController = controller
        webView = MarkdownWebView(frame: CGRect(x: 0, y: 0, width: 360, height: 100), configuration: configuration)
        super.init(frame: .zero)
        controller.add(MessageProxy(owner: self), name: "cmuxMobile")
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isUserInteractionEnabled = false
        webView.navigationDelegate = self
        // The host speaks the body as plain text: an accessibility query never walks the web process's tree.
        accessibilityElementsHidden = true
        clipsToBounds = true
        isUserInteractionEnabled = false
        addSubview(webView)
        if let directory = WebMarkdownRenderer.resourceDirectory {
            webView.loadFileURL(directory.appendingPathComponent("template.html"), allowingReadAccessTo: directory)
        }
        Self.alive.add(1, ordering: .relaxed)
        Self.made.add(1, ordering: .relaxed)
    }

    deinit {
        Self.alive.subtract(1, ordering: .relaxed)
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
        switch type {
        case "ready":
            isReady = true
            let work = pending
            pending = nil
            work?()
        case "tap":
            onTap?()
        case "height":
            if let value = message["height"] as? Double {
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
        let token = renderToken
        isPainted = false
        // A recycled view still shows its previous body until the new one paints: hide it until then
        // (the host's fallback shows meanwhile).
        webView.alpha = 0
        let work = { [weak self] in
            guard let self else { return }
            let json = (try? JSONEncoder().encode([markdown])).flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
            let script = "cmuxMobileRender(\(json)[0], \(style == .compact), \(self.allowsTextSelection), \(token))"
            self.webView.evaluateJavaScript(script) { result, _ in
                let height = (result as? Double).map { CGFloat($0) } ?? (result as? Int).map { CGFloat($0) }
                MainActor.assumeIsolated {
                    completion?(height)
                    // A page that draws no frame (its process throttled) still shows: a bounded wait, not
                    // a synchronization; `painted` normally comes first.
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(400))
                        self?.painted(token)
                    }
                }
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

    /// The page drew render `token` (`painted`, posted two animation frames after it): show it, in the same
    /// transaction as the host hides its fallback, so no frame is blank.
    private func painted(_ token: Int) {
        guard token == renderToken, !isPainted else { return }
        isPainted = true
        webView.alpha = 1
        onPainted?()
    }

    func reset() {
        onHeight = nil
        onTap = nil
        onPainted = nil
        onLostContent = nil
        allowsTextSelection = false
        webView.selectionMenuRows = nil
        renderedKey = nil
        contentHeight = 0
        // No clearing render: the next `render` hides the view until its own
        // content paints, and a JavaScript call per recycled cell cost the
        // scroll a round trip to the web process.
    }

    /// What the view shows: content, style and the text size it laid out at.
    static func key(markdown: String, style: WebMarkdownRenderer.Style) -> String {
        "\(style.rawValue)\u{0}\(WebMarkdownRenderer.textSizeKey)\u{0}\(markdown)"
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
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
        // A cmux link (`cmux://tab/…`) opens what it names in the app.
        if CmuxLinkOpener.shared.open(url) { return }
        if let scheme = url.scheme?.lowercased(), ["http", "https", "mailto", "tel", "sms", "facetime"].contains(scheme) {
            UIApplication.shared.open(url)
        } else {
            onTap?()
        }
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
/// views, and only while its owner lets it (`engine`): the Feed list for its rows, the host's own place on
/// screen for SwiftUI. Until its web view has drawn the current body, or while it holds none, a native
/// fallback (the body's plain text) stands in at the same height, so neither the attach nor the swap
/// moves anything or blanks a frame. VoiceOver and XCTest read the body's plain text from the host, never
/// the web process's tree.
@MainActor
public final class WebMarkdownUIView: UIView {
    /// What the host may do with a web view; its owner decides.
    public enum Engine: Sendable, Equatable {
        /// Holds none, and gives back one it holds: off screen, parked for reuse, made by an accessibility walk,
        /// for sizing or for a prefetch.
        case none
        /// Keeps one it holds and takes none (the list is moving).
        case keep
        /// May take one now (on screen, the list settled).
        case attach
    }

    /// What the host may do with a web view (it takes or gives back one at once). Let attach while it holds
    /// none (the renderer was at its cap), it tries again each time it is told.
    public var engine: Engine = .none {
        didSet { if engine != oldValue || (engine == .attach && web == nil) { sync() } }
    }
    public var onHeight: ((CGFloat) -> Void)?
    /// A tap on the body (nil: the web view takes no touches unless it allows text selection).
    public var onTap: (() -> Void)? {
        didSet { if (onTap == nil) != (oldValue == nil) { web.map(wireTap) } }
    }
    public var style: WebMarkdownRenderer.Style = .body
    private var allowsTextSelection = false
    private var selectionMenuRows: SelectionMenuRows?

    private var web: PooledWebView?
    private var markdown: String?
    private var contentHeight: CGFloat = 0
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
    /// renders it when the host holds one, the fallback (`fallback`, else the plain text) shows it meanwhile.
    public func show(_ markdown: String, contentHeight: CGFloat, fallback text: NSAttributedString? = nil) {
        self.contentHeight = contentHeight
        if self.markdown != markdown || (text != nil && fallbackSource !== text) {
            fallbackSource = text
            fallbackRevision &+= 1
            fallback.attributedText = text ?? Self.fallbackText(markdown, style: style)
            accessibilityLabel = text?.string ?? WebMarkdownRenderer.plainText(markdown)
        }
        self.markdown = markdown
        layoutParts()
        sync()
    }

    /// Text selection in the web view, with the message's own actions after WebKit's.
    func setSelection(_ allows: Bool, menuRows: SelectionMenuRows?) {
        allowsTextSelection = allows
        selectionMenuRows = allows ? menuRows : nil
        if let web { web.selectionMenuRows = selectionMenuRows }
    }

    /// Shows nothing and holds no web view.
    public func clear() {
        markdown = nil
        fallbackSource = nil
        accessibilityLabel = nil
        release()
        fallback.isHidden = true
    }

    /// Holds a web view.
    public var isShowing: Bool { web != nil }
    /// The native fallback shows (it does until a web view has drawn the body: never a blank frame).
    public var isShowingFallback: Bool { !fallback.isHidden }
    /// Its web view has drawn the current body (the fallback is hidden).
    public var isPainted: Bool { web?.isPainted == true && fallback.isHidden }

    /// Takes, keeps or gives back a web view as `engine` says, and renders the body into the one it holds.
    private func sync() {
        guard let markdown else { return release() }
        switch engine {
        case .none: release()
        case .keep: break
        case .attach: if web == nil { take() }
        }
        guard let web else {
            fallback.isHidden = false
            return
        }
        web.contentHeight = contentHeight
        web.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(contentHeight, bounds.height))
        let selectionChanged = web.allowsTextSelection != allowsTextSelection
        if selectionChanged { web.allowsTextSelection = allowsTextSelection }
        if selectionChanged || web.renderedKey != PooledWebView.key(markdown: markdown, style: style) {
            fallback.isHidden = false
            // The page lays out at the column's width before it renders, not at the view's last one.
            web.layoutIfNeeded()
            web.render(markdown: markdown, style: style)
        } else if !web.isPainted {
            fallback.isHidden = false
        }
    }

    private func take() {
        guard let view = WebMarkdownRenderer.shared.lease(for: self) else { return }
        web = view
        insertSubview(view, belowSubview: fallback)
        view.selectionMenuRows = selectionMenuRows
        view.onHeight = { [weak self] height in
            guard let self, let markdown = self.markdown else { return }
            WebMarkdownRenderer.shared.store(height: height, markdown: markdown, style: self.style, width: self.bounds.width)
            self.onHeight?(height)
        }
        wireTap(view)
        view.onPainted = { [weak self] in self?.fallback.isHidden = true }
        view.onLostContent = { [weak self] in
            self?.fallback.isHidden = false
            self?.sync()
        }
    }

    private func wireTap(_ view: PooledWebView) {
        view.onTap = onTap == nil ? nil : { [weak self] in self?.onTap?() }
    }

    /// Gives the web view back to the renderer (the fallback shows instead).
    private func release() {
        guard let web else { return }
        self.web = nil
        fallback.isHidden = markdown == nil
        WebMarkdownRenderer.shared.giveBack(web, from: self)
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        layoutParts()
        if followsGeometry { scheduleGeometry() }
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

    /// The fallback for a body with no Feed layout of its own (SwiftUI): the plain text in the style's font.
    static func fallbackText(_ markdown: String, style: WebMarkdownRenderer.Style) -> NSAttributedString {
        let font = UIFont.preferredFont(forTextStyle: style == .compact ? .subheadline : .body)
        return NSAttributedString(string: WebMarkdownRenderer.plainText(markdown), attributes: [.font: font, .foregroundColor: UIColor.label])
    }

    // MARK: On screen

    /// Some of the host shows: in a window, not hidden, its frame meeting the window and the scroll view it
    /// moves in. A cell an accessibility walk made for a row off screen sits outside both.
    public var isOnScreen: Bool {
        guard let window, bounds.width > 0, bounds.height > 0 else { return false }
        var view: UIView? = self
        while let current = view {
            if current.isHidden { return false }
            view = current.superview
        }
        guard convert(bounds, to: window).intersects(window.bounds) else { return false }
        if let scroller { return convert(bounds, to: scroller).intersects(scroller.bounds) }
        return true
    }

    /// SwiftUI's host (transcript math) decides for itself: a web view while some of it is on screen, none
    /// once it is not. It follows the scroll view it moves in.
    var followsGeometry = false {
        didSet { followScrollView() }
    }
    private weak var scroller: UIScrollView?
    private var scrollObservation: NSKeyValueObservation?

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        // Out of every window (a cell the table let go, a screen that closed): none, whoever owns the host. The
        // owner grants one again when it shows.
        if window == nil { engine = .none }
        guard followsGeometry else { return }
        followScrollView()
        // Into a window: decide once SwiftUI has placed it (a new view sits at the origin, on screen, until its
        // first layout pass moves it).
        if window != nil { scheduleGeometry() }
    }

    private var geometryScheduled = false

    /// Decides after the current layout pass, once per run-loop turn.
    private func scheduleGeometry() {
        guard !geometryScheduled else { return }
        geometryScheduled = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.geometryScheduled = false
                self.evaluateGeometry()
            }
        }
    }

    private func followScrollView() {
        var found: UIScrollView?
        if followsGeometry, window != nil {
            var view = superview
            while let current = view, found == nil {
                found = current as? UIScrollView
                view = current.superview
            }
        }
        guard found !== scroller || (found == nil && scrollObservation != nil) else { return }
        scroller = found
        scrollObservation = found?.observe(\.contentOffset, options: []) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.scheduleGeometry() }
        }
    }

    private func evaluateGeometry() {
        guard followsGeometry else { return }
        engine = isOnScreen ? .attach : .none
    }
}

/// SwiftUI host. `collapsedHeight` caps the visible height; `isExpanded`
/// lifts the cap (the frame change animates; the web view never re-lays out).
public struct WebMarkdownView: View {
    let markdown: String
    let style: WebMarkdownRenderer.Style
    var collapsedHeight: CGFloat?
    var isExpanded: Bool
    let allowsTextSelection: Bool
    var onContentHeight: ((CGFloat) -> Void)?
    var onTap: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var measured: CGFloat?
    @State private var width: CGFloat = WebMarkdownRenderer.shared.lastWidth

    public init(
        markdown: String, style: WebMarkdownRenderer.Style = .body, collapsedHeight: CGFloat? = nil,
        isExpanded: Bool = false, allowsTextSelection: Bool = false, onTap: (() -> Void)? = nil, onContentHeight: ((CGFloat) -> Void)? = nil
    ) {
        self.onTap = onTap
        self.allowsTextSelection = allowsTextSelection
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
        WebMarkdownRepresentable(markdown: markdown, style: style, contentHeight: full, textSize: dynamicTypeSize,
                                 allowsTextSelection: allowsTextSelection, onTap: onTap) { height in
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
        .accessibilityElement()
        .accessibilityLabel(Text(WebMarkdownRenderer.plainText(markdown)))
    }
}

/// A `WebMarkdownUIView` that follows its own place on screen: a web view while it shows, none after.
struct WebMarkdownRepresentable: UIViewRepresentable {
    let markdown: String
    let style: WebMarkdownRenderer.Style
    let contentHeight: CGFloat
    var textSize: DynamicTypeSize = .large
    var allowsTextSelection = false
    @Environment(\.selectionMenuRows) var menuRows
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
        view.setSelection(allowsTextSelection, menuRows: menuRows)
        view.show(markdown, contentHeight: contentHeight)
    }

    static func dismantleUIView(_ view: WebMarkdownUIView, coordinator: ()) {
        view.clear()
    }
}
#endif
