#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileLive

/// A dial that never answers: the chat opens with no link, as it does while the link comes up.
private struct SilentDialer: MacLinkDialer {
    func dial(_ endpoint: LinkEndpoint, transport: CmuxMobileTransport.TransportKind, accessToken: String) async throws -> any MacLink {
        try await Task.sleep(for: .seconds(3600)) // test: the link never comes up; stop() cancels it
        throw LinkError(code: "test", message: "never answers")
    }
}

/// Aziz, I51 (2026-12-03), on an agent tab no one sent a message in: the phone showed "Agent
/// hasn't started in this tab. Send the first message from cmux on <Mac>; the chat continues
/// here." above the composer the moment it opened, under a terminal glyph. "I never want to see it
/// or anything that looks similar to it in UI UX again." The tab now opens on the phone's own
/// start (its first message starts the agent): the new-chat prompt and the composer, nothing else.
///
/// The coordinator's real `makeSource` for a tab the Mac lists with no acpmux session, and the
/// real chat screen on it, light and dark, at the simulator's own size (the captures are the
/// I51 report's).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct UnstartedAgentTabTests {
    let host = "svc-\(UUID().uuidString.prefix(8).lowercased()).cmuxMobile.test"
    let userID = "user-\(UUID().uuidString)"
    static let teamID = "t-unstarted-tab"

    func coordinator(_ store: AppStore) -> LiveCoordinator {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cmux-mobile-unstarted-\(UUID().uuidString)")
        let snapshots = LiveSnapshotStore(directory: directory)
        snapshots.save(LiveSnapshot(
            teamID: Self.teamID, teamName: "One",
            macs: [MacDevice(id: "m1", name: "MacBook Pro", isOnline: true)],
            linkedMacID: "m1",
            workspaces: ["m1": .init(workspaces: [], savedAt: Date(timeIntervalSince1970: 1_000))]
        ), accountID: userID)
        snapshots.flush()
        return LiveCoordinator(
            store: store,
            api: LiveAPI(baseURL: URL(string: "https://\(host)")!, session: ServiceStub.session()) { _ in "token" },
            identity: DeviceIdentity(link: UUID().uuidString, presence: UUID().uuidString),
            userID: userID, deviceName: "iPhone", transport: .wireGuard, dialer: SilentDialer(),
            feedStore: FeedStore(items: []), snapshots: snapshots
        )
    }

    @Test func anUnstartedAgentTabOpensWithOnlyItsPromptAndComposer() async throws {
        let macKey = "cmuxMobile.live.mac.\(Self.teamID)"
        UserDefaults.standard.removeObject(forKey: macKey)
        defer { UserDefaults.standard.removeObject(forKey: macKey) }
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
        let live = coordinator(store)
        defer { live.stop() }
        // Taken in the same turn as the init: other suites' coordinators set the shared directory too.
        let makeSource = AgentSessionDirectory.shared.makeSource
        let owner = try #require(live.sessions["m1"], "the snapshot's Mac has its session at launch")
        // The Mac lists the agent tab with no acpmux session: a chat no one sent a message in.
        var tree = try DaemonTree(reply: DaemonTreeTests.reply, macID: "m1")
        tree.agentTabs["s7"]?.session = nil
        owner.tree = tree

        // Aziz's tab: an agent the phone has no name or mark for.
        let summary = AgentSessionSummary(id: "s7", name: "New chat", harness: "", agentName: "Agent", cwd: "/Users/me/browser-dogfood",
                                          workspaceTitle: "Browser Dogfood", macName: "MacBook Pro", macID: "m1")
        let chat = AgentChatStore(source: makeSource(summary))
        let screen = UIHostingController(rootView: NavigationStack { AgentChatScreen(store: chat) })
        let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
        let bounds = scene?.screen.bounds ?? CGRect(x: 0, y: 0, width: 402, height: 874)
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: bounds)
        window.frame = bounds
        window.rootViewController = screen
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        // Whatever the source says on open has reached the store and drawn by now (the store
        // reads its events on its own task; the old notice came in its first batch).
        for _ in 0..<40 where chat.clientError == nil {
            try await Task.sleep(for: .milliseconds(25)) // test: a window for a notice on open, which must not come; load only shortens it
        }
        try await Task.sleep(for: .milliseconds(600)) // test: a window for a notice, which must not come, and for the screen to draw; load only shortens it
        for style in [UIUserInterfaceStyle.light, .dark] {
            window.overrideUserInterfaceStyle = style
            try await Task.sleep(for: .milliseconds(300)) // test: time for the style to draw before the screenshot, an attachment and not a check
            window.layoutIfNeeded()
            CATransaction.flush()
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { context in
                if !window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) {
                    window.layer.render(in: context.cgContext)
                }
            }
            if let png = image.pngData() {
                Attachment.record(png, named: "i51-unstarted-tab-\(style == .dark ? "dark" : "light").png")
            }
        }
        Attachment.record("I51 clientError=\(chat.clientError ?? "nil") turns=\(chat.turns.count) newChat=\(chat.isNewChat)",
                          named: "i51-unstarted-tab.txt")
        #expect(chat.clientError == nil, "nothing above the composer before a Send, not \"\(chat.clientError ?? "")\"")
        #expect(!chat.hasTurns, "no turn before a Send")
        #expect(chat.isNewChat, "the new-chat prompt shows")
    }
}
#endif
