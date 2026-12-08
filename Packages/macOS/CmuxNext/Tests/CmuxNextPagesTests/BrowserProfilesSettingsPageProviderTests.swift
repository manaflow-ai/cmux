import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing

@Suite("Browser Profiles Settings Page Provider")
struct BrowserProfilesSettingsPageProviderTests {
    private enum StubError: Error { case unknown }

    @MainActor
    @Test func servesCookieStatsSetDefaultAndDeleteRPC() async throws {
        var activeDefault = "default"
        var profiles: Set<String> = ["default", "p-work", "p-staging"]
        let provider = BrowserProfilesSettingsPageProvider(
            readStats: {
                [
                    "default": BrowserProfileStatsPayload(cookieCount: 12, siteCount: 2, sites: ["github.com", "linear.app"]),
                ]
            },
            setDefaultProfile: { id in
                guard profiles.contains(id) else { throw StubError.unknown }
                activeDefault = id
                return activeDefault
            },
            deleteProfile: { id in
                guard profiles.contains(id), id != "default", id != activeDefault else { throw StubError.unknown }
                profiles.remove(id)
            }
        )
        let ctx = PageCallContext(page: "cmux.settings", userGesture: true, gestureEvent: nil)

        let stats = try await provider.call(BrowserProfilesSettingsPageProvider.statsOp, params: .object([:]), context: ctx)
        let defaultStats = stats["profiles"]?["default"]
        #expect(defaultStats?["cookie_count"]?.intValue == 12)
        #expect(defaultStats?["site_count"]?.intValue == 2)

        let reply = try await provider.call(BrowserProfilesSettingsPageProvider.setDefaultOp, params: .object(["id": .string("p-work")]), context: ctx)
        #expect(reply["default_id"]?.stringValue == "p-work")
        #expect(activeDefault == "p-work")

        // Cannot delete active default; non-default deletes cleanly.
        await #expect(throws: PageError.self) {
            _ = try await provider.call(BrowserProfilesSettingsPageProvider.deleteOp, params: .object(["id": .string("p-work")]), context: ctx)
        }
        let deleted = try await provider.call(BrowserProfilesSettingsPageProvider.deleteOp, params: .object(["id": .string("p-staging")]), context: ctx)
        #expect(deleted["deleted"]?.boolValue == true)
        #expect(!profiles.contains("p-staging"))

        await #expect(throws: PageError.self) {
            _ = try await provider.call(BrowserProfilesSettingsPageProvider.setDefaultOp, params: .object(["id": .string("missing")]), context: ctx)
        }
    }
}
