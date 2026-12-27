@testable import CmuxNextApp
import Testing

/// A Classic Cloud workspace's new browser shortcut keeps the machine as its first destination.
struct MachineBrowserPlacementTests {
    @Test func classicMachineUsesMachineBrowserBeforeRuntimeProbe() {
        #expect(BrowserPlacement.resolve(isLocal: false, machine: "cloud-v1-demo", hostAvailable: false, classic: true)
                == .machine("cloud-v1-demo"))
    }

    @Test func anOrdinaryRemoteMachineStillWaitsForItsHost() {
        #expect(BrowserPlacement.resolve(isLocal: false, machine: "ssh-build", hostAvailable: false) == .local)
        #expect(BrowserPlacement.resolve(isLocal: false, machine: "ssh-build", hostAvailable: true) == .machine("ssh-build"))
    }
}
