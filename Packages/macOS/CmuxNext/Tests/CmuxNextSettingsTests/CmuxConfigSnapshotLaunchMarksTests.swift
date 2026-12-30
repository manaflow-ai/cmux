import CmuxNextSettings
import Foundation
import Testing

/// `CmuxConfigSnapshot.parse` names its steps as launch marks (`settings_read.snapshot.*`): the launch waits on
/// this parse before its first window, and a warm NIGHTLY launch spent 44-53 ms in it on a 56-byte file (cmux-ci
/// d484abd4), so the marks say which step that is. The printed lines are each step's cost in this process.
struct CmuxConfigSnapshotLaunchMarksTests {
    @Test func parseMarksEachStepInOrder() {
        let clock = ContinuousClock()
        var last = clock.now
        var steps: [(String, Double)] = []
        let root = JSONValue.object(["appearance": .object(["backgroundBlur": .string("glass")])])
        _ = CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: []) { name in
            let now = clock.now
            let ms = Double((now - last).components.attoseconds) / 1e15 + Double((now - last).components.seconds) * 1000
            steps.append((name, ms)); last = now
        }
        for (name, ms) in steps { print(String(format: "SNAPSHOT-STEP %8.2f ms %@", ms, name)) }
        #expect(steps.map(\.0) == ["schema", "browser_terminal", "motion_layout", "backgrounds", "agent_pane", "services",
                                   "theme_fonts", "densities"].map { "settings_read.snapshot.\($0)" })
    }
}
