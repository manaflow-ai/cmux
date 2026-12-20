@testable import CmuxNextOnboarding
import Foundation
import Testing

@MainActor @Suite
struct ImmersiveLaunchTourTests {
    @Test(arguments: [true, false])
    func onlyTheFirstTourDecidesWhatFollowsRestore(completed: Bool) async throws {
        let suite = "cmux.launch-tour.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for early in [true, false] {
            let tour = ImmersiveLaunchTour()
            var order: [String] = []
            if early { tour.finish(completed: completed, defaults: defaults) }
            tour.afterRestore(defaults: defaults, settings: { nil }, restoreWorkspaces: {
                order.append("restore")
            }, showSetup: { order.append("setup") }, onSkip: { order.append("skip") })
            if !early {
                await Task.yield()
                #expect(order.isEmpty)
                tour.finish(completed: completed, defaults: defaults)
            }
            tour.finish(completed: !completed, defaults: defaults)
            let deadline = ContinuousClock.now + .seconds(2)
            while order.count < 2 && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(order == ["restore", completed ? "setup" : "skip"])
        }
    }
}
