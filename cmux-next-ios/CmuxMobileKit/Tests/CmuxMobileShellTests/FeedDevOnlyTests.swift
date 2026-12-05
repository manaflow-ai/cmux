import CmuxMobileAgentChat
import CmuxMobileAuth
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileShell

#if os(iOS)
/// The Feed is hidden (`FeedGate`, Aziz 2026-12-03: "let's hide the feed tab from the ios app too,
/// since it's incomplete."): no Feed tab, and nothing reaches the Feed's screen. A saved tab, a
/// launch tab, every notification target and every deep link land on a screen the bar has. A DEV
/// build turns it back on with the `features.feed` switch, and then behaves as before; Release
/// builds ignore the switch. `ShellModel.feedEnabled` takes each value here, in a DEBUG test build.
@MainActor @Suite(.serialized) struct FeedDevOnlyTests {
    let chat = AgentChatDestination(workspaceID: "w1", tabID: "t-chat")

    func makeShell(feedEnabled: Bool, saved: LastOpenLocation? = nil) -> ShellModel {
        let auth = CmuxMobileAuthModel.live(environment: ["CMUX_MOBILE_MOCK_AUTH": "1"], bundleIdentifier: "dev.cmux.mobile.tests",
                                            devTag: nil, devBuild: false)
        let defaults = UserDefaults(suiteName: "FeedDevOnlyTests-\(UUID().uuidString)")!
        return ShellModel(store: .mock(), auth: auth, settings: SettingsStore(defaults: defaults), sidebar: SidebarModel(),
                          lastOpen: LastOpenMemory(load: { saved }, save: { _ in }), feedEnabled: feedEnabled)
    }

    /// Waits until the shell's moves have run (at most 2 s). `navigate` runs a move's steps at once
    /// only while no tracked stack is in a window anywhere in the process, and suites that put a
    /// shell on screen (WorkspaceOverPageTests, WorkspacesSplitTests, ShellAttachesLiveOnColdLaunchTests)
    /// run beside this one: then the steps run on the next frames, and a check in the same turn
    /// read the tab before the move (focused run 20261205T160401Z-28499: `.settings`, not `.feed`).
    func settled(_ shell: ShellModel) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while shell.navigator.running || !shell.navigator.queue.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Every target a notification tap or a cmux link can resolve to (`NotificationTarget`).
    var everyTarget: [NotificationTarget] {
        [.chief(conversationID: nil), .chief(conversationID: "home"), .chat(chat), .workspace(id: "nope", tabID: nil),
         .workspaces, .wait, .feed]
    }

    /// Hidden by default in every build; only a DEV build reads the switch.
    @Test func theSwitchDecidesOnlyInADevBuild() {
        #expect(!FeedGate.feedShipped)
        #expect(FeedGate.readsDevSwitch) // tests build DEBUG, as every DEV build does
        #expect(!FeedGate.isEnabled(stored: nil, readsDevSwitch: true))
        #expect(!FeedGate.isEnabled(stored: "off", readsDevSwitch: true))
        #expect(!FeedGate.isEnabled(stored: "bogus", readsDevSwitch: true))
        #expect(FeedGate.isEnabled(stored: "on", readsDevSwitch: true))
        // Release, Production, TestFlight, AppStore: the switch is ignored.
        #expect(!FeedGate.isEnabled(stored: "on", readsDevSwitch: false))
        #expect(!FeedGate.isEnabled(stored: nil, readsDevSwitch: false))
        // The switch is in the catalog Settings > Developer > Switches lists, off by default.
        let entry = DevSwitches.named("features.feed")
        #expect(entry == FeedGate.devSwitch)
        #expect(entry?.defaultValue == "off")
        #expect(entry?.allows("on") == true)
        let defaults = UserDefaults(suiteName: "FeedDevOnlyTests-\(UUID().uuidString)")!
        #expect(!FeedGate.isEnabled(in: defaults))
        DevSwitches.apply(.set(name: "features.feed", value: "on"), to: defaults)
        #expect(FeedGate.isEnabled(in: defaults))
    }

    /// Turning the switch off while on the Feed goes Home and drops a chat open on it.
    @Test func hidingTheFeedLiveLeavesIt() async {
        let shell = makeShell(feedEnabled: true)
        shell.tab = .settings
        shell.open(target: .chat(chat))
        await settled(shell)
        #expect(shell.tab == .feed)
        shell.feedEnabled = false
        #expect(shell.tab == .home)
        #expect(shell.feedPath.isEmpty)
        shell.feedEnabled = true
        shell.tab = .feed
        #expect(shell.tab == .feed)
    }

    @Test func theTabBarHasNoFeedWhileHidden() {
        #expect(RootTab.shown(feedEnabled: false) == [.home, .workspaces, .settings])
        #expect(RootTab.shown(feedEnabled: true) == [.home, .workspaces, .feed, .settings])
    }

    @Test func aHiddenFeedIsNeverSelected() {
        let shell = makeShell(feedEnabled: false)
        shell.tab = .workspaces
        shell.tab = .feed
        #expect(shell.tab == .home)
        #expect(shell.showsTabBar(on: shell.tab, layout: .phone))
        #expect(RootTab.available(.feed, feedEnabled: false) == .home)
        for tab in [RootTab.home, .workspaces, .settings] {
            #expect(RootTab.available(tab, feedEnabled: false) == tab)
        }
    }

    /// A person who left the app on the Feed (a TestFlight build that had it) lands on the first tab, Home.
    @Test func aSavedFeedTabOpensOnHome() {
        let shell = makeShell(feedEnabled: false, saved: LastOpenLocation(rootTab: RootTab.feed.rawValue))
        shell.beginRestore()
        #expect(shell.tab == .home)
        #expect(shell.feedPath.isEmpty)
    }

    @Test func noNotificationTargetReachesAHiddenFeed() async {
        for target in everyTarget {
            let shell = makeShell(feedEnabled: false)
            shell.tab = .settings
            shell.open(target: target)
            await settled(shell)
            #expect(shell.tab != .feed, "\(target)")
            #expect(shell.feedPath.isEmpty, "\(target)")
        }
        // A chat opens on Home, which shows agent chats too.
        let shell = makeShell(feedEnabled: false)
        shell.open(target: .chat(chat))
        await settled(shell)
        #expect(shell.tab == .home)
        #expect(shell.homePath.count == 1)
        // A Feed notification opens the default screen.
        shell.tab = .settings
        shell.open(target: .feed)
        await settled(shell)
        #expect(shell.tab == .home)
        #expect(shell.routeFallbackTab == .home)
    }

    /// The whole tap path (`openRoute`): routes whose screen is gone settle on Home, never the Feed,
    /// and the toast does not name a Feed this build has no tab for.
    @Test func everyNotificationRouteLandsOffAHiddenFeed() async {
        let routes = [
            NotificationRoute(kind: "completed", mac: "m"),
            NotificationRoute(kind: "question", mac: "m", sessionID: "s"),
            NotificationRoute(kind: "permission", mac: "m", sessionID: "s"),
            NotificationRoute(kind: "terminal", mac: "m", workspaceID: "gone", tabID: "t"),
            NotificationRoute(kind: "failed", workspaceID: "gone"),
            NotificationRoute(kind: "chief", mac: "m", conversationID: "home"),
            NotificationRoute(kind: "link", link: CmuxLink(url: URL(string: "cmux://workspace/ws_0123456789abcdef0123456789abcdef")!)),
        ]
        for route in routes {
            let shell = makeShell(feedEnabled: false)
            shell.tab = .settings
            _ = shell.open(route)
            await settled(shell)
            #expect(shell.tab != .feed, "\(route.kind)")
            #expect(shell.feedPath.isEmpty, "\(route.kind)")
            #expect(shell.toast?.text.contains("Feed") != true, "\(route.kind)")
        }
    }

    @Test func theFallbackToastNamesNoHiddenFeed() {
        let route = NotificationRoute(kind: "question", mac: "m", sessionID: "s")
        let release = NotificationTarget.fallbackToast(route, macName: "Studio", feedEnabled: false)
        #expect(release?.text.contains("Studio") == true)
        #expect(release?.text.contains("Feed") == false)
        let dev = NotificationTarget.fallbackToast(route, macName: "Studio", feedEnabled: true)
        #expect(dev?.text.contains("Showing the Feed") == true)
    }

    // MARK: DEV with features.feed on: as before

    @Test func aDevShellWithTheSwitchOnStillOpensTheFeed() async {
        let shell = makeShell(feedEnabled: true)
        shell.tab = .feed
        #expect(shell.tab == .feed)
        #expect(shell.routeFallbackTab == .feed)
        shell.tab = .settings
        shell.open(target: .chat(chat))
        await settled(shell)
        #expect(shell.tab == .feed)
        #expect(shell.feedPath == [chat])
        shell.tab = .settings
        shell.open(target: .feed)
        await settled(shell)
        #expect(shell.tab == .feed)
        shell.tab = .settings
        shell.open(target: .wait)
        await settled(shell)
        #expect(shell.tab == .feed)
        #expect(RootTab.available(.feed, feedEnabled: true) == .feed)
    }

    @Test func aDevRouteWithTheSwitchOnWhoseScreenIsGoneStillShowsTheFeed() async {
        let shell = makeShell(feedEnabled: true)
        shell.tab = .settings
        _ = shell.open(NotificationRoute(kind: "terminal", mac: "m", workspaceID: "gone", tabID: "t"))
        await settled(shell)
        #expect(shell.tab == .feed)
    }
}
#endif
