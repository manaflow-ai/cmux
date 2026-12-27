import CmuxNextCompat
@testable import CmuxNextMacScreen
import Testing

@MainActor
struct ComputerUseAppNameCacheTests {
    private nonisolated final class LookupBox: Sendable {
        nonisolated struct State {
            var names: [String: String]
            var calls = 0
        }

        let state: Mutex<State>

        init(names: [String: String]) {
            self.state = Mutex(State(names: names))
        }
    }

    @Test func resolvedAppNamesAreCachedAndMissesRetry() {
        let box = LookupBox(names: ["com.apple.Safari": "Safari"])
        let state = CmuxRemoteComputerUseState()
        state.appNameResolver = { appID in
            box.state.withLock { data in
                data.calls += 1
                return data.names[appID]
            }
        }

        #expect(state.appName("com.apple.Safari") == "Safari")
        #expect(state.appName("com.example.Later") == "com.example.Later")
        #expect(box.state.withLock { $0.calls } == 2)

        // Second pass hits cache for Safari, only retries previously missing app.
        box.state.withLock { $0.names["com.example.Later"] = "Later App" }
        #expect(state.appName("com.apple.Safari") == "Safari")
        #expect(state.appName("com.example.Later") == "Later App")
        #expect(box.state.withLock { $0.calls } == 3)

        // Third pass hits cache for both apps (0 LaunchServices lookups).
        #expect(state.appName("com.apple.Safari") == "Safari")
        #expect(state.appName("com.example.Later") == "Later App")
        #expect(box.state.withLock { $0.calls } == 3)
    }
}
