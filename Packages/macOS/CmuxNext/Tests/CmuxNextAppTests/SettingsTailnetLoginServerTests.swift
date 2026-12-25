@testable import CmuxNextAccounts
import CmuxNextPages
import Foundation
import Testing

struct SettingsTailnetLoginServerTests {
    @Test func acceptsHTTPSHeadscaleEndpointAndNormalizesScheme() {
        #expect(TailnetLoginServerURL.validate(" HTTPS://headscale.example.test:443/control ", allowHTTP: false)
            == .valid("https://headscale.example.test:443/control"))
    }

    @Test func acceptsHTTPHeadscaleEndpointOnlyWhenExplicitlyAllowed() {
        #expect(TailnetLoginServerURL.validate("http://headscale.test:8080", allowHTTP: true)
            == .valid("http://headscale.test:8080"))
        #expect(TailnetLoginServerURL.validate("http://headscale.test:8080", allowHTTP: false) == .invalid)
    }

    @Test(arguments: [
        "headscale.test",
        "/headscale",
        "https://",
        "https://user:password@headscale.test",
        "https://headscale.test#fragment",
        "https://head scale.test",
    ])
    func rejectsInvalidEndpoints(_ value: String) {
        #expect(TailnetLoginServerURL.validate(value, allowHTTP: true) == .invalid)
    }

    @Test func omitsMissingOrBlankEndpoint() {
        #expect(TailnetLoginServerURL.validate(nil, allowHTTP: false) == .omitted)
        #expect(TailnetLoginServerURL.validate(" \n ", allowHTTP: true) == .omitted)
    }

    @MainActor
    @Test func invalidEndpointDoesNotLaunchTheCLI() async throws {
        var launched = false
        let provider = SettingsTailnet(environment: { nil }, cli: {
            launched = true
            return URL(fileURLWithPath: "/bin/false")
        })
        let result = try await provider.call(
            "cmux.settings.tailnet.connectVM",
            params: ["vm": "headscale", "key": "tskey-test", "loginServer": "http://[bad"],
            context: PageCallContext(page: PageDescriptor.settings.id, userGesture: true))

        #expect(result["ok"]?.boolValue == false)
        #expect(result["errorCode"]?.stringValue == "invalid_login_server")
        #expect(!launched)
    }
}
