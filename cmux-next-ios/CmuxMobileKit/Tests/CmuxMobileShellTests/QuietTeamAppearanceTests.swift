#if os(iOS)
import CmuxMobileAuth
import CmuxMobileFeed
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileShell

/// Redundant-UI audit shell-13 (Aziz's rule "no banners, toasts or cards for minor things"): a
/// team's color and icon save silently. The color shows here at once; when the account's
/// `PUT /prefs` fails, it stays on this iPhone and the failure goes to the log, with no
/// "Saved on this iPhone only" toast. This fails if that toast comes back.
@MainActor @Suite(.serialized) struct QuietTeamAppearanceTests {
    struct NoDial: MacLinkDialer {
        func dial(_ endpoint: LinkEndpoint, transport: CmuxMobileTransport.TransportKind, accessToken: String) async throws -> any MacLink {
            throw LinkError(code: "timeout", message: "")
        }
    }

    @Test func aTeamColorThatCannotReachTheAccountIsKeptHereWithNoToast() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cmux-quiet-appearance-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AppStore.mock()
        let team = try #require(store.teams.first)
        // `setAppearance` keeps the color in the standard defaults: put the mock team's back after.
        let key = "cmuxMobile.teamAppearance.\(team.id)"
        let saved = UserDefaults.standard.data(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        let auth = CmuxMobileAuthModel.live(environment: ["CMUX_MOBILE_MOCK_AUTH": "1"], bundleIdentifier: nil,
                                            devTag: nil, devBuild: false)
        let suite = "cmux-quiet-appearance-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let shell = ShellModel(store: store, auth: auth, settings: SettingsStore(defaults: defaults), sidebar: SidebarModel())
        // Port 9 on loopback refuses at once, so the `PUT /prefs` fails.
        let live = LiveCoordinator(
            store: store,
            api: LiveAPI(baseURL: URL(string: "https://127.0.0.1:9")!) { _ in "token" },
            identity: DeviceIdentity(link: UUID().uuidString, presence: UUID().uuidString),
            userID: "user-\(UUID().uuidString)", deviceName: "iPhone", transport: .wireGuard, dialer: NoDial(),
            feedStore: FeedStore(items: []), snapshots: LiveSnapshotStore(directory: directory),
            watchesConnectivity: false
        )
        defer { live.stop() }
        shell.attach(live: live)
        shell.toast = nil

        let appearance = TeamAppearance(colorHex: "#FF9500", emoji: "🚀")
        shell.saveAppearance(appearance, for: team)
        for _ in 0..<400 where store.teams.first(where: { $0.id == team.id })?.appearance != appearance {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(store.teams.first { $0.id == team.id }?.appearance == appearance, "the color shows here at once")
        // Long enough for the refused PUT to come back and (before) set the toast.
        try await Task.sleep(for: .milliseconds(600))
        #expect(shell.toast == nil, "a team color saved only here says nothing")
    }
}
#endif
