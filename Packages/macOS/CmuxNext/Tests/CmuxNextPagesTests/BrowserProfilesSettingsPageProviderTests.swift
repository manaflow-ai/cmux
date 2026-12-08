import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing

@Suite("Browser Profiles Settings Page Provider")
struct BrowserProfilesSettingsPageProviderTests {
    private enum StubError: Error { case unknown }

    @MainActor
    @Test func servesCookieStatsAndSetDefaultRPC() async throws {
        var activeDefault = "default"
        let provider = BrowserProfilesSettingsPageProvider(
            readStats: {
                [
                    "default": BrowserProfileStatsPayload(cookieCount: 12, siteCount: 2, sites: ["github.com", "linear.app"]),
                ]
            },
            setDefaultProfile: { id in
                guard id == "p-work" || id == "default" else { throw StubError.unknown }
                activeDefault = id
                return activeDefault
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

        await #expect(throws: PageError.self) {
            _ = try await provider.call(BrowserProfilesSettingsPageProvider.setDefaultOp, params: .object(["id": .string("missing")]), context: ctx)
        }
    }
}
