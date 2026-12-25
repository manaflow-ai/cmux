#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// Whether the Workspaces list draws with Metal is asked on every model and apply: the launch's environment is read
/// once for it (each read built the whole environment dictionary: 3 of the 9 samples the model took over 14 folds at
/// n5000), and the developer switch is still read live.
@MainActor
@Suite(.serialized) struct WorkspacesMetalListSwitchTests {
    @Test func theEnvironmentIsReadOnceAndTheSwitchLive() {
        let key = "devswitch.workspaces.metal"
        let was = UserDefaults.standard.string(forKey: key)
        defer {
            if let was { UserDefaults.standard.set(was, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        for _ in 0..<500 { _ = WorkspacesMetalList.isOn }
        #expect(WorkspacesMetalList.environmentReads == 1)
        let launched = ProcessInfo.processInfo.environment["CMUX_METAL_LIST"] == "1"
        #expect(WorkspacesMetalList.launchedOn == launched)
        UserDefaults.standard.set("on", forKey: key)
        #expect(WorkspacesMetalList.isOn)
        UserDefaults.standard.set("off", forKey: key)
        #expect(WorkspacesMetalList.isOn == launched)
        #expect(WorkspacesMetalList.environmentReads == 1)
    }
}
#endif
