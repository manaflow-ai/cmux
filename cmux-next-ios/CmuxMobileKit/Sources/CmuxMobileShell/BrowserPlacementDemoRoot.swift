#if DEBUG && os(iOS)
import CmuxMobileBrowserStream
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileTransport
import CmuxMobileWorkspaces
import CmuxTabsKit
import SwiftUI
import UIKit
import WebKit

/// Settings → Browser → Open New Pages, end to end on synthetic data: a Mac (the
/// browser-events demo transport) lists a new browser tab, the real rule
/// (`NativeBrowserTabs.listed`, `BrowserPagePlacement`) places it, and the production
/// TabsKit page shows it, on the phone in WebKit or streamed from the Mac.
/// Launch with `-cmux-mobile-browser-placement public|html|imagereport|signin|localhost|loopback|private|blank|macfile|unreadable`
/// and the setting as `-cmuxMobile.settings.browserOpenDefault automatic|phone|stream`. The tabs
/// screen reads Settings › Horizontal tabs and `shell.toolbarPlacement` as a workspace does, so a
/// page shows the same bottom row (`BrowserBottomRow`) it shows in the app. `nav-white|nav-dark|nav-black`
/// (`BrowserNavDimUITests`) put the row's ‹ › over a page with history: `-cmux-mobile-browser-nav-steps N`
/// pages followed after the first, then `-cmux-mobile-browser-nav-back K` steps back.
@MainActor
public struct BrowserPlacementDemoRoot: View {
    public static var isRequested: Bool {
        ProcessInfo.processInfo.arguments.contains("-cmux-mobile-browser-placement")
    }

    // Construct the fixture lazily. Rebuilding this view during iPad layout
    // would otherwise start a new WebKit process for every discarded fixture.
    @State private var fixture: BrowserPlacementDemoFixture
    @State private var showingOverview = false
    /// Settings › Horizontal tabs, as a workspace reads it (on by default).
    @AppStorage(CmuxMobilePreferences.Key.horizontalTabs) private var horizontalTabs = CmuxMobilePreferences.defaultHorizontalTabs
    /// The developer switch `shell.toolbarPlacement`, as WorkspaceScreen reads it.
    @AppStorage(CmuxMobilePreferences.Key.toolbarPlacement) private var toolbarPlacement = CmuxMobilePreferences.defaultToolbarPlacement
    /// Settings › Appearance, as RootView applies it (a UI test's `-cmuxMobile.settings.appearance dark`:
    /// the simulator's own appearance does not follow `XCUIDevice.appearance` on macOS 27 hosts).
    @AppStorage("cmuxMobile.settings.appearance") private var appearance = AppearanceMode.system.rawValue
    private var colorScheme: ColorScheme? {
        switch AppearanceMode(rawValue: appearance) {
        case .dark: .dark
        case .light: .light
        case .system, nil: nil
        }
    }

    private var theme: TabsKitTheme {
        var theme = TabsKitTheme.mobile
        theme.metrics.controlsEdge = WorkspaceToolbarPlacement.named(toolbarPlacement).controlsEdge
        theme.metrics.toolbarStyle = horizontalTabs ? .pagedTabs : .address
        return theme
    }

    public init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        let index = arguments.firstIndex(of: "-cmux-mobile-browser-placement")
        let kind = index.flatMap { i in arguments.indices.contains(i + 1) ? arguments[i + 1] : nil } ?? "html"
        // Once per launch (`DemoFixtures`): a fresh fixture per build was a tab source and a phone page
        // (a web view and a Mac file read) per build.
        _fixture = State(initialValue: DemoFixtures.once(kind) { BrowserPlacementDemoFixture(kind: kind) })
    }

    public var body: some View {
        if fixture.kind == "imagereport-bare" {
            // The control: the same report in a plain full-screen web view, none of the tab's chrome.
            BareReportPage()
                .ignoresSafeArea()
                .overlay(alignment: .topLeading) { BrowserScrollFrameProbeView().frame(width: 2, height: 2) }
                .preferredColorScheme(.dark)
        } else {
            tabs
        }
    }

    private var tabs: some View {
        TabsView(source: fixture.source, isShowingOverview: $showingOverview)
            .tabsKitTheme(theme)
            .tint(CmuxMobileTheme.standard.colors.label.color)
            .preferredColorScheme(colorScheme)
            // A `nav-*` frame is the row over the page alone; so is the scrolled `imagereport`.
            .overlay(alignment: .top) { if !fixture.kind.hasPrefix("nav-"), fixture.kind != "imagereport" { caption } }
            .task { await fixture.walkHistory() }
            .task { await fixture.watchScroll() }
            .overlay(alignment: .topLeading) {
                if fixture.kind.hasPrefix("imagereport") { BrowserScrollFrameProbeView().frame(width: 2, height: 2) }
            }
            // Again once a page went back to the mirror: the Mac's page shows behind the stream.
            .task(id: fixture.isOnPhone) {
                // At once, then again while the stream page comes (or is made again) after the
                // switch: the Mac's page shows on whichever stream page is there.
                for attempt in 0..<30 {
                    if attempt > 0 {
                        do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                    }
                    guard !Task.isCancelled else { return }
                    fixture.prepareCapture()
                }
            }
            .onDisappear { fixture.close() }
            .preferredColorScheme(fixture.scheme)
    }

    /// What the rule decided, for the screenshot (the page itself is the proof of where it shows).
    private var caption: some View {
        // Where the page is now: the rule's pick, or the mirror a page went back to.
        let onPhone = fixture.isOnPhone
        let moved = (fixture.decision.target == .phone) != onPhone
        return VStack(alignment: .leading, spacing: 3) {
            Text("Open New Pages: \(fixture.preference.title)")
                .font(.caption.weight(.semibold))
            Text(fixture.kind == "localhost-restored"
                 // Not placed again: the rule's pick for a new tab does not apply.
                 ? "\(fixture.address) → restored tab, \(onPhone ? "On iPhone" : "still streamed from Mac")"
                 : "\(fixture.address) → \(fixture.decision.target == .phone ? "On iPhone" : "Streamed from Mac") (\(fixture.decision.reason.rawValue))\(moved ? (onPhone ? ", then on iPhone" : ", then mirrored") : "")")
                .font(.caption2.monospaced())
                .lineLimit(2)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(onPhone ? Color.blue.opacity(0.88) : Color.purple.opacity(0.88), in: .rect(cornerRadius: 12))
        .padding(.horizontal, 12)
        .padding(.top, 54)
        .allowsHitTesting(false)
        // The shots' label, not the page: it stays small at the largest text sizes, so it covers none of the page.
        .dynamicTypeSize(...DynamicTypeSize.large)
        .accessibilityIdentifier("browser.placement.caption")
    }
}

@MainActor
private final class BrowserPlacementDemoFixture: ObservableObject {
    let kind: String
    let address: String
    let preference: BrowserOpenDefault
    let decision: BrowserPagePlacement
    let directory: StreamedBrowserDirectory
    let native: NativeBrowserTabs
    let source: WorkspaceTabsSource
    /// The Mac's synthetic pages drawn on the stream pages, so `close()` can take them away.
    private let backdrops = NSHashTable<UIView>.weakObjects()
    private static let backdropTag = 0x1_61

    static let addresses: [String: String] = [
        "public": "https://example.com/",
        "html": "file:///Users/aziz/artifacts/browser-open-on-phone/report.html",
        "unreadable": "file:///private/tmp/outside-workspace/report.html",
        "signin": "https://github.com/manaflow-ai/cmux/pulls",
        "localhost": "http://localhost:3000/",
        // A Mac loopback page by its address, as an agent's dev server opens (I61: its host is the
        // label the bottom row's ‹ › had covered).
        "loopback": "http://127.0.0.1:8791/",
        "private": "http://studio.local:5173/",
        "blank": "about:blank",
        "macfile": "file:///Users/aziz/Desktop/screenshot.png",
        // The Mac's `localhost` pages whose dev server is not running (I61), with a Mac that forwards
        // `localhost` and refuses the port as its host does ("Nothing is listening on port …"): a new
        // tab, and a tab the Mac restored after a restart (an update) under a new surface id.
        // `-cmux-mobile-gallery-appearance light|dark` picks the scheme.
        "localhost-down": "http://127.0.0.1:8791/",
        "localhost-restored": "http://127.0.0.1:8791/",
        // The bottom row's ‹ › over a page on the phone (BrowserNavDimUITests): a white page, rustdoc's
        // dark theme (#353535, Aziz's doc.rust-lang.org tab) and a black one; `walkHistory()` gives
        // them history, so ‹ › show none, back, both or forward.
        "nav-white": navAddress("nav-white", page: 1),
        "nav-dark": navAddress("nav-dark", page: 1),
        "nav-black": navAddress("nav-black", page: 1),
        // An agent's self-contained report (BrowserImageReportScrollUITests): a dark page of large
        // inline PNG screenshots, a video placeholder and a table, read from the Mac as `html` is.
        "imagereport": "file:///Users/aziz/artifacts/mac-app-icon-setting/report.html",
        "imagereport-bare": "file:///Users/aziz/artifacts/mac-app-icon-setting/report.html",
    ]

    /// The Mac a `localhost-*` page belongs to: named as Aziz's (a long name the page's copy carries).
    static let macName = "Aziz's MacBook Pro (NIGHTLY)"

    /// `-cmux-mobile-gallery-appearance light|dark`: the scheme the shots use (else the system's).
    let scheme: ColorScheme? = {
        let arguments = ProcessInfo.processInfo.arguments
        let look = arguments.firstIndex(of: "-cmux-mobile-gallery-appearance").flatMap { i in arguments.indices.contains(i + 1) ? arguments[i + 1] : nil }
        return look == "dark" ? .dark : look == "light" ? .light : nil
    }()

    init(kind: String) {
        let address = Self.addresses[kind] ?? Self.addresses["html"]!
        let preference = BrowserOpenDefault.current()
        let directory = StreamedBrowserDirectory()
        // `loopback` (I61): the Mac's page has history, as Aziz's error page had, so ‹ › are live
        // (the base drew the kit's Thumb Dock for them over the address).
        let transport = BrowserEventsDemoTransport(scene: kind == "loopback" ? "loopback" : "empty")
        directory.opener = { transport }
        let native = NativeBrowserTabs.unsaved()
        native.preference = { preference }
        // Linked: a page Automatic put on the phone that can't load there shows the Mac's page.
        native.mirrorAvailable = { [directory] _ in directory.isLive }
        native.readMacHTML = { url, _ in
            try await Task.sleep(for: .milliseconds(250))
            if url.path().hasPrefix("/private/tmp") {
                throw DemoUnreadable()
            }
            if kind == "imagereport" { return await BrowserPlacementDemoFixture.imageReportHTML() }
            return BrowserPlacementDemoFixture.reportHTML
        }
        let url = URL(string: address)
        let serverDown = kind.hasPrefix("localhost-")
        if serverDown {
            // A Mac that serves `localhost` (localhost-forward-v1) with nothing on the port: its
            // host refuses the connection in its own words, as `localhost.rs` does.
            native.forwarder = LocalhostForwarder { _, port in
                throw LinkError(code: "unavailable", message: "Nothing is listening on port \(port) on this Mac.")
            }
            native.macForwardsLocalhost = { _ in true }
        }
        let tab = WorkspaceTab(id: "placement-tab", kind: .browser, title: serverDown ? "Heavy" : kind.hasPrefix("nav-") ? "Page 1" : url?.lastPathComponent ?? "New Tab", url: url)
        let workspace = Workspace(id: "placement-workspace", macID: "demo", title: serverDown ? "Heavy" : "Agent report",
                                  directory: "/Users/aziz/artifacts", tabs: [tab], lastActivityAt: Date())
        let teams = serverDown
            ? [Team(id: "personal-demo", name: "Personal", macs: [MacDevice(id: "demo", name: Self.macName, isOnline: true)])]
            : []
        let store = AppStore(teams: teams, activeTeamID: teams.first?.id ?? "", workspaces: [workspace], feed: [], tabMemory: .inMemory())
        if kind == "localhost-restored" {
            // The Mac restarted (an update): its restored tab comes back under a new surface id.
            // Its `tab_` resource id stays the same: the phone knows it is the same tab.
            native.listed(macID: "demo", browserTabs: [(id: "s1", url: url)], resources: ["s1": "tab_heavy"])
            native.listed(macID: "demo", browserTabs: [(id: tab.id, url: url)], resources: [tab.id: "tab_heavy"])
        } else {
            // The Mac's first list had no browser tab; its next list has this new one.
            native.listed(macID: "demo", browserTabs: [])
            native.listed(macID: "demo", browserTabs: [(id: tab.id, url: url)])
        }
        self.kind = kind
        self.address = address
        self.preference = preference
        decision = native.placement(for: url, macID: "demo")
        self.directory = directory
        self.native = native
        source = WorkspaceTabsSource(store: store, workspaceID: workspace.id, native: native, streamed: directory)
    }

    struct DemoUnreadable: LocalizedError {
        var errorDescription: String? { "/private/tmp/outside-workspace isn't inside a workspace folder on this Mac." }
    }

    /// The tab's page is the phone's own now (else it is mirrored from the Mac).
    var isOnPhone: Bool { native.isNative(tab: "placement-tab", macID: "demo") }

    func close() {
        for backdrop in backdrops.allObjects { backdrop.removeFromSuperview() }
        backdrops.removeAllObjects()
        directory.reset()
    }

    /// A streamed page shows the Mac's synthetic page inside the real stream view.
    func prepareCapture() {
        guard !isOnPhone else { return }
        // Every stream page in every window that has none yet: a page made again after the tab went
        // back to the mirror is a new view, and the phone's web page before it can leave another
        // window key.
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        for page in windows.flatMap({ pages(in: $0) }) where page.viewWithTag(Self.backdropTag) == nil {
            // Pinned to the page's edges: a stream page made again comes before its first layout
            // (zero size), which a frame-sized view would keep.
            let backdrop = makeBackdrop()
            page.addSubview(backdrop)
            NSLayoutConstraint.activate([
                backdrop.topAnchor.constraint(equalTo: page.topAnchor),
                backdrop.bottomAnchor.constraint(equalTo: page.bottomAnchor),
                backdrop.leadingAnchor.constraint(equalTo: page.leadingAnchor),
                backdrop.trailingAnchor.constraint(equalTo: page.trailingAnchor),
            ])
            // For the UI test: the shot waits until the Mac's page is drawn.
            page.accessibilityValue = "demo-mac-page"
        }
    }

    private func makeBackdrop() -> UIView {
        let background = UIView()
        background.tag = Self.backdropTag
        background.backgroundColor = UIColor(white: 0.13, alpha: 1)
        background.translatesAutoresizingMaskIntoConstraints = false
        background.isUserInteractionEnabled = false
        background.accessibilityElementsHidden = true
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        // A dev server that isn't running: the Mac's browser shows its own error page.
        let lines: [(String, UIFont.TextStyle)] = kind.hasPrefix("localhost-")
            ? [("This site can't be reached", .title2), ("127.0.0.1 refused to connect.", .body),
               ("Streamed from the Mac's browser · \(address)", .footnote)]
            : [("Streaming from the Mac", .title2), ("The Mac's own browser, signed in as on the Mac.", .body), (address, .footnote)]
        for (text, style) in lines {
            let label = UILabel()
            label.text = text
            label.font = .preferredFont(forTextStyle: style)
            label.textColor = .white
            label.numberOfLines = 0
            stack.addArrangedSubview(label)
        }
        background.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: background.topAnchor, constant: 150),
            stack.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -24),
        ])
        backdrops.add(background)
        return background
    }

    /// The stream views: by class, as SwiftUI can set the representable's accessibility identifier
    /// (`browser.stream`) over the view's own (`browser.page`) once the tree is read.
    private func pages(in view: UIView) -> [UIView] {
        if String(describing: type(of: view)) == "StreamView" || view.accessibilityIdentifier == "browser.page" { return [view] }
        return view.subviews.flatMap { pages(in: $0) }
    }

    /// A `nav-*` page: one color whatever the scheme (it runs under the bottom row). Each page is its
    /// own `data:` address: WebKit keeps no history entry for a `pushState` in an `about:blank`
    /// document (a Mac file's page), so ‹ › never lit there.
    nonisolated static func navAddress(_ kind: String, page: Int) -> String {
        let colors: (page: String, ink: String)
        switch kind {
        case "nav-white": colors = ("#ffffff", "#111111")
        // rustdoc's dark theme, the doc.rust-lang.org page Aziz saw the faint ‹ › over.
        case "nav-dark": colors = ("#353535", "#dddddd")
        default: colors = ("#000000", "#eeeeee")
        }
        let html = """
        <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>Page \(page)</title>
        <style>
        html,body{margin:0;background:\(colors.page);color:\(colors.ink)}
        body{font-family:-apple-system,system-ui,sans-serif;padding:150px 20px 0;min-height:200vh}
        h1{font-size:26px;margin:0 0 8px} p{opacity:.7;margin:0}
        </style></head><body>
        <h1>Page \(page)</h1><p>The row's ‹ › go back and forward through this tab's pages.</p>
        </body></html>
        """
        return "data:text/html;base64," + Data(html.utf8).base64EncodedString()
    }

    /// `nav-*`: follows `-cmux-mobile-browser-nav-steps` pages after the first, then goes
    /// `-cmux-mobile-browser-nav-back` steps back, as a person's taps would.
    func walkHistory() async {
        guard kind.hasPrefix("nav-") else { return }
        let arguments = ProcessInfo.processInfo.arguments
        func count(_ flag: String) -> Int {
            arguments.firstIndex(of: flag).flatMap { i in arguments.indices.contains(i + 1) ? Int(arguments[i + 1]) : nil } ?? 0
        }
        let steps = max(0, count("-cmux-mobile-browser-nav-steps")), back = min(max(0, count("-cmux-mobile-browser-nav-back")), steps)
        guard steps > 0, let model = await pageModel() else { return }
        await settle(model)
        for page in 2...(steps + 1) {
            guard let url = URL(string: Self.navAddress(kind, page: page)) else { return }
            model.load(url)
            await settle(model)
        }
        for _ in 0..<back {
            model.goBack()
            await settle(model)
        }
    }

    /// `imagereport`: the probe follows the page's scroll view (BrowserImageReportScrollUITests).
    func watchScroll() async {
        guard kind == "imagereport", let model = await pageModel() else { return }
        BrowserScrollFrameProbe.shared.watch(model.webView.scrollView)
    }

    private func pageModel() async -> BrowserTabModel? {
        for _ in 0..<150 {
            if let model = native.model(tab: "placement-tab", macID: "demo") { return model }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return nil }
        }
        return nil
    }

    /// Waits for the load to start and finish (at most 15 s), then a beat for the page to paint.
    private func settle(_ model: BrowserTabModel) async {
        do {
            try await Task.sleep(for: .milliseconds(400))
            var waited = 0
            while model.isLoading, waited < 150 {
                try await Task.sleep(for: .milliseconds(100))
                waited += 1
            }
            try await Task.sleep(for: .milliseconds(400))
        } catch {}
    }

    /// The `imagereport` page: 20 large screenshots inline as PNG `data:` addresses (each drawn here,
    /// 1600 x 1000 with text and shapes, so WebKit decodes a real PNG of a screenshot's size as it
    /// comes on screen), a video placeholder and a table, on a dark page as agents' reports are.
    nonisolated static func imageReportHTML() async -> String {
        await Task.detached(priority: .userInitiated) {
            var figures = ""
            for index in 0..<20 {
                let png = screenshotPNG(index).base64EncodedString()
                figures += "<figure><img alt=\"Capture \(index + 1)\" src=\"data:image/png;base64,\(png)\">"
                    + "<figcaption>Capture \(index + 1) · final fleet capture pending</figcaption></figure>\n"
                if index == 9 {
                    figures += "<h2>Recording</h2><div class=\"video\">▶</div>\n"
                }
            }
            var rows = ""
            for (name, text) in [("Implementation", "The setting's schema, migration, Settings UI, CLI, MCP and tests."),
                                 ("Real capture", "The embedded Settings and Dock capture shows Dark selected with a Light system interface."),
                                 ("Fleet", "The build reached packaging; a retry is running on a second worker and has not published yet."),
                                 ("PR", "Open and unmerged."), ("Checks", "Green: 33 passed and 0 failed.")] {
                rows += "<tr><th>\(name)</th><td>\(text)</td></tr>"
            }
            return """
            <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
            <title>Mac App Icon Setting</title>
            <style>
            body{font-family:-apple-system,system-ui,sans-serif;margin:0;padding:120px 14px 140px;background:#0d0f12;color:#e8e8ea}
            h1{font-size:26px;margin:0 0 8px} h2{font-size:19px;margin:28px 0 12px} p{color:#a8acb3}
            figure{margin:0 0 18px;background:#171a1f;border:1px solid #262a31;border-radius:12px;overflow:hidden}
            img{display:block;width:100%;height:auto} figcaption{font-size:12px;color:#8b9098;padding:8px 10px}
            .video{height:200px;border:1px solid #262a31;border-radius:12px;display:flex;align-items:center;justify-content:center;font-size:40px}
            table{border-collapse:collapse;width:100%;font-size:13px} th,td{border:1px solid #262a31;padding:10px;text-align:left;vertical-align:top}
            </style></head><body>
            <p>cmux 2.0 / macOS / Settings → Appearance</p><h1>Mac app icon</h1>
            <p>Automatic, Light and Dark choices, with real captures of each permutation below.</p>
            <h2>All requested permutations</h2>
            \(figures)
            <h2>Verification</h2><table>\(rows)</table>
            </body></html>
            """
        }.value
    }

    /// One 1600 x 1000 screenshot-like PNG: a desktop gradient, a window with a sidebar and rows of
    /// text, distinct per `index`.
    nonisolated private static func screenshotPNG(_ index: Int) -> Data {
        let size = CGSize(width: 1600, height: 1000)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            let cg = context.cgContext
            let hue = CGFloat(index % 20) / 20
            let colors = [UIColor(hue: hue, saturation: 0.55, brightness: 0.85, alpha: 1).cgColor,
                          UIColor(hue: hue + 0.3, saturation: 0.6, brightness: 0.35, alpha: 1).cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            }
            // Speckle: a photo desktop does not compress to nothing.
            var seed = UInt64(index + 1) &* 0x9E37_79B9_7F4A_7C15
            for _ in 0..<6000 {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                let x = CGFloat(seed >> 40 & 0x7FF) / 2048 * size.width
                let y = CGFloat(seed >> 20 & 0x3FF) / 1024 * size.height
                UIColor(white: CGFloat(seed & 0xFF) / 255, alpha: 0.35).setFill()
                cg.fill(CGRect(x: x, y: y, width: 6, height: 6))
            }
            let window = CGRect(x: 260, y: 140, width: 1080, height: 720)
            UIColor(white: 0.96, alpha: 1).setFill()
            UIBezierPath(roundedRect: window, cornerRadius: 18).fill()
            UIColor(white: 0.88, alpha: 1).setFill()
            cg.fill(CGRect(x: window.minX, y: window.minY + 18, width: 260, height: window.height - 36))
            let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 22), .foregroundColor: UIColor.darkGray]
            for row in 0..<16 {
                ("Setting \(row + 1): app icon \(index % 3 == 0 ? "Automatic" : index % 3 == 1 ? "Light" : "Dark")" as NSString)
                    .draw(at: CGPoint(x: window.minX + 300, y: window.minY + 40 + CGFloat(row) * 42), withAttributes: attributes)
            }
        }
    }

    static let reportHTML = """
    <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>Browser open-on-phone report</title>
    <style>
    body{font-family:-apple-system,system-ui,sans-serif;margin:0;padding:150px 20px 40px;background:#f6f7f9;color:#111}
    @media (prefers-color-scheme:dark){body{background:#111;color:#eee}.card{background:#1c1c1e!important}}
    h1{font-size:26px;margin:0 0 6px} p{color:#666;margin:0 0 16px}
    .card{background:#fff;border-radius:14px;padding:14px 16px;margin:10px 0;box-shadow:0 1px 3px rgba(0,0,0,.08)}
    .ok{color:#1a7f37;font-weight:600}
    </style></head><body>
    <h1>Agent report</h1><p>report.html, read from the Mac over the link and shown in this iPhone's WebKit.</p>
    <div class="card"><b>Fleet build</b><br><span class="ok">passed</span> · 4 min 12 s</div>
    <div class="card"><b>Tests</b><br><span class="ok">38 of 38 passed</span></div>
    <div class="card"><b>Screenshots</b><br>24 permutations captured</div>
    <input id="filter" type="search" placeholder="Filter results" aria-label="Filter results"
      style="width:100%;box-sizing:border-box;font-size:17px;padding:12px 14px;border-radius:12px;border:1px solid #c7c7cc;margin-top:6px">
    </body></html>
    """
}
/// `imagereport-bare`: the image report in a plain web view filling the screen.
private struct BareReportPage: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let web = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        web.isOpaque = false
        web.backgroundColor = .black
        BrowserScrollFrameProbe.shared.watch(web.scrollView)
        // task-owner: the demo page's one load; the page lives as long as the launch
        Task { @MainActor in web.loadHTMLString(await BrowserPlacementDemoFixture.imageReportHTML(), baseURL: nil) }
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}
}
#endif
