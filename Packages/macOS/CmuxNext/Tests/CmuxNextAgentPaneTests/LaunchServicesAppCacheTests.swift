import AppKit
@testable import CmuxNextAgentPane
import CmuxNextCompat
import CmuxNextTestSupport
import Foundation
import Testing

@MainActor
struct LaunchServicesAppCacheTests {
    private nonisolated final class ProbeBox: Sendable {
        nonisolated struct State {
            var now: ContinuousClock.Instant
            var urls: [String: URL]
            var calls = 0
            var browserList: [URL]
            var browserCalls = 0
        }

        let state: Mutex<State>

        init(start: ContinuousClock.Instant, urls: [String: URL] = [:], browserList: [URL] = []) {
            self.state = Mutex(State(now: start, urls: urls, browserList: browserList))
        }
    }

    private final class CallCounter {
        var count = 0
    }

    @Test func bundleURLCacheAvoidsRepeatedLookupsAndRefreshesStaleEntriesOffMain() async {
        let start = ContinuousClock.now
        let firstURL = URL(fileURLWithPath: "/Applications/Cursor.app")
        let updatedURL = URL(fileURLWithPath: "/Applications/Cursor2.app")
        let box = ProbeBox(start: start, urls: ["com.todesktop.cursor": firstURL])

        let cache = LaunchServicesBundleURLCache(
            ttl: .seconds(30),
            now: { box.state.withLock { $0.now } },
            lookup: { bundleID in
                box.state.withLock { state in
                    state.calls += 1
                    return state.urls[bundleID]
                }
            }
        )
        let apps = WorkspaceEditorApplications(bundleCache: cache)

        // First call resolves synchronously once.
        #expect(apps.applicationURL(bundleID: "com.todesktop.cursor") == firstURL)
        #expect(box.state.withLock { $0.calls } == 1)

        // Repeated calls within TTL hit cache with zero LaunchServices lookups.
        box.state.withLock { $0.now = start + .seconds(10) }
        #expect(apps.applicationURL(bundleID: "com.todesktop.cursor") == firstURL)
        #expect(apps.applicationURL(bundleID: "com.todesktop.cursor") == firstURL)
        #expect(box.state.withLock { $0.calls } == 1)

        // Past TTL: returns cached URL immediately and triggers one background refresh.
        box.state.withLock { state in
            state.now = start + .seconds(31)
            state.urls["com.todesktop.cursor"] = updatedURL
        }
        #expect(apps.applicationURL(bundleID: "com.todesktop.cursor") == firstURL)
        #expect(apps.applicationURL(bundleID: "com.todesktop.cursor") == firstURL)

        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if box.state.withLock({ $0.calls >= 2 }),
               apps.applicationURL(bundleID: "com.todesktop.cursor") == updatedURL {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(box.state.withLock { $0.calls } == 2)
        #expect(apps.applicationURL(bundleID: "com.todesktop.cursor") == updatedURL)
    }

    @Test func workspaceBrowsersCacheListAndDisplayNames() async {
        let start = ContinuousClock.now
        let safari = URL(fileURLWithPath: "/Applications/Safari.app")
        let chrome = URL(fileURLWithPath: "/Applications/Google Chrome.app")
        let box = ProbeBox(start: start, browserList: [safari])
        let nameCalls = CallCounter()

        let browsers = AgentPaneWorkspaceBrowsers(
            ttl: .seconds(30),
            now: { box.state.withLock { $0.now } },
            computeApps: {
                box.state.withLock { state in
                    state.browserCalls += 1
                    return state.browserList
                }
            },
            displayNameLookup: { url in
                nameCalls.count += 1
                return url.deletingPathExtension().lastPathComponent
            }
        )

        #expect(browsers.applications() == [safari])
        #expect(browsers.applications() == [safari])
        #expect(box.state.withLock { $0.browserCalls } == 1)

        #expect(browsers.displayName(of: safari) == "Safari")
        #expect(browsers.displayName(of: safari) == "Safari")
        #expect(nameCalls.count == 1)

        // Stale refresh runs off main and updates subsequent call.
        box.state.withLock { state in
            state.now = start + .seconds(31)
            state.browserList = [chrome, safari]
        }
        #expect(browsers.applications() == [safari])

        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if box.state.withLock({ $0.browserCalls >= 2 }),
               browsers.applications() == [chrome, safari] {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(box.state.withLock { $0.browserCalls } == 2)
        #expect(browsers.applications() == [chrome, safari])
    }

    @Test func attachmentSourceIconsShareAnsweredAcrossInstances() throws {
        let suite = "attachment-source-cache-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let paneA = AttachmentSourceIcons(defaults: defaults, ownBundleId: "com.cmuxterm.test")
        let paneB = AttachmentSourceIcons(defaults: defaults, ownBundleId: "com.cmuxterm.test")

        #expect(paneB.dataURL("com.apple.finder") == nil)
        paneA.noteAnswered("com.apple.finder")
        // Second pane sees newly persisted source on next check and caches it for subsequent hits.
        let url = paneB.dataURL("com.apple.finder")
        #expect(url?.hasPrefix("data:image/png;base64,") == true)
        #expect(paneB.dataURL("com.apple.finder") == url)
    }
}
