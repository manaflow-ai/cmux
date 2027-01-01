@testable import CmuxNextBrowser
import Foundation
import Testing

@MainActor
struct BrowserExternalAppsFlowCacheTests {
    @Test func flowPageTrackingAndNoAppQuietWindowStayExact() throws {
        let suite = "BrowserExternalAppsFlowCacheTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let apps = BrowserExternalApps(defaults: defaults, ownSchemes: ["cmux-test"], appFor: { _ in nil })
        var now = Date(timeIntervalSinceReferenceDate: 1_000)
        apps.now = { now }

        let flow1 = try #require(URL(string: "https://auth.example.com/start?1"))
        let flow2 = try #require(URL(string: "https://auth.example.com/start?2"))
        #expect(!apps.startedFlow(first: flow1, requested: nil))

        apps.noteFlowPage(flow1)
        apps.noteFlowPage(flow2)
        apps.noteFlowPage(flow1) // promotes without duplicating
        #expect(apps.startedFlow(first: nil, requested: flow1))
        #expect(apps.startedFlow(first: flow2, requested: nil))

        // Flow capacity drops oldest URL from both array and lookup set.
        for i in 0..<20 {
            let url = try #require(URL(string: "https://auth.example.com/flow/\(i)"))
            apps.noteFlowPage(url)
        }
        #expect(!apps.startedFlow(first: flow1, requested: nil))
        #expect(!apps.startedFlow(first: flow2, requested: nil))
        let newest = try #require(URL(string: "https://auth.example.com/flow/19"))
        #expect(apps.startedFlow(first: newest, requested: nil))

        // Missing-app quiet window suppresses repeats within 5s and fires again after expiry.
        let missing = try #require(URL(string: "unknown-scheme://open"))
        var notices = 0
        apps.open(missing, from: nil, userGesture: false) { _, _, _ in notices += 1 }
        apps.open(missing, from: nil, userGesture: false) { _, _, _ in notices += 1 }
        #expect(notices == 1)

        now = now.addingTimeInterval(6)
        apps.open(missing, from: nil, userGesture: false) { _, _, _ in notices += 1 }
        #expect(notices == 2)
    }
}
