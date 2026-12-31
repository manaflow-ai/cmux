#if os(iOS)
import CmuxMobileAuth
import CmuxMobileFeed
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileShell

/// A cold launch straight into a workspace (a restored session, a `cmux://workspace/…` link): RootView
/// built the signed-in shell before its coordinator arrived, then built it again with the coordinator.
/// The shell's model is kept from the first creation (``KeptModel``), and the second view's
/// change-only `onChange(of: live)` never fired, so the kept model stayed on the offline backend:
/// no Agent Chats, and terminals "Still connecting to <Mac>" over a link that was up (pair 1 over a
/// real link, 2026-12-03). The real ShellView is hosted here twice on one kept model.
@MainActor @Suite(.sharedChiefScreen) struct ShellAttachesLiveOnColdLaunchTests {
    /// Never dials: the test needs the coordinator handed over, not a link.
    struct NoDial: MacLinkDialer {
        func dial(_ endpoint: LinkEndpoint, transport: CmuxMobileTransport.TransportKind, accessToken: String) async throws -> any MacLink {
            throw LinkError(code: "timeout", message: "")
        }
    }

    static func coordinator(_ directory: URL) -> LiveCoordinator {
        LiveCoordinator(
            store: AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory()),
            api: LiveAPI(baseURL: URL(string: "https://127.0.0.1:9")!) { _ in "token" },
            identity: DeviceIdentity(link: UUID().uuidString, presence: UUID().uuidString),
            userID: "user-\(UUID().uuidString)", deviceName: "iPhone", transport: .wireGuard, dialer: NoDial(),
            feedStore: FeedStore(items: []), snapshots: LiveSnapshotStore(directory: directory),
            watchesConnectivity: false
        )
    }

    @Test func aShellBuiltAgainAfterItsCoordinatorArrivedHandsTheCoordinatorToItsKeptModel() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cmux-shell-attach-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
        let auth = CmuxMobileAuthModel.live(environment: ["CMUX_MOBILE_MOCK_AUTH": "1"], bundleIdentifier: nil,
                                            devTag: nil, devBuild: false)
        let suite = "cmux-shell-attach-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let sidebar = SidebarModel()
        let options = ShellLaunchOptions(arguments: [])
        let kept = KeptModel<ShellModel>()
        func shell(_ live: LiveCoordinator?) -> ShellView {
            ShellView(store: store, auth: auth, settings: settings, sidebar: sidebar, live: live, options: options, kept: kept)
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        defer { window.isHidden = true }

        // The first frame: the session has not resolved, so there is no coordinator yet.
        window.rootViewController = UIHostingController(rootView: shell(nil))
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        let model = kept.model(key: auth.isReviewDemo) {
            Issue.record("the first ShellView built no model")
            return ShellModel(store: store, auth: auth, settings: settings, sidebar: sidebar)
        }
        #expect(model.live == nil)
        #expect(!(model.creator.backend is MultiMacWorkspaceBackend))

        // The coordinator arrives and RootView builds the shell again: a new view on the kept model.
        let live = Self.coordinator(directory)
        defer { live.stop() }
        window.rootViewController = UIHostingController(rootView: shell(live))
        window.layoutIfNeeded()
        for _ in 0..<300 where model.live !== live {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.live === live, "the shell kept no coordinator after a cold launch")
        #expect(model.creator.backend is MultiMacWorkspaceBackend, "the shell stayed on its offline backend")

        // Built again with the same coordinator (every RootView update): wired once, not again.
        let backend = model.creator.backend as AnyObject
        window.rootViewController = UIHostingController(rootView: shell(live))
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.creator.backend as AnyObject === backend)
    }

    /// The handover itself: a coordinator the shell has not got is attached; the one it has is left as it is.
    @Test func followAttachesOnlyANewCoordinator() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cmux-shell-follow-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
        let auth = CmuxMobileAuthModel.live(environment: ["CMUX_MOBILE_MOCK_AUTH": "1"], bundleIdentifier: nil,
                                            devTag: nil, devBuild: false)
        let suite = "cmux-shell-follow-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ShellModel(store: store, auth: auth, settings: SettingsStore(defaults: defaults), sidebar: SidebarModel())
        model.attach(live: nil)
        let live = Self.coordinator(directory)
        defer { live.stop() }
        model.follow(live: live)
        #expect(model.live === live)
        let backend = model.creator.backend as AnyObject
        #expect(backend is MultiMacWorkspaceBackend)
        model.follow(live: live)
        #expect(model.creator.backend as AnyObject === backend)
        model.follow(live: nil)
        #expect(model.live == nil)
        #expect(!(model.creator.backend is MultiMacWorkspaceBackend))
    }
}
#endif
