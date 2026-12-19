#if DEBUG && os(iOS)
import CmuxMobileBrowserStream
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileWorkspaces
import CmuxTabsKit
import SwiftUI

/// Settings → Browser → Open New Pages on tabs that came by different paths, changed while they
/// are open (T118, `BrowserOpenDefaultLiveUITests`). A synthetic Mac (the browser-events demo
/// transport) lists two browser tabs in its first list, one of which it then restores under a new
/// surface id (a restart); a terminal tab opens a third through Open Link. Each choice is saved
/// through `SettingsStore` (the write Settings → Browser makes), and the real `NativeBrowserTabs`
/// and production TabsKit page show each tab on the phone (WebKit) or streamed.
///
/// Launch with `-cmux-mobile-open-default-live`; `CMUX_MOBILE_DEMO_OPEN_DEFAULT=automatic|phone|stream`
/// is the choice it starts with. The choice is kept in preferences of the demo's own, never the app's.
@MainActor
public struct BrowserOpenDefaultLiveDemoRoot: View {
    public static var isRequested: Bool {
        ProcessInfo.processInfo.arguments.contains("-cmux-mobile-open-default-live")
    }

    @State private var fixture = DemoFixtures.once("open-default-live") { OpenDefaultLiveFixture() }
    @State private var showingOverview = false

    public init() {}

    public var body: some View {
        TabsView(source: fixture.source, isShowingOverview: $showingOverview)
            .tabsKitTheme(.mobile)
            .tint(CmuxMobileTheme.standard.colors.label.color)
            .overlay(alignment: .top) { panel }
    }

    /// The choice, the terminal's link, and where each browser tab shows now.
    private var panel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ForEach(BrowserOpenDefault.allCases) { choice in
                    Button(choice.shortTitle) { fixture.settings.browserOpenDefault = choice }
                        .buttonStyle(.borderedProminent)
                        .tint(fixture.settings.browserOpenDefault == choice ? .orange : .gray)
                        .controlSize(.small)
                        .accessibilityIdentifier("openDefault.live.choice.\(choice.rawValue)")
                        .accessibilityAddTraits(fixture.settings.browserOpenDefault == choice ? .isSelected : [])
                }
                Button("Terminal Link") { Task { await fixture.openTerminalLink() } }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("openDefault.live.terminalLink")
            }
            ForEach(fixture.browserTabs) { tab in
                let onPhone = fixture.native.isNative(tab: tab.id, macID: OpenDefaultLiveFixture.macID)
                Text(verbatim: "\(tab.title): \(onPhone ? "On iPhone" : "Streamed from Mac")")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(onPhone ? Color.blue.opacity(0.88) : Color.purple.opacity(0.88), in: .capsule)
                    .accessibilityIdentifier("openDefault.live.tab.\(tab.title)")
                    .accessibilityValue(onPhone ? "phone" : "stream")
            }
        }
        .padding(10)
        .background(.black.opacity(0.55), in: .rect(cornerRadius: 12))
        .padding(.horizontal, 12)
        .padding(.top, 54)
        .dynamicTypeSize(...DynamicTypeSize.large)
    }
}

@MainActor
private final class OpenDefaultLiveFixture {
    static let macID = "demo"
    static let suite = "cmux-mobile-open-default-live-demo"
    let settings: SettingsStore
    let native: NativeBrowserTabs
    let directory = StreamedBrowserDirectory()
    let store: AppStore
    let source: WorkspaceTabsSource

    init() {
        let defaults = UserDefaults(suiteName: Self.suite) ?? .standard
        defaults.removePersistentDomain(forName: Self.suite)
        let start = ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_OPEN_DEFAULT"].flatMap(BrowserOpenDefault.init(rawValue:)) ?? .automatic
        defaults.set(start.rawValue, forKey: BrowserOpenDefault.defaultsKey)
        settings = SettingsStore(defaults: defaults)
        let transport = BrowserEventsDemoTransport(scene: "empty")
        directory.opener = { transport }
        // The tabs keep what they keep in preferences of the demo's own too (this build's store).
        let kept = UserDefaults(suiteName: Self.suite + ".tabs") ?? defaults
        kept.removePersistentDomain(forName: Self.suite + ".tabs")
        native = NativeBrowserTabs(defaults: kept)
        native.preference = { BrowserOpenDefault.current(defaults) }
        native.mirrorAvailable = { [directory] _ in directory.isLive }
        let synced = URL(string: "https://example.com/")
        let restored = URL(string: "https://example.org/")
        let workspace = Workspace(id: "open-default-live", macID: Self.macID, title: "Open New Pages", directory: "/Users/aziz/project",
                                  tabs: [WorkspaceTab(id: "s-synced", kind: .browser, title: "Synced", url: synced),
                                         WorkspaceTab(id: "s-restored", kind: .browser, title: "Restored", url: restored),
                                         WorkspaceTab(id: "t-term", kind: .terminal, title: "zsh", subtitle: "/Users/aziz/project")],
                                  lastActivityAt: Date())
        store = AppStore(teams: [], activeTeamID: "", workspaces: [workspace], feed: [], tabMemory: .inMemory())
        // The Mac's first list: both tabs were open on the Mac before this iPhone listed it.
        native.listed(macID: Self.macID, browserTabs: [(id: "s-synced", url: synced), (id: "s-before-restart", url: restored)],
                      resources: ["s-synced": "tab_synced", "s-before-restart": "tab_restored"])
        // The Mac restarted (an update): it restored the second tab under a new surface id.
        native.listed(macID: Self.macID, browserTabs: [(id: "s-synced", url: synced), (id: "s-restored", url: restored)],
                      resources: ["s-synced": "tab_synced", "s-restored": "tab_restored"])
        native.retain(tabs: ["s-synced", "s-restored", "t-term"])
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        source = WorkspaceTabsSource(store: store, workspaceID: workspace.id, creator: creator, native: native, streamed: directory)
    }

    var browserTabs: [WorkspaceTab] {
        store.workspace(id: "open-default-live")?.tabs.filter { $0.kind == .browser } ?? []
    }

    /// Open Link on a link in the terminal (the Mac's Cmd-click): a browser tab beside it.
    func openTerminalLink() async {
        guard let url = URL(string: "https://github.com/manaflow-ai/cmux") else { return }
        await source.openLink(url, fromTab: "t-term")
    }
}
#endif
