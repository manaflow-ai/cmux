import AppKit
import CmuxNextCompat
@testable import CmuxNextPages
import Foundation
import Testing

@MainActor
struct LinkMenuAppCacheTTLTests {
    private nonisolated final class ProbeBox: Sendable {
        nonisolated struct State {
            var now: ContinuousClock.Instant
            var apps: [URL]
            var calls = 0
        }

        let state: Mutex<State>

        init(start: ContinuousClock.Instant, apps: [URL]) {
            self.state = Mutex(State(now: start, apps: apps))
        }
    }

    @Test func appsCacheAvoidsRefreshWithinTTLAndRefreshesOncePastTTL() async {
        let start = ContinuousClock.now
        let safari = URL(fileURLWithPath: "/Applications/Safari.app")
        let chrome = URL(fileURLWithPath: "/Applications/Google Chrome.app")
        let box = ProbeBox(start: start, apps: [safari])
        let cache = LinkMenuAppCache(
            ttl: .seconds(30),
            now: { box.state.withLock { $0.now } }
        )

        let compute: @Sendable () -> [URL] = {
            box.state.withLock { state in
                state.calls += 1
                return state.apps
            }
        }

        // First call computes synchronously once.
        #expect(cache.apps(for: "link:http", compute: compute) == [safari])
        #expect(box.state.withLock { $0.calls } == 1)

        // Repeated bursts within TTL do zero LaunchServices work and spawn zero refreshes.
        box.state.withLock { $0.now = start + .seconds(15) }
        #expect(cache.apps(for: "link:http", compute: compute) == [safari])
        #expect(cache.apps(for: "link:http", compute: compute) == [safari])
        #expect(box.state.withLock { $0.calls } == 1)

        // Past TTL: returns cached value immediately and kicks off one background refresh.
        box.state.withLock { state in
            state.now = start + .seconds(31)
            state.apps = [chrome, safari]
        }
        #expect(cache.apps(for: "link:http", compute: compute) == [safari])
        #expect(cache.apps(for: "link:http", compute: compute) == [safari])

        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if box.state.withLock({ $0.calls >= 2 }),
               cache.apps(for: "link:http", compute: compute) == [chrome, safari] {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(box.state.withLock { $0.calls } == 2)
        #expect(cache.apps(for: "link:http", compute: compute) == [chrome, safari])
    }

    @Test func symbolCacheReusesTemplateNSImage() throws {
        let first = try #require(LinkMenuAppCache.symbol(named: "link"))
        let second = try #require(LinkMenuAppCache.symbol(named: "link"))
        #expect(first === second)
        #expect(first.isTemplate)
    }
}
