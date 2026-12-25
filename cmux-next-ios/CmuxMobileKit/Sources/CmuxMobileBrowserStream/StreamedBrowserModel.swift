import CmuxMobileTransport
import CmuxSurfaceLatency
import enum CmuxMobileModel.UserFacingError
import CoreGraphics
import Foundation
import Observation
import os

private let log = Logger(subsystem: "dev.cmux.mobile", category: "browser-stream")

/// What a browser tab's toolbar shows and does, whether the page is a local
/// web view or a Mac browser streamed as video.
@MainActor
public protocol BrowserTabState: AnyObject {
    var url: URL? { get }
    var title: String { get }
    var canGoBack: Bool { get }
    var canGoForward: Bool { get }
    var isLoading: Bool { get }
    var progress: Double { get }
    var host: String { get }
    func goBack()
    func goForward()
    func reloadOrStop()
    func navigate(to text: String)
    func takeSnapshot()
}

extension BrowserTabState {
    /// Schemes the address bar hands the Mac as typed. The Mac decides what loads and says
    /// why it refuses the rest (`rb.navigate.refused`, PROTOCOL.md `browser`), so a typed
    /// `javascript:` or `chrome:` is never turned into a search.
    static var macSchemes: Set<String> {
        ["file", "data", "blob", "view-source", "about", "javascript", "chrome", "chrome-extension", "devtools", "mailto", "tel"]
    }

    /// A URL, a Mac path (`/Users/...`, a `file:` URL), a bare host, or a search.
    public static func url(for text: String) -> URL? {
        if text.isEmpty { return nil }
        if text.hasPrefix("/"), !text.hasPrefix("//") { return URL(filePath: text, directoryHint: .inferFromPath) }
        // `localhost:3000`, `mac.local:8080/x`: a host and port, on the web.
        if !text.contains(" "), let match = text.wholeMatch(of: /([A-Za-z0-9.-]+):[0-9]{1,5}(\/.*)?/),
           !macSchemes.contains(String(match.1).lowercased()) {
            return URL(string: "http://\(text)")
        }
        if let url = URL(string: text), let scheme = url.scheme?.lowercased() {
            if ["http", "https"].contains(scheme) || macSchemes.contains(scheme) { return url }
            // Another app's address (`zoommtg://...`): the Mac says it does not open those.
            if text.dropFirst(scheme.count).hasPrefix("://") { return url }
        }
        if !text.contains(" "), text.contains("."), let url = URL(string: "https://\(text)") { return url }
        var components = URLComponents(string: "https://duckduckgo.com/")
        components?.queryItems = [URLQueryItem(name: "q", value: text)]
        return components?.url
    }

    /// Safari's short label (TabsKitAddress.displayLabel(for:) is the toolbar's): the host,
    /// or a local file's name, never a whole `file:` path.
    static func displayHost(_ url: URL?) -> String {
        if let url, url.isFileURL { return url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent }
        guard let host = url?.host() else { return url?.absoluteString ?? "" }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

/// The page view's find bar, as the model drives it.
@MainActor
protocol StreamedBrowserFindBar: AnyObject {
    /// Shows the bar (Find… in the page menu, Cmd-F).
    func present()
    /// The model's ``StreamedBrowserModel/findResult`` changed: the bar's count follows.
    func resultsChanged()
}

/// A browser tab whose page runs on the Mac (its browser host, the CEF fork
/// the cmux-next app uses for remote tabs) and streams here as H.264 video
/// over the link's `browser` service. Touches, scrolls and typing go back as
/// `cmux.rb/1` input; `rb.page` drives the toolbar. The page is laid out at
/// this phone's size (`rb.open` / `rb.screen`).
@MainActor
@Observable
public final class StreamedBrowserModel: BrowserTabState {
    public enum Phase: Equatable, Sendable {
        case connecting
        case live
        case waiting(String)
        /// The Mac cannot stream browser tabs (its build has no browser host).
        case unavailable
    }

    /// The tab's key for its Mac browser host (a new workspace's page keeps
    /// its placeholder tab's key after the Mac names the tab).
    public let tab: String
    public private(set) var url: URL?
    public private(set) var title = ""
    public private(set) var canGoBack = false
    public private(set) var canGoForward = false
    public private(set) var isLoading = false
    public var progress: Double { isLoading ? 0.5 : 1 }
    public private(set) var phase: Phase = .connecting
    /// Why the Mac did not load an address (the address bar's, or a link's inside the
    /// page): shown over the page until the next navigation or a tap.
    public private(set) var notice: String?
    /// The page's focused text field (`rb.text_input`): the keyboard rises for it.
    public private(set) var field: StreamedBrowserField?
    /// The page's software keyboard shows (or is asked for). A Keyboard button sets it: the
    /// page's own, or the one in the browser's bottom row with the horizontal tabs. The page
    /// itself, its key bar's Hide Keyboard and a swipe down clear it.
    public var keyboard = false
    /// The newest numbers for the overlay: frames per second, kbit/s,
    /// capture-to-decoded latency (median of the last second), decode time.
    public private(set) var meter = Meter()
    /// The last shown picture for the grid card.
    public private(set) var snapshot: CGImageBox?
    /// Hears each picture this page's own stream gives its card (`takeSnapshot`): the directory
    /// keeps it on disk for the card after a relaunch.
    @ObservationIgnored var snapshotTaken: (@MainActor (CGImageBox) -> Void)?
    /// Called as this page starts to open its stream: a card capture in flight ends at once, so
    /// the page the person opens never waits behind it for a browser host on the Mac.
    @ObservationIgnored var willOpen: (@MainActor () -> Void)?
    /// The page's own background: one steady color for everything around the picture (the screen
    /// above it under the toolbar and status bar, below and beside it, the toolbar's own light or
    /// dark). The Mac reads it from the page (`rb.page` `background`: `<html>`'s background, else
    /// `<body>`'s, else `theme-color`), so it changes only when the page's property does (a new
    /// page, a theme switch), never with what the frames show (Aziz, 2026-12-07: a header or a
    /// scroll turned it "a lot" of colors). A Mac from before `background`: the top of one picture
    /// after each page load, held until the next. Nil before the first; a new document keeps the
    /// last page's color until its own arrives.
    public private(set) var topColor: CGColor?
    /// The Mac says the page's background this session (an `rb.page` carried `background`): no
    /// picture is read for it.
    @ObservationIgnored private var macReportsBackground = false
    /// The address a picture was last read for (a Mac without `background`): once per page load
    /// (an `rb.page` that is loading clears it).
    @ObservationIgnored private var sampledAddress: String?
    /// A picture's top is asked for and not read yet.
    @ObservationIgnored private var sampleAsked = false
    /// An `rb.page` arrived this session: until one does, nothing says whether this Mac reports the
    /// page's background, so no picture is read (a new tab's first frames come before its first
    /// `rb.page`).
    @ObservationIgnored private var pageSeen = false
    /// The page drew a picture of its own (not held by a freeze). Until it does,
    /// a tab opening with a frozen frame keeps that frame over the page
    /// (`coversWithSnapshot`), as Safari keeps a tab's last frame while it loads.
    public private(set) var showsPicture = false
    /// The page holds the picture it showed (`freeze`).
    @ObservationIgnored public private(set) var isFrozen = false
    @ObservationIgnored private var closedForGood = false
    /// The page's open `<select>` popup (`rb.menu.show` of kind `select`): the page shows
    /// its options until the person picks or cancels, or the page closes it.
    public private(set) var selectMenu: OpenMenu?
    /// The page's open JavaScript dialog (`rb.dialog.show`), until it is answered or the
    /// page closes it itself (`rb.dialog.cancel`).
    public private(set) var dialog: OpenDialog?
    /// The page's context menu for the long press in progress (`rb.menu.show` of kind
    /// `context`); the page view hands it to the system menu.
    @ObservationIgnored public private(set) var contextMenu: OpenMenu?
    /// Called when the page's context menu arrives (or the wait for it ends with none).
    @ObservationIgnored private var contextMenuWaiters: [@MainActor (OpenMenu?) -> Void] = []
    /// A long press asked the page for its menu and it has not come yet.
    @ObservationIgnored private var contextMenuAsked = false
    /// Which long press the running wait belongs to (a later press has its own).
    @ObservationIgnored private var contextMenuAsk = 0
    /// Find in page: the running search's results (`rb.find.result`), nil while no search
    /// has reported (none running, or its first result has not come).
    @ObservationIgnored public private(set) var findResult: RemoteBrowserFindResult?
    /// The query of the running search ("" when none runs).
    @ObservationIgnored public private(set) var findQuery = ""
    /// The page view's find bar: told when results arrive, asked to show (the page
    /// menu's Find…). Set by the page view.
    @ObservationIgnored weak var findBar: (any StreamedBrowserFindBar)?
    /// Opens a page's new tab or window (`rb.open_tab`) beside this tab: the new tab's id,
    /// or nil when none opened. Nil: the phone refuses every one.
    @ObservationIgnored public var openTab: (@MainActor (RemoteBrowserOpenTab) async -> String?)?

    /// A menu the page opened and its token (tokens restart with each stream session).
    public struct OpenMenu: Equatable, Sendable, Identifiable {
        public var token: UInt64
        public var menu: RemoteBrowserMenu
        public var id: UInt64 { token }
    }

    public struct OpenDialog: Equatable, Sendable {
        public var token: UInt64
        public var dialog: RemoteBrowserDialog
    }
    public var host: String { Self.displayHost(url) }

    @ObservationIgnored public let decoder = BrowserVideoDecoder()
    /// What this stream shows, for the `stream_*` latency surfaces (OBSERVABILITY.md): a Mac
    /// browser page (the default), a Mac phone tab's simulator, or a Cloud machine's desktop.
    /// The directory sets it when it makes the model.
    @ObservationIgnored var streamKind: StreamKind = .browser {
        didSet { quality = StreamQualityTracker(kind: streamKind, mode: .onChange) }
    }
    /// Start, fps, freezes, decode drops, bitrate and frame age of this stream while it is on
    /// screen, as numbers in memory; they leave as a summary when the page is hidden or closed,
    /// and once a minute from a frame.
    @ObservationIgnored private var quality = StreamQualityTracker(kind: .browser, mode: .onChange)
    @ObservationIgnored private var qualityFlushedAt: UInt64 = 0
    @ObservationIgnored var latency: SurfaceLatencyReporter = .shared
    static let qualityFlushInterval: UInt64 = 60_000_000_000
    @ObservationIgnored let wire = RemoteBrowserWire()
    @ObservationIgnored private let open: @Sendable (_ sink: any BrowserStreamSink, _ tab: String, _ url: URL?) async throws -> any BrowserStreamConnection
    @ObservationIgnored private var connection: (any BrowserStreamConnection)?
    @ObservationIgnored private var sink: Sink?
    @ObservationIgnored private var screen: RemoteBrowserWire.Screen?
    @ObservationIgnored private var appliedScreen: RemoteBrowserWire.Screen?
    @ObservationIgnored private var screenSeq = 0
    @ObservationIgnored private var welcomed = false
    /// The page is on screen and the app is active: its stream keeps the
    /// WebRTC media session beside a WireGuard link open (verify/hybrid-link.md).
    /// Pages showing this model now: a tab's new page can appear before its
    /// old one disappears (a new workspace's tab getting the Mac's id), and a
    /// page that was never shown (a neighbour laid out ahead) is not on screen.
    @ObservationIgnored private var shownBy = 0
    private var onScreen: Bool { shownBy > 0 }
    @ObservationIgnored private var appActive = true
    private var visible: Bool { onScreen && appActive }
    @ObservationIgnored private var connecting = false
    /// Opens again after the Mac stopped the page (its host limit) while no
    /// frame came in between: two, then the page waits for Reopen, so two
    /// viewers can never take one page back and forth forever.
    @ObservationIgnored private var autoReopens = 0
    /// When the page last started showing frames: the reopen count is
    /// forgiven only after it stayed live a while, so two viewers evicting
    /// each other stop after two rounds (review finding 2).
    @ObservationIgnored private var liveSince: ContinuousClock.Instant?
    static let forgiveAfter: Duration = .seconds(20)
    /// A stream opened while hidden (it said so after its `rb.open`): the
    /// directory reminds the Mac which tab is shown, so the lane goes back.
    @ObservationIgnored var openedHidden: (@MainActor () -> Void)?
    static let maxAutoReopens = 2
    /// The stream closed and only ``reopen()`` (or showing the page again)
    /// opens it: the Mac stopped the page, or another viewer took it.
    public private(set) var canReopen = false
    @ObservationIgnored private var samples: [Meter.Sample] = []
    /// A shown page that stopped (no picture after a keyframe was asked for):
    /// asks again, restarts the decoder, then opens the stream again.
    @ObservationIgnored private var watchdog = BrowserStallWatchdog()
    @ObservationIgnored private var watchdogTask: Task<Void, Never>?
    /// How often the watchdog looks (tests replace it).
    @ObservationIgnored var watchdogTick: @Sendable () async throws -> Void = {
        try await ContinuousClock().sleep(for: .seconds(1))
    }
    /// What this stream last said of its host (`host.heard`); nil: nothing yet, or an older Mac.
    /// Kept beside the watchdog, which starts over each time the page is shown.
    @ObservationIgnored private var hostLive: Bool?
    /// The stream is being opened again after a stall: the page says so.
    @ObservationIgnored private var reconnecting = false
    /// A link came up while this stream was open or opening (``linkCameUp()``); forgotten
    /// when a stream opens after it.
    @ObservationIgnored private var newerLinkUp = false
    /// Reconnects after a stall that brought no picture back: after
    /// ``maxStallReconnects`` in a row the page waits for Reopen instead of cycling.
    /// A reconnect that drew again worked, so it is forgotten at its first picture:
    /// what stalled was the link (the Mac unreachable for a while), not the page
    /// (2026-12-13: four 20 s stalls 12 s apart ended a page that came back each time).
    @ObservationIgnored private var stallReconnects = 0
    /// The last reconnect followed a stall (not the Mac ending the stream, `eof`): its first
    /// picture forgives the count. A browser host that draws once and exits each time it is
    /// started is still held to ``maxStallReconnects``, forgiven only by ``forgiveAfter`` of picture.
    @ObservationIgnored private var pictureForgivesStalls = false
    static let maxStallReconnects = 3
    static var reconnectingText: String { String(localized: "Reconnecting browser…") }
    /// A Back or Forward sent and not yet committed on the Mac (finding 5 of
    /// verify/parity-mac.md): the browser reports the old history while the page loads, so
    /// until the history moved the buttons follow the step, and a second step waits for it.
    @ObservationIgnored private var history: PendingHistory?
    /// A step tapped while another was in flight: sent once that one commits.
    @ObservationIgnored private var queuedHistory: String?
    /// A phone navigation in flight: the browser reports the old page (`about:blank` for a new
    /// tab) while it loads, which must not replace the address the person asked for.
    @ObservationIgnored private var navigating: (target: URL, from: URL?)?

    struct PendingHistory {
        var op: String
        var from: URL?
        var sawLoading = false
        var since: ContinuousClock.Instant
    }

    /// How long a sent step holds the next one back when the Mac never reports it (a page
    /// that does not load); a UI bound, not synchronization.
    static let historyHold: Duration = .seconds(2)

    public struct Meter: Equatable, Sendable {
        struct Sample: Equatable, Sendable {
            var at: UInt64
            var bytes: Int
            var latency: Int64?
            var decode: UInt32
        }

        public var fps = 0
        public var kbps = 0
        public var latencyMillis: Double?
        public var decodeMillis: Double = 0
        public var width: Int32 = 0
        public var height: Int32 = 0
        public var frames: UInt64 = 0
        /// How the frames travel: "track" (WebRTC video track) or "channel".
        public var carrier = "channel"
        public var trackDropped: UInt64 = 0
        public var trackRecovered: UInt64 = 0
    }

    /// `open` opens the `browser` service on the current link.
    public convenience init(tab: String, url: URL?, open: @escaping @Sendable (_ sink: any BrowserStreamSink) async throws -> any BrowserStreamConnection) {
        self.init(tab: tab, url: url) { sink, _, _ in try await open(sink) }
    }

    /// `open` opens the `browser` service on the current link, at the page's
    /// current address (the Mac starts the page there when its host is gone).
    public init(tab: String, url: URL?, open: @escaping @Sendable (_ sink: any BrowserStreamSink, _ tab: String, _ url: URL?) async throws -> any BrowserStreamConnection) {
        self.tab = tab
        self.url = url
        self.open = open
        let decoder = decoder
        decoder.shown = { [weak self] shown in
            Task { @MainActor in self?.note(shown) }
        }
        decoder.topColorSampled = { [weak self] color in
            let color = UncheckedColor(color)
            Task { @MainActor in self?.sampled(color.value) }
        }
    }

    /// The page view's size changed (and on first layout): lays the page out
    /// at the phone's size, and connects when not yet connected.
    public func layout(points: CGSize, screenScale: Double) {
        guard points.width > 10, points.height > 10 else { return }
        let next = RemoteBrowserWire.Screen(points: points, screenScale: screenScale)
        guard next != screen else { return }
        screen = next
        sendScreen()
        // A hidden page never opens by itself: each open takes the link's
        // media lane and a Mac host (verify/redial-video.md).
        if visible { connect() }
    }

    /// Connects when there is no stream (first layout, a new link).
    public func connect() {
        guard connection == nil, !connecting, screen != nil else { return }
        willOpen?()
        everOpened = true
        connecting = true
        newerLinkUp = false
        canReopen = false
        quality.requested(at: latency.now())
        phase = reconnecting ? .waiting(Self.reconnectingText) : .connecting
        let sink = Sink(model: self)
        self.sink = sink
        let open = open
        let tab = tab
        // A page the Mac stopped starts again where it was, not at its first address.
        // (A cmux-mobile-host restart stops every host too: the page comes back where it was.)
        let url = url.flatMap { $0.absoluteString == "about:blank" ? nil : $0 }
        log.notice("browser \(tab, privacy: .public): open at \(url?.absoluteString ?? "-", privacy: .public)")
        // task-owner: one dial per connect; the result lands on the main actor
        Task { [weak self] in
            do {
                let connection = try await open(sink, tab, url)
                self?.opened(connection, sink: sink)
            } catch {
                log.error("browser \(tab, privacy: .public): \(String(describing: error), privacy: .public)")
                if LinkErrorText.noBrowserHost(error) {
                    self?.unavailable()
                } else {
                    self?.failed(LinkErrorText.describe(error))
                }
            }
        }
    }

    /// The page appeared or disappeared. A page shown again opens when its
    /// stream is gone (a link that dropped while it was hidden, or a page the
    /// Mac stopped).
    public func setVisible(_ visible: Bool) {
        let before = self.visible
        shownBy = visible ? shownBy + 1 : max(0, shownBy - 1)
        visibilityChanged(from: before)
    }

    /// The app went to the background or came back (a page shown when the
    /// app comes back opens if its stream dropped meanwhile).
    public func setAppActive(_ active: Bool) {
        let before = visible
        appActive = active
        visibilityChanged(from: before)
        if active, isFrozen { decoder.redrawLastPicture() }
    }

    /// Closed (the tab went, or the directory reset with its link).
    public var isClosed: Bool { closedForGood }

    /// Whether the page is on screen now (and laid out): what opens again on
    /// a new link (``StreamedBrowserDirectory/linkChanged()``).
    public var isShown: Bool { visible && screen != nil }

    /// This page opened a stream since the app launched: its card is that page as the person
    /// left it, never a capture.
    @ObservationIgnored private(set) var everOpened = false

    /// The size the page was last laid out at (nil: never laid out).
    var pageScreen: RemoteBrowserWire.Screen? { screen }

    /// Tells the Mac again that this tab is shown (another tab's stream
    /// opened, and an open takes the lane).
    func reassertShown() {
        guard visible, welcomed else { return }
        send(wire.visibility(true))
    }

    /// The Mac learns which tab is shown (`rb.visibility`): the shown tab
    /// takes the link's media lane back from a hidden one (PROTOCOL.md
    /// `browser`), and a hidden page stops painting.
    private func visibilityChanged(from before: Bool) {
        guard visible != before else { return }
        connection?.setVisible(visible)
        if welcomed { send(wire.visibility(visible)) }
        // Hidden (another tab shown, the workspace left): its card shows the
        // page as it was last seen, not as it was when the grid last showed.
        if !visible, showsPicture, !isFrozen { takeSnapshot() }
        // A stream nobody sees is not frozen: its window goes out and its quiet is forgotten.
        if !visible {
            flushQuality()
            quality.pause()
        }
        updateWatch()
        // Shown again (on screen, app active) with its stream gone: open it.
        if visible { reconnect() }
    }

    /// The link changed or the page was shown: a dropped stream comes back.
    public func reconnect() {
        if connection == nil { connect() }
    }

    /// A new link is up (``StreamedBrowserDirectory/linkChanged(macID:)``): a dropped stream
    /// comes back. A stream still open rides the link before this one, which closes it a
    /// moment later (a redial that won over the link kept beside it comes up first): the
    /// page then opens on this link (``closed(code:reason:from:)``) and does not wait for the
    /// next one.
    func linkCameUp() {
        if connection == nil, !connecting { connect() } else { newerLinkUp = true }
    }

    /// The person asked for the page again (after the Mac stopped it or
    /// another viewer took it).
    public func reopen() {
        autoReopens = 0
        stallReconnects = 0
        if connection == nil { connect() }
    }

    public func close() {
        flushQuality()
        closedForGood = true
        connection?.close()
        connection = nil
        sink = nil
        updateWatch()
    }

    private func opened(_ connection: any BrowserStreamConnection, sink: Sink) {
        connecting = false
        guard self.sink === sink else {
            connection.close()
            return
        }
        self.connection = connection
        if !visible { connection.setVisible(false) }
        welcomed = false
        hostLive = nil
        let decoder = decoder
        decoder.requestKeyframe = { [weak connection, weak self] in
            connection?.requestKeyframe()
            Task { @MainActor in self?.watchdog.keyframeAsked(at: .now) }
        }
        decoder.now = { [weak connection] in connection?.nowMicros() ?? 0 }
        decoder.reset()
    }

    private func unavailable() {
        connecting = false
        reconnecting = false
        sink = nil
        phase = .unavailable
    }

    private func failed(_ reason: String) {
        connecting = false
        reconnecting = false
        sink = nil
        phase = .waiting(reason)
    }

    fileprivate func received(_ json: [String: Any], from sink: Sink) {
        guard sink === self.sink else { return }
        switch json["t"] as? String {
        case "welcome":
            welcomed = true
            // A new session says again whether its Mac reports the page's background.
            macReportsBackground = false
            pageSeen = false
            updateWatch()
            appliedScreen = nil
            // The host reports focus only when it changes: a new session starts with none.
            field = nil
            // Menu and dialog tokens restart with the session: nothing from the last one is open.
            dropPageUI()
            if let screen, let connection {
                screenSeq = 0
                try? connection.send(message: wire.open(tab: tab, viewer: "phone", screen: screen))
                // The host keeps its last viewer's visibility: a page hidden on
                // the last link (the person went to Settings to switch the
                // transport) would stay hidden, blank, under this new viewer.
                try? connection.send(message: wire.visibility(visible))
                if !visible { openedHidden?() }
                resumeFind()
            }
        case "host.heard":
            // The library: the Mac's browser host is talking, or went silent (the stall watchdog).
            guard let live = json["live"] as? Bool else { return }
            hostLive = live
            watchdog.hostHeard(live, at: .now)
        case "refused", "ended":
            phase = .waiting(json["reason"] as? String ?? "The Mac ended the page")
        case "rb.text_input":
            let next = StreamedBrowserField(json: json)
            if next != field { field = next }
        case "rb.navigate.refused":
            refused(code: json["code"] as? String, reason: json["reason"] as? String)
        case "rb.page":
            guard let page = RemoteBrowserPage(json: json) else { return }
            apply(page)
            applyBackground(page)
        case "rb.screen_applied":
            phase = .live
        case "rb.menu.show":
            guard let token = (json["token"] as? NSNumber)?.uint64Value,
                  let menu = (json["menu"] as? [String: Any]).flatMap(RemoteBrowserMenu.init(json:)) else { return }
            menuShown(OpenMenu(token: token, menu: menu))
        case "rb.menu.cancel":
            guard let token = (json["token"] as? NSNumber)?.uint64Value else { return }
            menuCancelled(token)
        case "rb.dialog.show":
            guard let token = (json["token"] as? NSNumber)?.uint64Value,
                  let dialog = (json["dialog"] as? [String: Any]).flatMap(RemoteBrowserDialog.init(json:)) else { return }
            // A new dialog replaces one still open (the host cancelled it).
            log.notice("browser \(self.tab, privacy: .public): dialog \(token) \(dialog.kind.rawValue, privacy: .public)")
            self.dialog = OpenDialog(token: token, dialog: dialog)
        case "rb.dialog.cancel":
            guard let token = (json["token"] as? NSNumber)?.uint64Value else { return }
            log.notice("browser \(self.tab, privacy: .public): dialog \(token) closed by the page (open: \(self.dialog?.token ?? 0))")
            if dialog?.token == token { dialog = nil }
        case "rb.find.result":
            // Only while a search runs: a result after Done (or before a new session's first
            // search) is for a search the find bar no longer shows.
            guard !findQuery.isEmpty, let result = RemoteBrowserFindResult(json: json) else { return }
            findResult = result
            findBar?.resultsChanged()
        case "rb.open_tab":
            guard let request = RemoteBrowserOpenTab(json: json) else { return }
            openRequestedTab(request, from: sink)
        case "rb.state" where ["crashed", "closed"].contains(json["state"] as? String ?? ""), "rb.closed":
            // The page crashed or its session closed: its dialog and menus go with it,
            // unanswered (nothing waits for an answer), as the Mac's viewer closes them.
            log.notice("browser \(self.tab, privacy: .public): page \(json["state"] as? String ?? "closed", privacy: .public); its dialog and menus close")
            dropPageUI()
        default:
            break
        }
    }

    fileprivate func closed(code: String, reason: String, from sink: Sink) {
        guard sink === self.sink else { return }
        connection = nil
        self.sink = nil
        welcomed = false
        field = nil
        dropPageUI()
        liveSince = nil
        decoder.reset()
        noRate()
        updateWatch()
        log.info("browser \(self.tab, privacy: .public) closed: \(code, privacy: .public) \(reason, privacy: .public)")
        defer { newerLinkUp = false }
        switch Self.afterClose(code: code, shown: visible, autoReopens: autoReopens) {
        case .reconnect:
            // The library's watchdog: the page stopped answering input, or the
            // channel stopped moving. A new stream, and the page says so.
            reconnectAfterStall(ended: code == "eof")
        case .reopen:
            // The Mac stopped this page to make room (its host limit): a shown
            // page opens again at once, never a frozen frame.
            autoReopens += 1
            phase = .waiting(String(localized: "Reopening the page…"))
            connect()
        case .waitForView:
            // Opens when it is shown again (``setVisible(_:)``).
            phase = .waiting(String(localized: "Reopening the page…"))
        case .offerReopen:
            canReopen = true
            phase = .waiting(code == "replaced"
                ? String(localized: "This page is open on another device.")
                : String(localized: "Your Mac stopped this page."))
        case .waitForLink:
            let refused = code == "unavailable" || code == "forbidden"
            phase = .waiting(refused ? reason : LinkError.reconnectingLine())
            // Its link went, and the next one is already up: nothing else will say so.
            if newerLinkUp, !refused, visible { connect() }
        }
    }

    enum AfterClose: Equatable { case reopen, reconnect, waitForView, offerReopen, waitForLink }

    /// What a closed stream does next. `evicted`: cmux-mobile-host's host limit
    /// stopped the page; `replaced`: another viewer opened the tab; `stalled`:
    /// the library's watchdog ended a stream that stopped answering; `eof`: the
    /// Mac ended it (its browser host went away) with the link up. A dropped
    /// link reopens when the next link is up (``StreamedBrowserDirectory``).
    static func afterClose(code: String, shown: Bool, autoReopens: Int) -> AfterClose {
        switch code {
        case "evicted":
            if !shown { return .waitForView }
            return autoReopens < maxAutoReopens ? .reopen : .offerReopen
        case "replaced":
            return .offerReopen
        case "stalled", "eof":
            // `eof`: the Mac ended the stream on a link that is still up (its
            // browser host exited or crashed); a new open starts a new host.
            return shown ? .reconnect : .waitForView
        default:
            return .waitForLink
        }
    }

    private func sendScreen() {
        guard welcomed, let screen, let connection else { return }
        screenSeq += 1
        try? connection.send(message: wire.screen(seq: screenSeq, screen))
    }

    private func note(_ shown: BrowserVideoDecoder.Shown) {
        if phase != .live { phase = .live }
        if !shown.held, !showsPicture { showsPicture = true }
        // A Mac from before `background` that has not said the page loaded yet (a page that keeps
        // loading): read the first picture, so the page is not on black until it finishes.
        if pageSeen, !macReportsBackground, topColor == nil, !sampleAsked { askForSample() }
        if reconnecting, pictureForgivesStalls { stallReconnects = 0 }
        reconnecting = false
        watchdog.pictureShown(at: .now)
        let instant = ContinuousClock.now
        if let liveSince {
            if liveSince.duration(to: instant) >= Self.forgiveAfter {
                autoReopens = 0
                stallReconnects = 0
            }
        } else {
            liveSince = instant
        }
        let now = connection?.nowMicros() ?? 0
        samples.append(.init(at: now, bytes: shown.bytes, latency: shown.latencyMicros, decode: shown.decodeMicros))
        samples.removeAll { now &- $0.at > 1_000_000 }
        var meter = Meter()
        meter.fps = samples.count
        meter.kbps = samples.reduce(0) { $0 + $1.bytes } * 8 / 1000
        let latencies = samples.compactMap(\.latency).sorted()
        meter.latencyMillis = latencies.isEmpty ? nil : Double(latencies[latencies.count / 2]) / 1000
        meter.decodeMillis = Double(samples.map(\.decode).reduce(0, +)) / Double(max(1, samples.count)) / 1000
        meter.width = shown.width
        meter.height = shown.height
        meter.frames = self.meter.frames + 1
        if let stats = connection?.stats() {
            meter.carrier = stats.videoCarrier
            meter.trackDropped = stats.trackFramesDropped
            meter.trackRecovered = stats.trackPacketsRecovered
        }
        self.meter = meter
        noteQuality(shown, meter: meter)
        if meter.frames % 30 == 1 {
            log.info("browser \(self.tab, privacy: .public): \(meter.fps) fps \(meter.kbps) kbps latency \(meter.latencyMillis ?? -1, format: .fixed(precision: 1)) ms decode \(meter.decodeMillis, format: .fixed(precision: 1)) ms \(meter.width)x\(meter.height) via \(meter.carrier, privacy: .public) dropped \(meter.trackDropped) recovered \(meter.trackRecovered)")
        }
    }

    /// One shown picture for the `stream_*` latency surfaces: the first is the start time, the
    /// rest feed the window's fps, freezes, drops and bitrate (all in memory).
    private func noteQuality(_ shown: BrowserVideoDecoder.Shown, meter: Meter) {
        guard visible else { return }
        let now = latency.now()
        let result = quality.frame(at: now, hostAgeMicros: shown.latencyMicros)
        let op = streamKind.rawValue
        if let startMs = result.startMs {
            latency.emit(surface: .streamStart, op: op, nanos: UInt64(max(0, startMs) * 1_000_000), outcome: .ok)
        }
        // Only a host that stamps frames gives an age (`BrowserVideoDecoder.Shown.latencyMicros`).
        if let ageMs = result.frameAgeMs {
            latency.emit(surface: .streamFrameAge, op: op, nanos: UInt64(max(0, ageMs) * 1_000_000), outcome: .ok)
        }
        quality.decodeDrops(total: Double(meter.trackDropped))
        quality.bitrate(kbps: Double(meter.kbps), at: now)
        if now &- qualityFlushedAt >= Self.qualityFlushInterval {
            if qualityFlushedAt != 0 { flushQuality() } else { qualityFlushedAt = now }
        }
    }

    /// The Mac's page facts, read through the step or navigation in flight.
    func apply(_ page: RemoteBrowserPage) {
        let reported = URL(string: page.url).flatMap { page.url.isEmpty ? nil : $0 }
        // A new page ends Chromium's search: the count goes (the next query searches it).
        if let reported, reported != url, findResult != nil {
            findResult = nil
            findBar?.resultsChanged()
        }
        if let (target, from) = navigating {
            // The old page (or a new tab's about:blank) while the asked-for one loads.
            let stale = reported == nil || reported?.absoluteString == "about:blank" || reported == from
            if stale, page.loading {
                url = target
            } else {
                navigating = nil
                if let reported { url = reported }
            }
        } else if let reported {
            url = reported
        }
        title = page.title
        isLoading = page.loading
        if var step = history {
            if page.loading { step.sawLoading = true }
            let moved = reported != nil && reported != step.from
            if !page.loading, step.sawLoading || moved {
                history = nil
            } else {
                history = step
            }
        }
        if let step = history {
            // Not committed yet: a Back always leaves a page to go forward to, and the reverse.
            canGoBack = page.canGoBack || step.op == "forward"
            canGoForward = page.canGoForward || step.op == "back"
        } else {
            canGoBack = page.canGoBack
            canGoForward = page.canGoForward
            if let queued = queuedHistory {
                queuedHistory = nil
                step(queued)
            }
        }
    }

    /// The page's background from its `rb.page`: the Mac's reading of the page's property, which
    /// is the color from then on; or, from a Mac that does not send it, one read of a picture's
    /// top once the page at a new address finished loading.
    func applyBackground(_ page: RemoteBrowserPage) {
        pageSeen = true
        if page.reportsBackground {
            macReportsBackground = true
            // Null: the new document has not reported yet; the last page's color stays meanwhile.
            if let color = page.background?.cgColor { setTopColor(color) }
            return
        }
        guard !macReportsBackground else { return }
        // A load starting (a reload of the same address too) is read again once it ends.
        if page.loading { sampledAddress = nil; return }
        guard page.url != sampledAddress else { return }
        sampledAddress = page.url
        askForSample()
    }

    private func askForSample() {
        sampleAsked = true
        decoder.sampleTopColor()
    }

    /// A picture's top, read as `askForSample` asked (only while the Mac does not say the page's
    /// background).
    private func sampled(_ color: CGColor) {
        sampleAsked = false
        guard !macReportsBackground else { return }
        setTopColor(color)
    }

    private func setTopColor(_ color: CGColor) {
        if topColor != color { topColor = color }
    }

    // MARK: Toolbar

    public func goBack() { step("back") }
    public func goForward() { step("forward") }
    public func reloadOrStop() { send(wire.history(isLoading ? "stop" : "reload")) }
    /// The Mac's Hard Reload: the page again, bypassing its cache.
    public func hardReload() { send(wire.history("reload_no_cache")) }

    /// Back or Forward. Right after another step the browser still reports the old history,
    /// so it would ignore this one: it waits until that step commits (a few hundred ms).
    private func step(_ op: String) {
        let now = ContinuousClock.now
        if let pending = history, pending.since.duration(to: now) < Self.historyHold {
            queuedHistory = op
            return
        }
        history = PendingHistory(op: op, from: url, since: now)
        if op == "back" { canGoForward = true } else { canGoBack = true }
        send(wire.history(op))
    }

    /// The Mac did not load an address: the page stays where it is (the address bar
    /// goes back to it) and the person reads why: the Mac's own words, as they come (T45: the
    /// phone adds no rule of its own, such as "can't open from your iPhone").
    func refused(code: String?, reason: String?) {
        // The refusal of the phone's own navigation: nothing loads. A link's inside the
        // page: the Mac is taking the page back, and its reports say when it is done.
        if let (_, from) = navigating {
            navigating = nil
            url = from
            isLoading = false
        }
        notice = reason.flatMap { $0.isEmpty ? nil : $0 } ?? Self.refusalText(code: code) ?? String(localized: "Your Mac can't open this address.")
    }

    /// Words for a refusal the Mac sent with no reason of its own.
    static func refusalText(code: String?) -> String? {
        switch code {
        case "file_missing": String(localized: "There's no such file on this Mac.")
        case "malformed": String(localized: "This address can't be opened.")
        default: nil
        }
    }

    public func dismissNotice() { notice = nil }

    public func navigate(to text: String) {
        guard let target = Self.url(for: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        navigate(to: target)
    }

    /// Sends the Mac's tab to `target` exactly (an address the phone's own page was at), with no
    /// address-bar reading of it as typed text.
    public func navigate(to target: URL) {
        notice = nil
        navigating = (target, url)
        url = target
        history = nil
        queuedHistory = nil
        send(wire.navigate(target.absoluteString))
    }

    /// Freezes the page on the picture it shows (true) or lets it play again
    /// (false). A tab zooming to the grid, resting there as its card and growing
    /// back stays one still frame, as Safari's tabs do, instead of a video or a
    /// moving page inside a moving card. The stream keeps decoding meanwhile
    /// (the stall watchdog hears it), and the card's snapshot is the held frame.
    public func freeze(_ frozen: Bool) {
        guard frozen != isFrozen else { return }
        isFrozen = frozen
        decoder.setFrozen(frozen) { [weak self] drewHeld in
            // A picture that came while frozen is the page's own once drawn.
            guard drewHeld else { return }
            Task { @MainActor in if let self, !self.showsPicture { self.showsPicture = true } }
        }
        // After the freeze on the decode queue: the snapshot is the held picture.
        if frozen { takeSnapshot() }
    }

    /// A still kept from an earlier model of this tab (the link dropped and the
    /// directory made the model again): the card and the opening page show it
    /// until the stream draws.
    public func seed(snapshot still: CGImageBox?) {
        if snapshot == nil { snapshot = still }
    }

    /// A picture of the tab's page taken without opening it (a card capture) and the page's
    /// background: the card shows them unless the page opened its own stream, whose pictures are
    /// the page as the person left it.
    func adopt(snapshot still: CGImageBox, background: RemoteBrowserColor?) {
        guard !everOpened else { return }
        snapshot = still
        if let background { setTopColor(background.cgColor) }
    }

    /// The background of a picture read from disk, until the page's own arrives.
    func seed(background: RemoteBrowserColor?) {
        if topColor == nil, let background { setTopColor(background.cgColor) }
    }

    /// The page's background as `#rrggbb`, for the picture kept on disk.
    var topColorHex: String? {
        guard let rgb = topColor?.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)?.components,
              rgb.count >= 3 else { return nil }
        return String(format: "#%02x%02x%02x", Int((rgb[0] * 255).rounded()), Int((rgb[1] * 255).rounded()), Int((rgb[2] * 255).rounded()))
    }

    /// The tab's frozen frame (its card) stays over the page: it has one, the
    /// page has drawn nothing of its own yet, and the page is opening. A page
    /// waiting on the Mac or the person (Reopen, unavailable) shows its status.
    public var coversWithSnapshot: Bool {
        Self.coversWithSnapshot(showsPicture: showsPicture, hasSnapshot: snapshot != nil, phase: phase)
    }

    /// A pure rule of its inputs, callable off the main actor (tests).
    nonisolated static func coversWithSnapshot(showsPicture: Bool, hasSnapshot: Bool, phase: Phase) -> Bool {
        guard hasSnapshot, !showsPicture else { return false }
        switch phase {
        case .connecting, .live: return true
        case .waiting, .unavailable: return false
        }
    }

    public func takeSnapshot() {
        decoder.lastPicture { [weak self] pixels in
            guard let pixels, let image = CGImageBox(pixels) else { return }
            Task { @MainActor in
                guard let self else { return }
                self.snapshot = image
                self.snapshotTaken?(image)
            }
        }
    }

    // MARK: Page menus, dialogs and new tabs

    /// How long a long press waits for the page's menu before it says there is none (a
    /// page that handles `contextmenu` itself sends none); a UI bound, not synchronization.
    static let contextMenuWait: Duration = .milliseconds(1500)
    /// The wait for the page's menu (tests replace it).
    @ObservationIgnored var contextMenuTimer: @Sendable (Duration) async throws -> Void = { try await ContinuousClock().sleep(for: $0) }

    /// A long press at CSS pixels: the page's own menu for that spot, as a secondary
    /// click asks for it on the Mac. `then` gets the menu, or nil when the page sent none
    /// in time.
    public func requestContextMenu(x: Double, y: Double, then: @escaping @MainActor (OpenMenu?) -> Void) {
        guard connection != nil, welcomed else { return then(nil) }
        // A menu from an earlier press that nobody took: the page waits for an answer.
        if let open = contextMenu { choose(.cancel, in: open.token) }
        contextMenuWaiters.append(then)
        guard !contextMenuAsked else { return }
        contextMenuAsked = true
        contextMenuAsk += 1
        let ask = contextMenuAsk
        input(wire.pointer("move", x: x, y: y, buttons: 0), mustDeliver: false)
        input(wire.secondaryClick(x: x, y: y, down: true))
        input(wire.secondaryClick(x: x, y: y, down: false))
        let timer = contextMenuTimer
        // task-owner: one bounded wait per long press; it ends the wait only if no menu came
        Task { [weak self] in
            try? await timer(Self.contextMenuWait)
            guard let self, contextMenuAsk == ask else { return }
            contextMenuWaitEnded()
        }
    }

    private func contextMenuWaitEnded() {
        guard contextMenuAsked else { return }
        contextMenuAsked = false
        let waiters = contextMenuWaiters
        contextMenuWaiters = []
        for waiter in waiters { waiter(nil) }
    }

    private func menuShown(_ open: OpenMenu) {
        func describe(_ items: [RemoteBrowserMenuItem]) -> String {
            items.map { "\($0.id):\($0.type)" + ($0.items.isEmpty ? "" : " [\(describe($0.items))]") }.joined(separator: ", ")
        }
        // Ids and types only in the clear: the labels are the page's text (a select's options).
        let items = describe(open.menu.items)
        let labels = open.menu.items.map(\.label).joined(separator: ", ")
        log.notice("browser \(self.tab, privacy: .public): menu \(open.token) \(open.menu.kind.rawValue, privacy: .public) [\(items, privacy: .public)] [\(labels, privacy: .private)]")
        switch open.menu.kind {
        case .select:
            selectMenu = open
        case .context:
            guard contextMenuAsked else {
                // No long press waits for it (one that gave up, or a key the page took):
                // the page's menu must not stay open on the Mac with nobody to answer it.
                send(wire.menuResult(token: open.token, choice: .cancel))
                return
            }
            contextMenuAsked = false
            contextMenu = open
            let waiters = contextMenuWaiters
            contextMenuWaiters = []
            for waiter in waiters { waiter(open) }
        }
    }

    private func menuCancelled(_ token: UInt64) {
        if selectMenu?.token == token { selectMenu = nil }
        if contextMenu?.token == token { contextMenu = nil }
    }

    /// The person's answer to the menu `token`: sent once, and only a choice that menu
    /// offered (anything else is a cancel). A menu already closed sends nothing.
    public func choose(_ choice: RemoteBrowserMenuChoice, in token: UInt64) {
        let open: OpenMenu
        if let select = selectMenu, select.token == token {
            open = select
            selectMenu = nil
        } else if let context = contextMenu, context.token == token {
            open = context
            contextMenu = nil
        } else {
            log.notice("browser \(self.tab, privacy: .public): menu \(token) already closed; \(String(describing: choice), privacy: .public) not sent")
            return
        }
        let answer = open.menu.accepts(choice) ? choice : .cancel
        log.notice("browser \(self.tab, privacy: .public): menu \(token) answer \(String(describing: answer), privacy: .public)")
        send(wire.menuResult(token: token, choice: answer))
    }

    /// The person answered the dialog `token` (`text`: a prompt's answer).
    public func answerDialog(_ token: UInt64, accept: Bool, text: String? = nil) {
        guard let open = dialog, open.token == token else { return }
        dialog = nil
        log.notice("browser \(self.tab, privacy: .public): dialog \(token) answer accept=\(accept)")
        send(wire.dialogResult(token: token, accept: accept, text: accept && open.dialog.kind == .prompt ? (text ?? "") : nil))
    }

    /// A new stream session: menus and dialogs of the old one are gone with it.
    private func dropPageUI() {
        selectMenu = nil
        contextMenu = nil
        dialog = nil
        contextMenuWaitEnded()
        // A new session's page has no search running: the old count goes.
        if findResult != nil {
            findResult = nil
            findBar?.resultsChanged()
        }
    }

    /// The new stream session's page searches again for what the find bar still shows.
    private func resumeFind() {
        guard !findQuery.isEmpty else { return }
        send(wire.find(findQuery, forward: true, next: false))
    }

    /// The find bar's results are no longer current (UIKit asks before a new query): the count
    /// goes here only; the page's search ends with Done or an empty query.
    func clearFindResult() {
        guard findResult != nil else { return }
        findResult = nil
        findBar?.resultsChanged()
    }

    // MARK: Find in page

    /// Find… (the page menu, Cmd-F): the find bar over the page.
    public func showFind() {
        findBar?.present()
    }

    /// Finds `query` in the page: a new search (results come as `rb.find.result`), or
    /// none for an empty query (the search and its highlights end).
    public func find(_ query: String) {
        guard !query.isEmpty else { return stopFind() }
        findQuery = query
        findResult = nil
        send(wire.find(query, forward: true, next: false))
    }

    /// The next (or previous) match of the running search.
    public func findNext(forward: Bool) {
        guard !findQuery.isEmpty else { return }
        send(wire.find(findQuery, forward: forward, next: true))
    }

    /// Ends the search: the page's highlights go, the active match stays selected.
    public func stopFind() {
        guard !findQuery.isEmpty else { return }
        findQuery = ""
        findResult = nil
        send(wire.findStop())
    }

    /// The page opened a link in a new tab or window: the phone opens it beside this tab
    /// and tells the page which tab it is, or that none opened (as the Mac's viewer).
    private func openRequestedTab(_ request: RemoteBrowserOpenTab, from sink: Sink) {
        log.notice("browser \(self.tab, privacy: .public): open_tab \(request.request) \(request.disposition.rawValue, privacy: .public)")
        guard let openTab else {
            send(wire.openTabResult(request: request.request, tab: nil, refused: "refused"))
            return
        }
        // task-owner: one tab request; the answer goes back on the stream session it came on
        Task { [weak self] in
            let tab = await openTab(request)
            guard let self, self.sink === sink else { return }
            log.notice("browser \(self.tab, privacy: .public): open_tab \(request.request) -> \(tab ?? "refused", privacy: .public)")
            send(wire.openTabResult(request: request.request, tab: tab, refused: tab == nil ? "refused" : nil))
        }
    }

    // MARK: Input (CSS pixels)

    func send(_ message: Data) {
        try? connection?.send(message: message)
    }

    func input(_ event: Data, mustDeliver: Bool = true) {
        try? connection?.send(input: event, mustDeliver: mustDeliver)
        if connection != nil {
            watchdog.inputSent(at: .now)
            // Input is when a page is meant to answer: a picture later than 300 ms is a freeze.
            if visible { quality.expectFrames(at: latency.now()) }
        }
    }

    /// Sends the stream's quality summary (see ``quality``) and starts a new window.
    private func flushQuality() {
        let now = latency.now()
        qualityFlushedAt = now
        if let summary = quality.takeSummary(at: now) { latency.emitSummary(summary) }
    }

    // MARK: Watchdog

    /// Watches while the stream is open, welcomed and shown.
    private func updateWatch() {
        let watch = visible && welcomed && connection != nil
        if !watch {
            // Also after a reopen (the watchdog is restarted at the next welcome).
            watchdogTask?.cancel()
            watchdogTask = nil
            if watchdog.watching { watchdog.stop() }
        } else if !watchdog.watching {
            watchdogTask?.cancel()
            watchdog.start(at: .now)
            if let hostLive { watchdog.hostHeard(hostLive, at: .now) }
            let tick = watchdogTick
            // task-owner: the model's watchdog; cancelled when the page stops being watched
            watchdogTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await tick() } catch { return }
                    guard let self else { return }
                    self.checkStall(at: .now)
                }
            }
        }
    }

    /// One look of the watchdog (tests call it with their own instants).
    func checkStall(at now: ContinuousClock.Instant) {
        switch watchdog.check(at: now) {
        case .none:
            break
        case .askKeyframe:
            connection?.requestKeyframe()
        case .restartDecoder:
            log.notice("browser \(self.tab, privacy: .public): no picture after a keyframe request; restarting the decoder")
            decoder.reset()
            connection?.requestKeyframe()
        case .reopen:
            log.notice("browser \(self.tab, privacy: .public): still no picture; opening the stream again")
            reconnectAfterStall()
        }
    }

    /// The stream ended: the overlay's rates were the last second it drew, not now.
    /// The picture's size and frame count stay (the held frame is still that picture).
    private func noRate() {
        samples = []
        guard meter.fps != 0 || meter.kbps != 0 || meter.latencyMillis != nil else { return }
        meter.fps = 0
        meter.kbps = 0
        meter.latencyMillis = nil
    }

    /// `ended`: the Mac ended the stream (`eof`) instead of the stream going quiet.
    private func reconnectAfterStall(ended: Bool = false) {
        noRate()
        pictureForgivesStalls = !ended
        guard stallReconnects < Self.maxStallReconnects else {
            close()
            welcomed = false
            reconnecting = false
            canReopen = true
            phase = .waiting(String(localized: "This page stopped responding."))
            return
        }
        stallReconnects += 1
        connection?.close()
        connection = nil
        sink = nil
        welcomed = false
        field = nil
        dropPageUI()
        liveSince = nil
        decoder.reset()
        updateWatch()
        reconnecting = true
        connect()
    }

    // MARK: Simulator surfaces (0...1 of the simulator's screen)

    /// The simulator page's keyboard is up (its accessory bar toggles it).
    public var wantsKeyboard = false

    /// A finger on a simulator: `down`, `move` or `up` at 0...1 of its screen.
    /// Moves may be dropped under load; down and up always arrive.
    public func touch(_ kind: String, at point: CGPoint) {
        input(wire.pointer(kind, x: Double(point.x), y: Double(point.y), buttons: kind == "up" ? 0 : 1),
              mustDeliver: kind != "move")
    }

    /// Home or Lock on a simulator.
    public func pressButton(_ button: String) {
        input(wire.button(button))
    }

    /// `point` in a view of `size` showing `picture` aspect fit, as 0...1 of the
    /// picture (top-left origin), clamped to its edges. Before the first frame the
    /// picture is taken to fill the view.
    public static func normalized(_ point: CGPoint, in size: CGSize, picture: CGSize) -> CGPoint {
        guard size.width > 0, size.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        var drawn = CGRect(origin: .zero, size: size)
        if picture.width > 0, picture.height > 0 {
            let scale = min(size.width / picture.width, size.height / picture.height)
            let fitted = CGSize(width: picture.width * scale, height: picture.height * scale)
            drawn = CGRect(x: (size.width - fitted.width) / 2, y: (size.height - fitted.height) / 2,
                           width: fitted.width, height: fitted.height)
        }
        let x = (point.x - drawn.minX) / drawn.width, y = (point.y - drawn.minY) / drawn.height
        return CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
    }

    /// The CSS pixel under a point of a view of `size` points.
    func css(_ point: CGPoint, in size: CGSize) -> (x: Double, y: Double) {
        let screen = screen ?? RemoteBrowserWire.Screen(points: size, screenScale: 2)
        return (Double(point.x / max(1, size.width)) * Double(screen.cssWidth),
                Double(point.y / max(1, size.height)) * Double(screen.cssHeight))
    }
}

/// Receives on a library thread and hops to the model.
final class Sink: BrowserStreamSink, @unchecked Sendable {
    weak var model: StreamedBrowserModel?
    private let decoder: BrowserVideoDecoder

    @MainActor init(model: StreamedBrowserModel) {
        self.model = model
        decoder = model.decoder
    }

    func browserFrame(_ frame: BrowserStreamFrame) {
        guard frame.stream == 0 else { return }
        decoder.submit(frame: frame.frame, accessUnit: frame.accessUnit, keyframe: frame.keyframe,
                       receivedMicros: frame.receivedMicros, ageMicros: frame.ageMicros)
    }

    func browserMessage(_ json: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { return }
        nonisolated(unsafe) let message = object
        Task { @MainActor [weak self] in
            guard let self, let model = self.model else { return }
            model.received(message, from: self)
        }
    }

    func browserClosed(code: String, reason: String) {
        Task { @MainActor [weak self] in
            guard let self, let model = self.model else { return }
            model.closed(code: code, reason: reason, from: self)
        }
    }
}

/// A decoded picture as a `CGImage` (grid cards).
public final class CGImageBox: @unchecked Sendable, Equatable {
    public let image: CGImage

    public init(image: CGImage) { self.image = image }

    init?(_ pixels: CVPixelBuffer) {
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image)
        guard let image else { return nil }
        self.image = image
    }

    public static func == (lhs: CGImageBox, rhs: CGImageBox) -> Bool { lhs === rhs }
}

enum LinkErrorText {
    /// The Mac has no browser host: cmux-mobile-host's `no_browser_host`, or an older
    /// Mac's "this build has no browser host" (never shown as is).
    static func noBrowserHost(_ error: any Error) -> Bool {
        guard let error = error as? LinkError else { return false }
        // `no_surface_host`: the Mac streams no simulators (an older Mac refuses `surface` as unknown).
        if ["no_surface_host", "unknown_service"].contains(error.code) { return true }
        return error.code == "no_browser_host" || error.message.localizedCaseInsensitiveContains("no browser host")
    }

    static func describe(_ error: any Error) -> String {
        if let error = error as? LinkError {
            if error.code == "no-link" { return "Not connected to the Mac" }
            // An older Mac's scheme list (before the shared-folder rules): say what to do.
            if error.code == "forbidden", error.message == "only http, https and about:blank load" {
                return String(localized: "Update cmux on your Mac to open this page on your iPhone.")
            }
            return UserFacingError.message(error)
        }
        return UserFacingError.message(error, fallback: "The page couldn't load. Try again.")
    }
}

import VideoToolbox

/// A `CGColor` handed from the decode queue to the main actor (it is immutable).
private struct UncheckedColor: @unchecked Sendable {
    let value: CGColor
    init(_ value: CGColor) { self.value = value }
}
