@testable import CmuxNextCloud
import Foundation
import Testing

/// Which link a cmux tab may take as this build's sign-in callback when macOS would give it to another app.
@MainActor
struct CloudExactCallbackTests {
    private let configuration = CloudConfiguration.resolve(bundleID: "com.cmuxterm.app", bundled: [:], process: [:], isDebugBuild: false)

    @Test func onlyTheConfiguredSchemeAndTheExactHost() throws {
        #expect(configuration.isExactCallback(configuration.callbackURL))
        let scheme = configuration.callbackScheme
        for (link, exact) in [("\(scheme)://auth-callback?cmux_auth_state=s", true), ("\(scheme.uppercased())://auth-callback/?code=c", true),
                              ("\(scheme)x://auth-callback", false), ("\(scheme):auth-callback", false), ("\(scheme):///auth-callback", false),
                              ("\(scheme)://auth-callback/more", false), ("\(scheme)://u@auth-callback", false), ("\(scheme)://auth-callback:1", false),
                              ("\(scheme)://auth-callback.example", false), ("\(scheme)://settings/auth-callback", false), ("https://auth-callback", false)] {
            #expect(configuration.isExactCallback(try #require(URL(string: link))) == exact, "\(link)")
        }
    }

    /// Without a sign-in in progress no tab finishes one, and another link is not judged at all.
    @Test func noSignInTakesNoCallback() throws {
        let name = "CloudExactCallbackTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let auth = CloudAuth(configuration: configuration, environment: [:], defaults: defaults, captureFixture: true)
        let page = try #require(URL(string: "https://cmux.example/handler/native-sign-in"))
        #expect(auth.acceptsTabCallback(configuration.callbackURL, from: [page]) == false)
        #expect(auth.acceptsTabCallback(try #require(URL(string: "slack://open")), from: [page]) == nil)
    }
}
