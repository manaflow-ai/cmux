#if DEBUG && os(iOS)
import CmuxMobileBrowserStream
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileSettings
import CmuxMobileTransport
import CmuxMobileWorkspaces
import CmuxTabsKit
import SwiftUI

/// Sign-ins from Macs, end to end on synthetic data: a Mac lists a new browser tab at its dev
/// server's sign-in-only page (`http://localhost:38617/dashboard`), the real rule puts it on the
/// phone (the demo pins Open New Pages to Always on iPhone), the real `NativeBrowserTabs` asks (the production alert on
/// the production tab page), takes the Mac's `site-data` frame and sets it in the Mac's own data
/// store, and the page loads through the real `localhost` forwarder from an in-process server that
/// shows whether the request carried the sign-in cookie. Nothing leaves the simulator.
///
/// `-cmux-mobile-browser-signin ask|switch-off|older-mac|refused|settings`, the Mac's choice
/// `-cmux-mobile-signin-choice ask|always|never`, Settings' Macs `-cmux-mobile-signin-macs 0|1|3`
/// (with `-cmux-mobile-signin-open-mac ID` to open one Mac's page, `-cmux-mobile-signin-stored` for a Mac
/// whose pages keep sign-ins here), `-cmux-mobile-signin-autoanswer
/// allow|alwaysAllow|dontAllow` (the demo answers the alert itself after a moment: a What's New clip
/// taps nothing), and `-cmuxMobile.settings.appearance light|dark`.
@MainActor
public struct BrowserSignInDemoRoot: View {
    public static var isRequested: Bool {
        ProcessInfo.processInfo.arguments.contains("-cmux-mobile-browser-signin")
    }

    @State private var fixture: BrowserSignInDemoFixture
    @State private var showingOverview = false
    @AppStorage("cmuxMobile.settings.appearance") private var appearance = AppearanceMode.system.rawValue

    public init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        _fixture = State(initialValue: DemoFixtures.once { BrowserSignInDemoFixture(arguments: arguments) })
    }

    private var colorScheme: ColorScheme? {
        switch AppearanceMode(rawValue: appearance) {
        case .dark: .dark
        case .light: .light
        case .system, nil: nil
        }
    }

    public var body: some View {
        Group {
            if fixture.scene == "settings" {
                BrowserSettingsDemoStack(settings: fixture.settings, store: fixture.store, signIns: fixture.signIns,
                                         openMac: fixture.openMac)
            } else {
                TabsView(source: fixture.source, isShowingOverview: $showingOverview)
                    .tabsKitTheme(.mobile)
                    .tint(CmuxMobileTheme.standard.colors.label.color)
                    .overlay(alignment: .top) { caption }
                    .overlay(alignment: .top) { toast }
            }
        }
        .preferredColorScheme(colorScheme)
        .task { await fixture.start() }
    }

    /// What the Mac and the phone did, for the screenshot (the page itself shows the result).
    private var caption: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Mac: \(fixture.macLine) · choice: \(fixture.signIns.choice(for: BrowserSignInDemoFixture.macID).title)")
                .font(.caption.weight(.semibold))
            Text(fixture.handOffLine)
                .font(.caption2.monospaced())
                .lineLimit(2)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.indigo.opacity(0.9), in: .rect(cornerRadius: 12))
        .padding(.horizontal, 12)
        .padding(.top, 54)
        .allowsHitTesting(false)
        .dynamicTypeSize(...DynamicTypeSize.large)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("browser.signin.caption")
    }

    /// The workspace toast as `WorkspaceScreen` draws it in the app (the same row, glass and type),
    /// at the top under the bar and this demo's caption.
    @ViewBuilder private var toast: some View {
        if let text = fixture.source.toastText {
            let theme = CmuxMobileTheme.standard
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                ToastSymbolImage(fixture.source.toastSymbol)
                Text(text).fixedSize(horizontal: false, vertical: true)
            }
            .font(theme.type.meta.weight(.semibold))
            .foregroundStyle(theme.colors.label.color)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: 40)
            .glassEffect(.regular, in: .rect(cornerRadius: 20, style: .continuous))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("browser.signin.toast")
            .padding(.horizontal, 20)
            .padding(.top, 112)
        }
    }
}

@MainActor
@Observable
final class BrowserSignInDemoFixture {
    static let macID = "demo-signin-mac"
    static let macName = "Aziz's MacBook Pro"
    static let port: UInt16 = 38617
    static let address = "http://localhost:\(port)/dashboard"

    let scene: String
    let openMac: String?
    /// The answer the demo gives the alert by itself (nil: the person's tap).
    let autoAnswer: MacSignInAnswer?
    let settings: SettingsStore
    let store: AppStore
    let signIns: MacSignIns
    let native: NativeBrowserTabs
    let source: WorkspaceTabsSource
    /// What the phone asked the Mac for, if anything (the caption).
    var handOffLine = "site-data: not asked"
    let macLine: String
    @ObservationIgnored private var started = false

    init(arguments: [String]) {
        func value(_ flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { i in arguments.indices.contains(i + 1) ? arguments[i + 1] : nil }
        }
        let scene = value("-cmux-mobile-browser-signin") ?? "ask"
        let suite = "browser-signin-demo"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let signIns = MacSignIns(defaults: defaults)
        let macCount = scene == "settings" ? max(0, min(3, Int(value("-cmux-mobile-signin-macs") ?? "1") ?? 1)) : 1
        let macs = [
            MacDevice(id: Self.macID, name: Self.macName, isOnline: true),
            MacDevice(id: "demo-mac-studio", name: "Studio Mac", isOnline: true),
            MacDevice(id: "demo-mac-mini", name: "Build Mac mini", isOnline: false),
        ].prefix(macCount)
        let url = URL(string: Self.address)
        let tab = WorkspaceTab(id: "signin-tab", kind: .browser, title: "Acme Dashboard", url: url)
        let workspace = Workspace(id: "signin-workspace", macID: Self.macID, title: "acme-web",
                                  directory: "~/Development/acme-web", tabs: [tab], lastActivityAt: Date())
        let team = Team(id: "personal-demo", name: "Personal", macs: Array(macs))
        let store = AppStore(teams: [team], activeTeamID: team.id, workspaces: [workspace], feed: [], tabMemory: .inMemory())
        // The Mac's `version`: the switch on, off, or a Mac from before the switch.
        let capabilities: Set<String> = switch scene {
        case "switch-off": ["localhost-forward-v1", NativeBrowserTabs.siteDataSwitchCapability]
        case "older-mac": ["localhost-forward-v1"]
        default: ["localhost-forward-v1", NativeBrowserTabs.siteDataSwitchCapability, NativeBrowserTabs.siteDataCapability]
        }
        store.macCapabilities = [Self.macID: capabilities]
        if scene == "settings" {
            // Settings' other Macs: the Studio's switch is off, the mini is an older Mac.
            store.macCapabilities["demo-mac-studio"] = [NativeBrowserTabs.siteDataSwitchCapability]
        }
        // `-cmux-mobile-signin-choice` for the demo Mac; with three Macs in Settings, one of each.
        if let choice = value("-cmux-mobile-signin-choice").flatMap(MacSignInTransfer.init(rawValue:)) {
            signIns.setChoice(choice, for: Self.macID)
        }
        if scene == "settings", macCount >= 3 {
            signIns.setChoice(.always, for: "demo-mac-studio")
            signIns.setChoice(.never, for: "demo-mac-mini")
        }
        // `-cmux-mobile-signin-stored`: the demo Mac's pages keep web data here, so Remove Sign-ins
        // and Remove All Sign-ins from Macs are live.
        if scene == "settings", arguments.contains("-cmux-mobile-signin-stored") {
            _ = signIns.dataStore(for: Self.macID)
        }
        let native = NativeBrowserTabs(defaults: defaults, signIns: signIns)
        native.preference = { .phone }
        native.seedWindow = .zero
        native.mirrorAvailable = { _ in false }
        // The Mac's dev server, reached through the real `localhost` forwarder.
        native.forwarder = LocalhostForwarder { _, _ in DemoDevServerChannel() }
        native.macForwardsLocalhost = { _ in true }
        native.macHandsSiteData = { [store] in
            $0.flatMap { store.macCapabilities[$0] }?.contains(NativeBrowserTabs.siteDataCapability) ?? false
        }
        native.macHasSiteDataSwitch = { [store] in
            $0.flatMap { store.macCapabilities[$0] }?.contains(NativeBrowserTabs.siteDataSwitchCapability) ?? false
        }
        native.macName = { _ in Self.macName }
        self.scene = scene
        openMac = value("-cmux-mobile-signin-open-mac")
        autoAnswer = value("-cmux-mobile-signin-autoanswer").flatMap(MacSignInAnswer.init(rawValue:))
        settings = SettingsStore(defaults: defaults)
        self.store = store
        self.signIns = signIns
        self.native = native
        source = WorkspaceTabsSource(store: store, workspaceID: workspace.id, native: native, streamed: StreamedBrowserDirectory())
        macLine = capabilities.contains(NativeBrowserTabs.siteDataCapability) ? "shares sign-ins"
            : capabilities.contains(NativeBrowserTabs.siteDataSwitchCapability) ? "sharing off" : "older cmux"
        native.siteData = { [weak self] _, tab, url, trigger in
            // hostd's answer: the tab's site only (`localhost`), its cookie with the Mac's own expiry.
            // `refused`: the Mac's tab is in a private (incognito) window: hostd refuses `forbidden`.
            let refused = scene == "refused"
            self?.handOffLine = "site-data \(tab) trigger=\(trigger.rawValue) → \(refused ? "forbidden (incognito)" : "1 cookie")"
            guard !refused else { return nil }
            let expires = Int64(Date().timeIntervalSince1970 * 1000) + 30 * 86_400_000
            return Data("""
            {"v":1,"site":"localhost","url":"\(url)","handed_at_ms":0,"cookies":[
              {"name":"acme_session","value":"demo-aziz","domain":"localhost","path":"/","expires_ms":\(expires),
               "secure":false,"http_only":true,"same_site":"lax"},
              {"name":"other_site","value":"x","domain":"example.com","path":"/","secure":true,"http_only":false}],
             "local_storage":[{"origin":"http://localhost:\(Self.port)","items":[["acme.theme","system"]]}]}
            """.utf8)
        }
    }

    /// A clean Mac store (an earlier run's Allow must not show as signed in), then the Mac lists its
    /// new tab and the rule places it.
    func start() async {
        guard !started, scene != "settings" else { return }
        started = true
        _ = signIns.dataStore(for: Self.macID)
        await signIns.removeData(for: Self.macID)
        native.listed(macID: Self.macID, browserTabs: [])
        native.listed(macID: Self.macID, browserTabs: [(id: "signin-tab", url: URL(string: Self.address))])
        guard let autoAnswer else { return }
        // The alert shows, stays long enough to read, then the demo answers it as a tap would.
        for _ in 0..<100 where native.model(tab: "signin-tab", macID: Self.macID)?.signInPrompt == nil {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
        do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
        native.model(tab: "signin-tab", macID: Self.macID)?.answerSignInPrompt(autoAnswer)
    }
}

/// The Mac's dev server: `/dashboard` shows who is signed in when the request carries the
/// `acme_session` cookie, else its sign-in page. Light and dark follow the page's scheme.
final class DemoDevServerChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32 = 1
    private let lock = NSLock()
    private var request = Data()
    private let stream: AsyncStream<Data>
    private let replies: AsyncStream<Data>.Continuation
    private var iterator: AsyncStream<Data>.Iterator?

    init() {
        (stream, replies) = AsyncStream<Data>.makeStream()
        iterator = stream.makeAsyncIterator()
    }

    func send(_ data: Data) async throws {
        let heads: [String] = lock.withLock {
            request.append(data)
            var heads: [String] = []
            while let end = request.range(of: Data("\r\n\r\n".utf8)) {
                heads.append(String(decoding: request[..<end.lowerBound], as: UTF8.self))
                request.removeSubrange(..<end.upperBound)
            }
            return heads
        }
        for head in heads {
            let cookie = head.split(separator: "\r\n").first { $0.lowercased().hasPrefix("cookie:") }.map(String.init) ?? ""
            let signedIn = cookie.contains("acme_session=demo-aziz")
            let body = Self.page(signedIn: signedIn)
            replies.yield(Data("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\n\r\n\(body)".utf8))
        }
    }

    func receive() async throws -> Data? {
        var next = lock.withLock { iterator }
        let data = await next?.next()
        lock.withLock { iterator = next }
        return data
    }

    func close(code: String, reason: String) async { replies.finish() }

    static func page(signedIn: Bool) -> String {
        let main = signedIn
            ? """
            <div class="badge ok" id="state">Signed in</div>
            <h1>Welcome back, Aziz</h1>
            <p>Signed in with your session from the Mac's browser.</p>
            <div class="card"><b>Deploys</b><br>3 today · last 4 min ago</div>
            <div class="card"><b>Open issues</b><br>12 assigned to you</div>
            """
            : """
            <div class="badge" id="state">Signed out</div>
            <h1>Sign in to Acme</h1>
            <p>This page needs your account.</p>
            <input placeholder="Email" aria-label="Email"><input placeholder="Password" type="password" aria-label="Password">
            <button>Sign In</button>
            """
        return """
        <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>Acme Dashboard</title>
        <style>
        :root{color-scheme:light dark}
        body{font-family:-apple-system,system-ui,sans-serif;margin:0;padding:150px 20px 40px;background:#f6f7f9;color:#111}
        @media (prefers-color-scheme:dark){body{background:#111;color:#eee}.card,input{background:#1c1c1e!important;color:#eee}}
        h1{font-size:28px;margin:10px 0 6px} p{color:#777;margin:0 0 16px}
        .badge{display:inline-block;padding:4px 10px;border-radius:99px;background:#8e8e93;color:#fff;font-weight:600;font-size:13px}
        .badge.ok{background:#1a7f37}
        .card{background:#fff;border-radius:14px;padding:14px 16px;margin:10px 0;box-shadow:0 1px 3px rgba(0,0,0,.08)}
        input{display:block;width:100%;box-sizing:border-box;font-size:17px;padding:12px 14px;border-radius:12px;border:1px solid #c7c7cc;margin:8px 0;background:#fff}
        button{width:100%;font-size:17px;padding:12px;border-radius:12px;border:0;background:#0a84ff;color:#fff;font-weight:600}
        </style></head><body>\(main)</body></html>
        """
    }
}
#endif
