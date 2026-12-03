import CmuxMobileAgentChat
import CmuxMobileAuth
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileShell

#if os(iOS)
/// The Feed is a DEV build's only (`FeedGate`, Aziz 2026-12-03: "let's hide feed for now, it only
/// goes into dev builds from now on."). A Release build (TestFlight, App Store) shows no Feed tab,
/// and nothing reaches the Feed's screen: a saved tab, a launch tab, every notification target and
/// every deep link land on a screen it has. A DEV build is unchanged. `ShellModel.feedEnabled`
/// takes the Release value here, in a DEBUG test build.
@MainActor @Suite(.serialized) struct FeedDevOnlyTests {
    let chat = AgentChatDestination(workspaceID: "w1", tabID: "t-chat")

    func shell(feedEnabled: Bool, saved: LastOpenLocation? = nil) -> ShellModel {
        let auth = CmuxMobileAuthModel.live(environment: ["CMUX_MOBILE_MOCK_AUTH": "1"], bundleIdentifier: "dev.cmux.mobile.tests",
                                            devTag: nil, devBuild: false)
        let defaults = UserDefaults(suiteName: "FeedDevOnlyTests-\(UUID().uuidString)")!
        return ShellModel(store: .mock(), auth: auth, settings: SettingsStore(defaults: defaults), sidebar: SidebarModel(),
                          lastOpen: LastOpenMemory(load: { saved }, save: { _ in }), feedEnabled: feedEnabled)
    }

    /// Every target a notification tap or a cmux link can resolve to (`NotificationTarget`).
    var everyTarget: [NotificationTarget] {
        [.chief(conversationID: nil), .chief(conversationID: "home"), .chat(chat), .workspace(id: "nope", tabID: nil),
         .workspaces, .wait, .feed]
    }

    @Test func theCompileTimeGateIsOnInThisDebugBuild() {
        // Tests build DEBUG, as every DEV build does; Release, TestFlight and AppStore never do.
        #expect(FeedGate.feedEnabled)
        #expect(shell(feedEnabled: FeedGate.feedEnabled).feedEnabled)
    }

    @Test func theTabBarHasNoFeedInRelease() {
        #expect(RootTab.shown(feedEnabled: false) == [.home, .workspaces, .settings])
        #expect(RootTab.shown(feedEnabled: true) == [.home, .workspaces, .feed, .settings])
    }

    @Test func aReleaseShellNeverSelectsTheFeed() {
        let shell = shell(feedEnabled: false)
        shell.tab = .workspaces
        shell.tab = .feed
        #expect(shell.tab == .home)
        #expect(shell.showsTabBar(on: shell.tab))
        #expect(RootTab.available(.feed, feedEnabled: false) == .home)
        for tab in [RootTab.home, .workspaces, .settings] {
            #expect(RootTab.available(tab, feedEnabled: false) == tab)
        }
    }

    /// A TestFlight user who left the app on the Feed lands on the first tab, Home.
    @Test func aSavedFeedTabOpensOnHome() {
        let shell = shell(feedEnabled: false, saved: LastOpenLocation(rootTab: RootTab.feed.rawValue))
        shell.beginRestore()
        #expect(shell.tab == .home)
        #expect(shell.feedPath.isEmpty)
    }

    @Test func noNotificationTargetReachesTheFeedInRelease() {
        for target in everyTarget {
            let shell = shell(feedEnabled: false)
            shell.tab = .settings
            shell.open(target: target)
            #expect(shell.tab != .feed, "\(target)")
            #expect(shell.feedPath.isEmpty, "\(target)")
        }
        // A chat opens on Home, which shows agent chats too.
        let shell = shell(feedEnabled: false)
        shell.open(target: .chat(chat))
        #expect(shell.tab == .home)
        #expect(shell.homePath.count == 1)
        // A Feed notification opens the default screen.
        shell.tab = .settings
        shell.open(target: .feed)
        #expect(shell.tab == .home)
        #expect(shell.routeFallbackTab == .home)
    }

    /// The whole tap path (`openRoute`): routes whose screen is gone settle on Home, never the Feed,
    /// and the toast does not name a Feed this build has no tab for.
    @Test func everyNotificationRouteLandsOffTheFeedInRelease() {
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
            let shell = shell(feedEnabled: false)
            shell.tab = .settings
            _ = shell.open(route)
            #expect(shell.tab != .feed, "\(route.kind)")
            #expect(shell.feedPath.isEmpty, "\(route.kind)")
            #expect(shell.toast?.text.contains("Feed") != true, "\(route.kind)")
        }
    }

    @Test func theFallbackToastNamesNoFeedInRelease() {
        let route = NotificationRoute(kind: "question", mac: "m", sessionID: "s")
        let release = NotificationTarget.fallbackToast(route, macName: "Studio", feedEnabled: false)
        #expect(release?.text.contains("Studio") == true)
        #expect(release?.text.contains("Feed") == false)
        let dev = NotificationTarget.fallbackToast(route, macName: "Studio", feedEnabled: true)
        #expect(dev?.text.contains("Showing the Feed") == true)
    }

    // MARK: DEV: unchanged

    @Test func aDevShellStillOpensTheFeed() {
        let shell = shell(feedEnabled: true)
        shell.tab = .feed
        #expect(shell.tab == .feed)
        #expect(shell.routeFallbackTab == .feed)
        shell.tab = .settings
        shell.open(target: .chat(chat))
        #expect(shell.tab == .feed)
        #expect(shell.feedPath == [chat])
        shell.tab = .settings
        shell.open(target: .feed)
        #expect(shell.tab == .feed)
        shell.tab = .settings
        shell.open(target: .wait)
        #expect(shell.tab == .feed)
        #expect(RootTab.available(.feed, feedEnabled: true) == .feed)
    }

    @Test func aDevRouteWhoseScreenIsGoneStillShowsTheFeed() {
        let shell = shell(feedEnabled: true)
        shell.tab = .settings
        _ = shell.open(NotificationRoute(kind: "terminal", mac: "m", workspaceID: "gone", tabID: "t"))
        #expect(shell.tab == .feed)
    }
}
#endif
