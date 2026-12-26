@testable import CmuxNextApp
import CmuxNextBrowser
import CmuxNextBrowserCore
import CmuxNextSettings
import Foundation
import Testing

/// What a forced browser lock means once cmux reads it (cmux#89361): a list it cannot read opens no
/// website, and the two `BrowserAllow…` keys act only when `false`, all as in classic cmux.
@Suite struct BrowserManagedPolicyPreferenceTests {
    private func blocks(_ policy: [String: JSONValue], browserOff: Bool = false, _ url: String) -> Bool {
        BrowserOriginPolicy(managedPolicy: policy, browserOff: browserOff).blocks(URL(string: url)!)
    }

    @Test func aForcedListOpensOnlyItsWebsites() {
        let policy: [String: JSONValue] = ["BrowserURLAllowlist": ["*.example.com"]]
        #expect(!blocks(policy, "https://docs.example.com"))
        #expect(blocks(policy, "https://example.org"))
        #expect(!blocks([:], "https://example.org"))
        for unreadable in [[], true, 1, [1, 2], ["a": "b"]] as [JSONValue] {
            #expect(blocks(["BrowserURLAllowlist": unreadable], "https://example.com"), "\(unreadable)")
            #expect(!blocks(["BrowserURLAllowlist": unreadable], "http://localhost:3000"), "\(unreadable)")
        }
        #expect(!blocks(["BrowserURLAllowlist": "example.com, example.org"], "https://example.org"))
    }

    @Test func theAllowKeysActOnlyWhenFalse() {
        for value in [true, "no", 0] as [JSONValue] {
            #expect(!blocks(["BrowserAllowLocalhost": value], "http://localhost:3000"), "\(value)")
            #expect(!blocks(["BrowserAllowLocalFiles": value], "file:///tmp/a.html"), "\(value)")
        }
        #expect(blocks(["BrowserAllowLocalhost": false], "http://localhost:3000"))
        #expect(blocks(["BrowserAllowLocalFiles": false], "file:///tmp/a.html"))
        #expect(blocks([:], browserOff: true, "https://example.com"))
    }
}
