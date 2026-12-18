#if DEBUG && os(iOS)
import CmuxMobileBrowserStream
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileWorkspaces
import CmuxTabsKit
import SwiftUI
import UIKit

/// PROTOTYPE gallery for the page-history styles (`TabsKitHistoryStyle`): the production
/// TabsKit page with one web tab on the phone (WebKit), its history built by script, so
/// every style can be captured in every state. Back that leaves the tab shows the
/// workspace list stand-in instead of the tab.
///
/// Launch with `-cmux-mobile-tab-history STYLE` (today|split|address|dock|hold),
/// `-cmux-mobile-tab-history-steps N` (pages followed after the first, default 0) and
/// `-cmux-mobile-tab-history-back K` (steps back afterwards, default 0, so K > 0 leaves
/// forward history), and `-cmux-mobile-tab-history-then leave|scroll` (afterwards: Back
/// that leaves, or the page scrolled so the bar collapses). The style is written to the `devswitch.tabs.history` user default, so
/// Settings > Developer > Switches and `cmux-dev://switch?name=tabs.history&value=…` still flip it live.
@MainActor
public struct TabHistoryDemoRoot: View {
    public static var isRequested: Bool {
        ProcessInfo.processInfo.arguments.contains("-cmux-mobile-tab-history")
    }

    private static var seededStyle = false
    @State private var fixture: TabHistoryDemoFixture
    @State private var showingOverview = false
    /// `shell.toolbarPlacement`, live as in a workspace: the dock under Back or on the bottom edge.
    @AppStorage(CmuxMobilePreferences.Key.toolbarPlacement) private var toolbarPlacement = CmuxMobilePreferences.defaultToolbarPlacement

    public init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        func value(_ flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { i in arguments.indices.contains(i + 1) ? arguments[i + 1] : nil }
        }
        // Once per process: a later init (the scene redrawing) must not undo a switch the link flipped.
        if !Self.seededStyle {
            Self.seededStyle = true
            let style = TabsKitHistoryStyle.named(value("-cmux-mobile-tab-history"))
            UserDefaults.standard.set(style.rawValue, forKey: TabsKitHistoryStyle.defaultsKey)
        }
        // Once per launch (`DemoFixtures`): a fixture per build was a web view per build.
        _fixture = State(initialValue: DemoFixtures.once {
            TabHistoryDemoFixture(
                steps: Int(value("-cmux-mobile-tab-history-steps") ?? "") ?? 0,
                back: Int(value("-cmux-mobile-tab-history-back") ?? "") ?? 0,
                then: value("-cmux-mobile-tab-history-then") ?? "")
        })
    }

    private var theme: TabsKitTheme {
        var theme = TabsKitTheme.mobile
        theme.metrics.controlsEdge = WorkspaceToolbarPlacement.named(toolbarPlacement).controlsEdge
        return theme
    }

    public var body: some View {
        ZStack {
            if fixture.left {
                left
            } else {
                TabsView(source: fixture.source, isShowingOverview: $showingOverview)
                    .tabsKitTheme(theme)
                    .tint(CmuxMobileTheme.standard.colors.label.color)
            }
        }
        .task { await fixture.script() }
        // This root replaces RootView, so it takes the developer-switch link itself (same parse and apply).
        .onOpenURL { url in
            if case .devSwitch(let command)? = OpenedURL(url: url) { DevSwitches.apply(command) }
        }
    }

    /// What Back that leaves the tab lands on (the app's workspace list, here a stand-in).
    private var left: some View {
        VStack(spacing: 14) {
            Image(systemName: "square.stack.3d.up").font(.system(size: 40, weight: .regular))
            Text(verbatim: "Workspaces").font(.title2.weight(.semibold))
                .accessibilityIdentifier("tabHistory.left")
            Text(verbatim: "Back left the tab. The page's history stayed in it.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                fixture.left = false
            } label: {
                Text(verbatim: "Open “Agent research” again")
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("tabHistory.reopen")
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemGroupedBackground))
    }
}

@MainActor
@Observable
final class TabHistoryDemoFixture {
    /// Real pages, so titles, favicons and the history lists are what a person sees.
    static let pages = [
        "https://en.m.wikipedia.org/wiki/Terminal_emulator",
        "https://en.m.wikipedia.org/wiki/Tmux",
        "https://en.m.wikipedia.org/wiki/Unix_shell",
        "https://en.m.wikipedia.org/wiki/Z_shell",
        "https://en.m.wikipedia.org/wiki/Bash_(Unix_shell)",
    ]

    var left = false
    @ObservationIgnored let steps: Int
    @ObservationIgnored let back: Int
    @ObservationIgnored let then: String
    @ObservationIgnored let native: NativeBrowserTabs
    @ObservationIgnored let source: WorkspaceTabsSource
    @ObservationIgnored private let tabID = "history-tab"

    init(steps: Int, back: Int, then: String) {
        self.then = then
        self.steps = min(max(0, steps), Self.pages.count - 1)
        self.back = max(0, back)
        let suite = "tab-history-demo"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let native = NativeBrowserTabs(defaults: defaults)
        native.preference = { .phone }
        native.seedWindow = .zero
        let url = URL(string: Self.pages[0])
        let tab = WorkspaceTab(id: tabID, kind: .browser, title: "Terminal emulator", url: url)
        let workspace = Workspace(id: "history-workspace", macID: "demo", title: "Agent research",
                                  directory: "/Users/aziz/research", tabs: [tab], lastActivityAt: Date())
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [workspace], feed: [], tabMemory: .inMemory())
        native.listed(macID: "demo", browserTabs: [])
        native.listed(macID: "demo", browserTabs: [(id: tab.id, url: url)])
        self.native = native
        source = WorkspaceTabsSource(store: store, workspaceID: workspace.id, native: native,
                                     streamed: StreamedBrowserDirectory())
        source.exit = { [weak self] in self?.left = true }
    }

    /// Follows `steps` pages after the first, then goes `back` steps back.
    func script() async {
        guard let model = await waitForModel() else { return }
        await settle(model)
        for page in Self.pages.dropFirst().prefix(steps) {
            model.navigate(to: page)
            await settle(model)
        }
        for _ in 0..<min(back, steps) {
            model.goBack()
            await settle(model)
        }
        switch then {
        case "leave": source.leave(tabID)
        case "scroll":
            // A person's flick: the page's scroll view reports it like a drag.
            let scroll = model.webView.scrollView
            scroll.setContentOffset(CGPoint(x: 0, y: 600), animated: true)
        default: break
        }
    }

    private func waitForModel() async -> BrowserTabModel? {
        for _ in 0..<50 {
            if let model = native.model(tab: tabID, macID: "demo") { return model }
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
            try await Task.sleep(for: .milliseconds(600))
        } catch {}
    }
}
#endif
