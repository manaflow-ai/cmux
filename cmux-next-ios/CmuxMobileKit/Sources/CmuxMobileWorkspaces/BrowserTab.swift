#if os(iOS)
import enum CmuxMobileModel.MacSignInAnswer
import enum CmuxMobileModel.MacSignInTransfer
import enum CmuxMobileModel.UserFacingError
import Observation
import SwiftUI
import UIKit
import WebKit
import CmuxMobileArtifacts
import CmuxMobileBrowserStream
import CmuxMobileDesign
import CmuxTabsKit

/// One browser tab's `WKWebView` and the state the tab toolbar shows. The
/// web view lives as long as the tab, so switching tabs or zooming to the
/// grid never reloads the page. (A streamed Mac browser replaces this later.)
@MainActor
@Observable
public final class BrowserTabModel: BrowserTabState {
    public private(set) var url: URL?
    public private(set) var title: String = ""
    /// The web view's own history; a problem card is a step of its own (Back clears it).
    private var historyBack = false
    public var canGoBack: Bool { historyBack || problem != nil }
    public private(set) var canGoForward = false
    public private(set) var isLoading = false
    public private(set) var progress: Double = 1
    public private(set) var snapshot: UIImage?
    /// Hears each picture the page takes for its card (kept on disk for the card after a relaunch).
    @ObservationIgnored var snapshotTaken: (@MainActor (UIImage) -> Void)?
    /// Safari's still tab frame: the picture the page holds over its web view from the moment it
    /// starts shrinking into its card, through the grid, until it grows back (`holdFrame`). A
    /// playing video or a page that scrolls itself does not move inside the card. Nil while the
    /// page is live, and until the picture asked for at the hold has come.
    public private(set) var heldFrame: UIImage?
    @ObservationIgnored private(set) var holdsFrame = false
    /// The pages that show the web view (`SharedContentHomes`).
    @ObservationIgnored var pageHomes = SharedContentHomes<UIView>()
    /// Why the phone's page shows no page (a tab opened on the iPhone from the Mac):
    /// an address only the Mac can open, or a host this iPhone could not reach.
    public private(set) var problem: Problem?
    @ObservationIgnored public let webView: WKWebView
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    /// The page's address changed (a tab opened on the iPhone remembers where it is).
    @ObservationIgnored var urlChanged: (@MainActor (URL) -> Void)?
    /// The person navigated (typed an address, followed a link, went back or forward),
    /// as opposed to the page redirecting by itself.
    @ObservationIgnored var personNavigated: (@MainActor () -> Void)?
    /// Whether a Mac `localhost:<port>` page may load here (answered at once). Nil:
    /// those pages are the Mac's only.
    @ObservationIgnored var loopbackPolicy: (@MainActor (URL) -> LoopbackForward)?
    /// Readies the page's port (forwarded to the Mac's loopback) before it loads.
    @ObservationIgnored var forwardLoopback: (@MainActor (URL) async -> LoopbackForward)?
    /// The address this tab itself is loading (the address bar, Open on iPhone, a
    /// restored page): a navigation the person started, which may open a new port.
    @ObservationIgnored var ownLoad: URL?
    /// Whether the page's port already forwards to this tab's Mac (its redirects and
    /// same-port links need no new port).
    @ObservationIgnored var loopbackIsOpen: (@MainActor (URL) -> Bool)?
    /// The Mac's last refusal of a forwarded port ("Nothing is listening on port 3000 on this
    /// Mac."), and whether it said nothing listens there (the dev server isn't running).
    @ObservationIgnored var loopbackRefusal: (@MainActor (URL) -> (detail: String, serverDown: Bool)?)?
    /// A page that can't load here: true when the tab goes back to its Mac's page
    /// instead (then no problem shows; `NativeBrowserTabs` moves it after this turn).
    @ObservationIgnored var cantLoadHere: (@MainActor () -> Bool)?
    /// A page committed in this web view: it shows something of its own now.
    @ObservationIgnored var pageShown: (@MainActor () -> Void)?
    /// Serves the tab's Mac files (`file:///…/report.html` and everything it loads) as
    /// `cmux-mac-file:` pages over the link (nil: such pages are the Mac's only).
    @ObservationIgnored private(set) var macFiles: MacFileSchemeHandler?
    /// Whether this tab opens its Mac's files here.
    var readsMacFiles: Bool { macFiles != nil }
    /// Opened on the iPhone from a Mac's page: the Mac's own addresses (`localhost`)
    /// are not loaded here, and an unreachable host says so.
    @ObservationIgnored private var guardian: MacAddressGuard?
    /// The work a page from the Mac waits for before it loads (asking the person, then setting
    /// the Mac's sign-in in this tab's data store), and the load it belongs to: any newer load,
    /// Mirror from Mac or the tab closing cancels it, so a late answer never loads an old page.
    @ObservationIgnored private var preparing: Task<Void, Never>?
    @ObservationIgnored private var loadGeneration: UInt64 = 0
    /// "Use your sign-in from <Mac>?" while this page waits for the person's answer
    /// (`NativeBrowserPage` shows it as an alert while the tab is the one on screen).
    public private(set) var signInPrompt: SignInPrompt?
    @ObservationIgnored private var signInAnswer: CheckedContinuation<SignInPromptResult, Never>?
    /// One line for the workspace toast about this page's sign-in (the Mac's switch is off),
    /// said once when the tab is on screen (`NativeBrowserPage`).
    public internal(set) var signInNotice: String?

    /// A page waiting for the person's answer: the site it opens and the Mac that would hand
    /// over its sign-in.
    public struct SignInPrompt: Equatable, Identifiable, Sendable {
        public let id = UUID()
        /// The page's host as the alert names it (`github.com`).
        public var site: String
        public var macID: String
    }

    /// How a prompt ended.
    enum SignInPromptResult: Equatable {
        /// The person chose in the alert.
        case answered(MacSignInAnswer)
        /// The Mac's choice changed elsewhere (another page's alert, Settings) to `always` or `never`.
        case decided(MacSignInTransfer)
        /// The page moved on (another load, Mirror from Mac, the tab closed).
        case cancelled
    }

    public struct Problem: Equatable {
        public var url: URL
        /// Only the Mac can open it (its `localhost`, a `file:` page); else the phone could not reach it.
        public var isMacOnly: Bool
        /// A private, LAN or tailnet host (the Mac may reach it when the phone can't).
        public var isPrivateNetwork: Bool
        /// iOS refused a plain `http://` page (App Transport Security).
        public var isInsecure = false
        public var message: String
        /// What the card says instead of its usual explanation.
        public var detail: String?
        /// The Mac refused the page's connection in its own words (`detail`): nothing
        /// listens on that `localhost` port on the Mac (its dev server isn't running).
        public var macRefused = false
        /// A Mac file's page (`file:///…/report.html`) the phone couldn't read, and why: the card
        /// words each reason itself (`NativeBrowserProblemCopy`).
        public var macFile: MacFileFailure?
    }

    /// The Mac file whose page is loading now, before it shows (its card says so while it waits).
    public private(set) var readingMacFile: URL?
    /// Failed reads of the Mac file on the card, in a row: the card's own retry backs off by it.
    public private(set) var macFileFailures = 0
    /// The last Mirror from Mac tap found no link to the Mac: the card says so under its buttons.
    public var mirrorFailed = false
    /// The page address the card's own retry is loading: the card stays up until it shows or fails.
    @ObservationIgnored private var quietRetry: URL?

    /// Whether a Mac `localhost:<port>` page may load here.
    enum LoopbackForward: Equatable {
        /// This iPhone listens on the port and forwards it to the Mac.
        case forwarded
        /// Only the Mac can show it (its `detail`, if any, says why).
        case macOnly(detail: String?)
    }

    /// `dataStore`: the web data store the page uses (a Mac's pages use that Mac's own,
    /// `MacSignIns.dataStore(for:)`); nil: the app's default store.
    #if DEBUG
    /// Models made this launch, each a web view and its WebContent process (DemoFixturesOnceTests).
    public private(set) static var made = 0
    #endif

    /// `macFiles`: the tab's Mac's files, read for its `file:` pages (nil: those stay on the Mac).
    public init(url: URL?, guardsMacAddresses: Bool = false, dataStore: WKWebsiteDataStore? = nil,
                macFiles: (reader: any MacFileReading, macID: String?)? = nil) {
        #if DEBUG
        Self.made += 1
        #endif
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        if let dataStore { configuration.websiteDataStore = dataStore }
        if let macFiles {
            let handler = MacFileSchemeHandler(reader: macFiles.reader, macID: macFiles.macID)
            configuration.setURLSchemeHandler(handler, forURLScheme: MacFileScheme.scheme)
            self.macFiles = handler
        }
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 402, height: 874), configuration: configuration)
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isOpaque = false
        webView.backgroundColor = .systemBackground
        self.url = url
        if guardsMacAddresses {
            let guardian = MacAddressGuard(model: self)
            self.guardian = guardian
            webView.navigationDelegate = guardian
            webView.uiDelegate = guardian
        }
        observe()
        if let url { load(url) }
    }

    /// Loads an address; on a page opened from the Mac, one only the Mac can open
    /// shows why instead.
    public func load(_ target: URL) {
        cancelPreparing()
        // A load of the person's own (or the tab's): a fresh read, a fresh back-off, no old mirror line.
        quietRetry = nil
        readingMacFile = nil
        macFileFailures = 0
        mirrorFailed = false
        // A Mac file's page address (history, a restored page): its `file:` address.
        let target = MacFileScheme.fileURL(for: target) ?? target
        let reach = PhoneReach(target)
        if guardian != nil, readsMacFiles, BrowserPagePlacement.isMacPageFile(target),
           let page = MacFileScheme.pageURL(for: target) {
            problem = nil
            readingMacFile = target
            url = target
            urlChanged?(target)
            ownLoad = page
            webView.load(URLRequest(url: page))
            return
        }
        if guardian != nil, reach == .macOnly {
            refuse(target)
            return
        }
        if guardian != nil, reach == .macLoopback {
            if case .macOnly(let detail) = loopbackPolicy?(target) ?? .macOnly(detail: nil) {
                refuse(target, detail: detail)
                return
            }
            ownLoad = target
        }
        problem = nil
        // The address bar shows where the page is going at once (as Safari's does).
        url = target
        urlChanged?(target)
        webView.load(URLRequest(url: target))
    }

    func refuse(_ target: URL, detail: String? = nil) {
        url = target
        if cantLoadHere?() == true { return }
        problem = Problem(url: target, isMacOnly: true, isPrivateNetwork: false, message: "", detail: detail)
    }

    /// A Mac file's page that could not be read: the card says why (`MacFileFailure`), from the
    /// Mac's refusal code as the handler kept it, else as the navigation's error carries it.
    func macFileFailed(_ target: URL, _ error: any Error) {
        let page = MacFileScheme.pageURL(for: target)
        let failure = page.flatMap { macFiles?.refusal(forPage: $0) }.map { MacFileFailure(refusal: $0) } ?? MacFileFailure(error)
        refuseMacFile(target, failure)
    }

    /// A Mac file the phone couldn't read: the card says why in its own words.
    func refuseMacFile(_ target: URL, _ failure: MacFileFailure) {
        quietRetry = nil
        readingMacFile = nil
        url = target
        if cantLoadHere?() == true { return }
        macFileFailures += 1
        problem = Problem(url: target, isMacOnly: true, isPrivateNetwork: false, message: "", macFile: failure)
    }

    /// Reads the Mac file of the card on screen again, keeping the card up while it waits (no
    /// blank page between tries): it goes when the page shows, and a failure only updates it.
    func retryMacFile() {
        guard let problem, problem.macFile != nil, readsMacFiles, quietRetry == nil,
              let page = MacFileScheme.pageURL(for: problem.url) else { return }
        quietRetry = page
        ownLoad = page
        webView.load(URLRequest(url: page))
    }

    /// A navigation started: the card goes (the page shows again), unless it is the card's own retry.
    func navigationStarted() {
        guard quietRetry == nil else { return }
        problem = nil
    }

    /// A page committed: it shows now; a Mac file's read is over.
    func navigationCommitted() {
        readingMacFile = nil
        if quietRetry != nil {
            quietRetry = nil
            problem = nil
        }
        macFileFailures = 0
        mirrorFailed = false
        pageShown?()
    }

    /// A navigation was cancelled (stopped, or replaced): a read nothing loads any more is over.
    func navigationCancelled() {
        guard !webView.isLoading else { return }
        readingMacFile = nil
        quietRetry = nil
    }

    func unreachable(_ target: URL, _ error: any Error) {
        let code = (error as NSError).code
        url = target
        if cantLoadHere?() == true { return }
        let refusal = PhoneReach(target) == .macLoopback ? loopbackRefusal?(target) : nil
        problem = Problem(url: target, isMacOnly: false, isPrivateNetwork: PhoneReach(target) == .privateNetwork,
                          isInsecure: (error as NSError).domain == NSURLErrorDomain && code == NSURLErrorAppTransportSecurityRequiresSecureConnection,
                          message: UserFacingError.message(error, fallback: "This page couldn't load."),
                          detail: refusal?.detail, macRefused: refusal?.serverDown == true)
    }

    public func clearProblem() { problem = nil }

    /// Loads `target` once `prepare` is done (the person answered, the Mac's sign-in is set).
    /// The address bar shows it at once; a newer load or ``pause()`` drops the wait.
    func load(_ target: URL, after prepare: @escaping @MainActor () async -> Void) {
        cancelPreparing()
        let generation = loadGeneration
        webView.stopLoading()
        problem = nil
        url = target
        urlChanged?(target)
        // task-owner: this tab's one waiting load; the next load or pause() cancels it (it holds the tab weakly)
        preparing = Task { @MainActor [weak self] in
            await prepare()
            guard let self, !Task.isCancelled, self.loadGeneration == generation else { return }
            self.preparing = nil
            self.load(target)
        }
    }

    /// Whether the page waits for its sign-in before it loads.
    var isPreparing: Bool { preparing != nil }

    private func cancelPreparing() {
        loadGeneration &+= 1
        preparing?.cancel()
        preparing = nil
        finishSignInPrompt(.cancelled)
    }

    /// Asks the person (the alert) and waits for the answer, or for the page to move on.
    func askSignIn(site: String, macID: String) async -> SignInPromptResult {
        finishSignInPrompt(.cancelled)
        let prompt = SignInPrompt(site: site, macID: macID)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(returning: .cancelled) }
                signInAnswer = continuation
                signInPrompt = prompt
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finishSignInPrompt(.cancelled, id: prompt.id) }
        }
    }

    /// The person chose in the alert.
    public func answerSignInPrompt(_ answer: MacSignInAnswer) {
        finishSignInPrompt(.answered(answer))
    }

    /// Ends the waiting prompt (only the one `id` names, when given).
    func finishSignInPrompt(_ result: SignInPromptResult, id: UUID? = nil) {
        guard let answer = signInAnswer, id == nil || signInPrompt?.id == id else { return }
        signInAnswer = nil
        signInPrompt = nil
        answer.resume(returning: result)
    }

    /// Stops loading and media behind the mirror (the page stays for the next visit).
    func pause() {
        cancelPreparing()
        quietRetry = nil
        readingMacFile = nil
        webView.stopLoading()
        webView.pauseAllMediaPlayback()
    }

    private func observe() {
        func watch<V: Sendable>(_ path: KeyPath<WKWebView, V>, _ apply: @escaping @MainActor (BrowserTabModel, V) -> Void) {
            observations.append(webView.observe(path, options: [.initial, .new]) { [weak self] web, _ in
                let value = web[keyPath: path]
                MainActor.assumeIsolated {
                    guard let self else { return }
                    apply(self, value)
                }
            })
        }
        watch(\.url) { model, value in
            // A card keeps the address that failed in the bar (as Safari does); WebKit
            // puts its own back on the last page that loaded.
            guard var value, model.problem == nil else { return }
            // A Mac file's page: the bar, the saved tab and its Mac keep the `file:` address.
            if let file = MacFileScheme.fileURL(for: value) { value = file }
            model.url = value
            model.urlChanged?(value)
        }
        watch(\.title) { model, value in model.title = value ?? "" }
        watch(\.canGoBack) { model, value in model.historyBack = value }
        watch(\.canGoForward) { model, value in model.canGoForward = value }
        watch(\.isLoading) { model, value in model.isLoading = value }
        watch(\.estimatedProgress) { model, value in model.progress = value }
        // The page's own top color (its theme-color, else its top background, iOS 15's
        // `underPageBackgroundColor`): the top bar reads it for its own light or dark.
        watch(\.themeColor) { model, value in model.themeColor = value }
        watch(\.underPageBackgroundColor) { model, value in model.underPageColor = value }
    }

    private var themeColor: UIColor?
    private var underPageColor: UIColor?
    /// The color at the page's top edge, or nil before a page draws.
    public var topColor: UIColor? { themeColor ?? underPageColor }

    public var host: String { url.map(TabsKitAddress.displayLabel(for:)) ?? "" }

    public func goBack() {
        // Back from a card: the page under it (the address the person asked for never loaded).
        if problem != nil {
            // The card's own retry stops too: the page under it shows, not the file it was reading.
            if quietRetry != nil {
                quietRetry = nil
                webView.stopLoading()
            }
            problem = nil
            url = webView.url
            // The tab opens here again at this page, not the address that failed.
            if let page = webView.url { urlChanged?(page) }
            return
        }
        personNavigated?()
        _ = webView.goBack()
    }

    public func goForward() {
        personNavigated?()
        _ = webView.goForward()
    }

    /// The page's back or forward list, nearest first: a title (the host when the page
    /// had none) and the short address.
    public func historyEntries(_ direction: TabsKitHistoryDirection) -> [(title: String, subtitle: String)] {
        let list = direction == .back ? webView.backForwardList.backList.reversed() : webView.backForwardList.forwardList
        return list.map { item in
            let label = TabsKitAddress.displayLabel(for: item.url)
            return (item.title.flatMap { $0.isEmpty ? nil : $0 } ?? label, label)
        }
    }

    /// Jumps `steps` entries through the history (negative: back).
    public func go(steps: Int) {
        guard steps != 0, let item = webView.backForwardList.item(at: steps) else { return }
        personNavigated?()
        _ = webView.go(to: item)
    }
    public func reloadOrStop() {
        if isLoading {
            webView.stopLoading()
        } else if let problem {
            // Try Again: the failed address, not the last page that loaded.
            load(problem.url)
        } else {
            // A Mac file's page reads its files again (`no-cache`: the agent may have rewritten them).
            _ = webView.reload()
        }
    }

    /// A URL, a host and port, a bare host, or a search.
    public func navigate(to text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let target = Self.url(for: trimmed) else { return }
        personNavigated?()
        load(target)
    }

    /// Schemes an address bar takes as typed with no `//` (`BrowserTabState.macSchemes`, the mirror's).
    nonisolated static let typedSchemes: Set<String> = ["file", "data", "blob", "view-source", "about", "chrome", "chrome-extension", "devtools", "mailto", "tel"]

    nonisolated static func url(for text: String) -> URL? {
        if text.isEmpty { return nil }
        // A Mac path (`/Users/…/index.html`), as the mirror's bar takes it: that Mac file.
        if text.hasPrefix("/"), !text.hasPrefix("//") { return URL(filePath: text, directoryHint: .inferFromPath) }
        if let url = URL(string: text), let scheme = url.scheme, ["http", "https"].contains(scheme.lowercased()) { return url }
        // `localhost:3000`, `mac.local:8080/x`: a host and port (URL(string:) reads the host as a scheme).
        if !text.contains(" "), text.wholeMatch(of: /[A-Za-z0-9.-]+:[0-9]{1,5}(\/.*)?/) != nil {
            return URL(string: "http://\(text)")
        }
        // An address with its own scheme stays as typed, never made a host: a Mac page's
        // (`file:///…/index.html`, `view-source:…`, as the bar shows it: `load` reads a Mac HTML
        // file over the link or says only the Mac shows it), `about:`, `data:`, `mailto:`, an app's
        // `scheme://`. As `https://file:///…` it reached the Mac as an address that does not exist.
        // A typed `javascript:` runs nothing here.
        if !text.contains(" "), let url = URL(string: text), let scheme = url.scheme?.lowercased() {
            if scheme == "javascript" { return nil }
            if Self.typedSchemes.contains(scheme) || text.dropFirst(scheme.count).hasPrefix("://") { return url }
        }
        if !text.contains(" "), text.contains("."), let url = URL(string: "https://\(text)") { return url }
        var components = URLComponents(string: "https://duckduckgo.com/")
        components?.queryItems = [URLQueryItem(name: "q", value: text)]
        return components?.url
    }

    /// Holds the page on the picture it shows now (true), or lets it go live again (false). The
    /// picture is taken here, at the tap, and is the grid card's too. A page with no window (its
    /// card was opened and the page is not built yet) has nothing to hold.
    public func holdFrame(_ hold: Bool) {
        guard hold != holdsFrame else { return }
        holdsFrame = hold
        guard hold else {
            heldFrame = nil
            return
        }
        guard webView.window != nil else { return }
        webView.takeSnapshot(with: nil) { [weak self] image, _ in
            MainActor.assumeIsolated {
                guard let self, let image else { return }
                self.snapshot = image
                self.snapshotTaken?(image)
                if self.holdsFrame { self.heldFrame = image }
            }
        }
    }

    /// Refreshes the grid card's snapshot of what is on screen.
    public func takeSnapshot() {
        guard webView.window != nil else { return }
        webView.takeSnapshot(with: nil) { [weak self] image, _ in
            MainActor.assumeIsolated {
                guard let self, let image else { return }
                self.snapshot = image
                self.snapshotTaken?(image)
            }
        }
    }
}

/// Keeps a page opened on the iPhone from loading the Mac's own addresses, and
/// notes when the phone cannot reach a host (both shown over the page).
@MainActor
final class MacAddressGuard: NSObject, WKNavigationDelegate, WKUIDelegate {
    weak var model: BrowserTabModel?

    init(model: BrowserTabModel) { self.model = model }

    /// Same scheme, host and port.
    static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        a.scheme?.lowercased() == b.scheme?.lowercased() && a.host()?.lowercased() == b.host()?.lowercased()
            && PhoneReach.port(a) == PhoneReach.port(b)
    }

    /// What a page loads itself; anything else belongs to another app.
    static let pageSchemes: Set<String> = ["http", "https", "about", "blob", "data", "javascript", MacFileScheme.scheme]

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard action.targetFrame?.isMainFrame != false, let target = action.request.url else {
            decisionHandler(.allow)
            return
        }
        // A tap or Back/Forward; a form a page submits by itself (a sign-in step) is not the person's.
        if [.linkActivated, .backForward].contains(action.navigationType) { model?.personNavigated?() }
        let reach = PhoneReach(target)
        // A Mac file's page opens from the tab itself (its address, a restored page), its history,
        // or another Mac file's page; never from a web page sending the tab to the Mac's files.
        if MacFileScheme.isPage(target) {
            let source = (action.sourceFrame as WKFrameInfo?)?.request.url
            let own = model?.ownLoad?.absoluteString == target.absoluteString
            if own { model?.ownLoad = nil }
            guard model?.readsMacFiles == true,
                  own || MacFileScheme.isPage(source) || [.backForward, .reload].contains(action.navigationType) else {
                if let file = MacFileScheme.fileURL(for: target) { model?.refuse(file) }
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
            return
        }
        if reach == .macLoopback, let model, let policy = model.loopbackPolicy, let forward = model.forwardLoopback {
            if case .macOnly(let detail) = policy(target) {
                model.refuse(target, detail: detail)
                decisionHandler(.cancel)
                return
            }
            // A new port opens only for a navigation the person started, or one from
            // the same loopback origin (the dev app's own links); never a page's
            // script or form sending this iPhone into the Mac's loopback.
            // WebKit normalizes the address (`localhost:3000` asks for `localhost:3000/`).
            let own = model.ownLoad.map { Self.sameOrigin($0, target) } ?? false
            model.ownLoad = nil
            // `sourceFrame` is nil for some navigations despite its Swift type.
            let source = (action.sourceFrame as WKFrameInfo?)?.request.url
            let sameOrigin = source.map { Self.sameOrigin($0, target) } ?? false
            let open = model.loopbackIsOpen?(target) ?? false
            guard own || open || sameOrigin || [.linkActivated, .backForward].contains(action.navigationType) else {
                model.refuse(target, detail: String(localized: "A page tried to open \(WorkspaceTabsSource.addressLabel(target)). Type it in the address bar to open it on this \(CmuxMobileDevice.name), or mirror it from the Mac."))
                decisionHandler(.cancel)
                return
            }
            // The Mac's dev server: this iPhone's listener on the port must be up first.
            // task-owner: one navigation's decision; WebKit waits for it
            Task { @MainActor in
                switch await forward(target) {
                case .forwarded:
                    decisionHandler(.allow)
                case .macOnly(let detail):
                    model.refuse(target, detail: detail)
                    decisionHandler(.cancel)
                }
            }
            return
        }
        // A `file:` link to another file on the Mac: its page address, like the first one's.
        // (The person's tap was noted above; a page sending itself on is not the person browsing.)
        if reach == .macOnly, target.scheme?.lowercased() == "file", let model, model.readsMacFiles {
            decisionHandler(.cancel)
            model.load(target)
            return
        }
        if reach == .macOnly || reach == .macLoopback {
            model?.refuse(target)
            decisionHandler(.cancel)
            return
        }
        // mailto:, tel:, an App Store or app link: iOS opens it, as Safari does.
        let scheme = target.scheme?.lowercased() ?? ""
        if !Self.pageSchemes.contains(scheme) {
            decisionHandler(.cancel)
            if action.navigationType == .linkActivated { UIApplication.shared.open(target) }
            return
        }
        decisionHandler(.allow)
    }

    /// A link that opens a new window (`target="_blank"`, a tap's `window.open`): the tab has no
    /// other window to give it, so the page opens in the tab, as one tab of Safari's would with
    /// its new-tab setting off. Before, no web view answered and the tap did nothing. The load
    /// passes the policy above again (a Mac file from a Mac file, a port already open). An empty
    /// window a script fills in (`about:blank`) is not opened over the page.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let scheme = action.request.url?.scheme?.lowercased() ?? ""
        if ["http", "https", MacFileScheme.scheme].contains(scheme) { webView.load(action.request) }
        return nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        // A navigation this guard let through (Back from a refused address too): the page shows again.
        model?.navigationStarted()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        model?.navigationCommitted()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        let error = error as NSError
        // A navigation replaced by the next one, or one this guard cancelled.
        guard error.domain != NSURLErrorDomain || error.code != NSURLErrorCancelled,
              !(error.domain == "WebKitErrorDomain" && error.code == 102) else {
            model?.navigationCancelled()
            return
        }
        let failed = (error.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? webView.url
        if let failed, let file = MacFileScheme.fileURL(for: failed) {
            model?.macFileFailed(file, error)
        } else if let failed {
            model?.unreachable(failed, error)
        }
    }
}

extension View {
    /// A web page between the screen's side safe-area insets (iPhone Duo's vertical bar): the web
    /// view is laid out that wide, so the page's controls and text stay clear of the bar, on the
    /// page background the web view sits on. No change where the insets are 0.
    func browserPageSideInsets(_ insets: EdgeInsets) -> some View {
        padding(.leading, insets.leading)
            .padding(.trailing, insets.trailing)
            .background(Color(uiColor: .systemBackground))
    }
}

/// The live page: the tab's web view, inset under the status bar and the tab
/// toolbar, reporting finger scrolls to collapse the toolbar. Its side insets are
/// the frame's (`browserPageSideInsets`), not the scroll view's.
struct BrowserPage: UIViewRepresentable {
    let model: BrowserTabModel
    var insets: EdgeInsets
    var isZoomGestureActive: Bool
    var reportScroll: @MainActor (CGFloat) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let web = model.webView
        // The new container starts at the web view's own size, not zero: a web view laid out at
        // zero for a frame clamps its scroll offset to the top, so a page brought back (a strip
        // swipe, the grid) landed at another scroll place than the card it slid in as (Aziz,
        // 2026-11-28: "flicker into a different scroll position or frame once the drag ends").
        let container = UIView(frame: CGRect(origin: .zero, size: web.bounds.size))
        container.backgroundColor = .systemBackground
        // Each page is a home of the web view; the newest takes it (`SharedContentHomes`).
        model.pageHomes.claim(container)
        Self.move(web, into: container)
        context.coordinator.model = model
        context.coordinator.attach(web.scrollView)
        // The page runs up under the top bar and fades into it through the web view's own scroll
        // edge effect: the strip of the container under the bar is the edge's element container
        // (no drawn band; Aziz, 2026-12-03), which on iOS 27 gives the edge the automatic style.
        if #available(iOS 26, *) { web.scrollView.topEdgeEffect.style = .soft }
        context.coordinator.shelf.scrollView = web.scrollView
        context.coordinator.shelf.frame = CGRect(x: 0, y: 0, width: container.bounds.width, height: insets.top)
        context.coordinator.shelf.autoresizingMask = [.flexibleWidth]
        container.addSubview(context.coordinator.shelf)
        #if DEBUG
        // `-cmux-edge-probe`: the page's own back swipe through its history, as
        // WorkspaceEdgeBackSwipeUITests reads it (`webSwipe*`), and each time the page is put in
        // a new container (`webAttach`: a move out of the window cancels its gestures).
        EdgeSwipeProbe.count("webAttach")
        EdgeSwipeProbe.observeTouches(on: web)
        for recognizer in web.gestureRecognizers ?? [] where recognizer is UIScreenEdgePanGestureRecognizer {
            EdgeSwipeProbe.watchStates(recognizer, as: "webSwipe")
        }
        #endif
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        let scroll = model.webView.scrollView
        let inset = UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0)
        if scroll.contentInset != inset {
            let atTop = scroll.contentOffset.y <= -scroll.contentInset.top + 1
            scroll.contentInset = inset
            scroll.verticalScrollIndicatorInsets = inset
            if atTop { scroll.contentOffset.y = -inset.top }
        }
        scroll.pinchGestureRecognizer?.isEnabled = !isZoomGestureActive
        context.coordinator.report = reportScroll
        let shelf = CGRect(x: 0, y: 0, width: container.bounds.width, height: insets.top)
        if context.coordinator.shelf.frame != shelf { context.coordinator.shelf.frame = shelf }
    }

    /// Puts the web view in a page's container, under the container's own views (the shelf),
    /// at the place it was read at, which its card's picture shows.
    static func move(_ web: WKWebView, into container: UIView) {
        let offset = web.scrollView.contentOffset
        web.removeFromSuperview()
        web.frame = container.bounds
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.insertSubview(web, at: 0)
        if web.scrollView.contentOffset != offset { web.scrollView.contentOffset = offset }
    }

    /// A page goes. If its container held the web view, the newest page left takes it, so the
    /// page that stays never shows an empty container.
    static func dismantleUIView(_ container: UIView, coordinator: Coordinator) {
        guard let model = coordinator.model else { return }
        let web = model.webView
        if let next = model.pageHomes.release(container, held: web.superview === container) {
            move(web, into: next)
        }
    }

    @MainActor
    final class Coordinator {
        weak var model: BrowserTabModel?
        var report: (@MainActor (CGFloat) -> Void)?
        /// The area under the top bar: the web view's top scroll edge container (`TopBarEdgeShelf`).
        let shelf = TopBarEdgeShelf()
        private var observation: NSKeyValueObservation?
        private var last: CGFloat = 0

        func attach(_ scroll: UIScrollView) {
            last = scroll.contentOffset.y
            observation = scroll.observe(\.contentOffset, options: [.new]) { [weak self] scroll, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let y = scroll.contentOffset.y
                    if scroll.isDragging { self.report?(self.last - y) }
                    self.last = y
                }
            }
        }
    }
}

/// The frame a web page holds while it is its card (`BrowserTabModel.holdFrame`), over the web
/// view and drawn as the tab's card draws it, so the page turns into its card without a change.
/// Safari keeps the page live for its first 80 to 130 ms and dissolves into the still in 60 to
/// 80 ms; growing back, it is live again within 100 ms (iOS 27.2 simulator, 2026-12-14).
struct HeldBrowserFrame: View {
    let model: BrowserTabModel
    var insets: EdgeInsets

    var body: some View {
        if model.heldFrame != nil {
            BrowserCard(model: model, insets: insets)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                // motion: allow a 0.07 s fade of the held frame in place over the live page (nothing moves).
                .transition(.opacity.animation(.easeOut(duration: 0.07)))
        }
    }
}

/// A browser tab's grid card: its last snapshot (`still`: the one kept on disk, until the page
/// takes its own), else a blank page.
struct BrowserCard: View {
    let model: BrowserTabModel?
    var still: UIImage?
    var insets: EdgeInsets

    var body: some View {
        ZStack(alignment: .top) {
            Color(uiColor: .systemBackground)
            if let image = model?.snapshot ?? still {
                GeometryReader { geo in
                    Image(uiImage: image).resizable().interpolation(.medium)
                        .frame(width: geo.size.width, height: geo.size.width * image.size.height / max(1, image.size.width))
                }
                // Where the page's web view is: between the side insets.
                .padding(.leading, insets.leading)
                .padding(.trailing, insets.trailing)
            } else {
                Image(systemName: "globe")
                    .font(.system(size: 72, weight: .light))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // Centred where the page is: a card on iPhone Duo's inner display shows the
                    // band between the side insets (TabsKit's `wholePageCards`).
                    .padding(.leading, insets.leading)
                    .padding(.trailing, insets.trailing)
            }
        }
    }
}
#endif
