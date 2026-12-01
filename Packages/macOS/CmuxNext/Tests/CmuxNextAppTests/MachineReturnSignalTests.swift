@testable import CmuxNextApp
import CmuxNextRemote
import CmuxNextWakeups
import Testing

/// Every moment a dropped link is worth trying again reaches an SSH machine
/// as its own wake reason: activation, system wake and a network change.
/// Before this, nothing sent `.networkChanged` though the unreachable status
/// said "It tries again when the network changes".
@MainActor
@Suite struct MachineReturnSignalTests {
    @Test func eachSignalMapsToItsOwnWake() {
        #expect(SSHService.wake(for: .appActivated) == .appActivated)
        #expect(SSHService.wake(for: .systemWake) == .systemWake)
        #expect(SSHService.wake(for: .networkChanged) == .networkChanged)
    }

    @Test func aNetworkChangeDoesNotRetryARefusedSignIn() {
        var machine = SSHConnectionMachine()
        machine.handle(.connect)
        machine.handle(.failed(.authFailed("Permission denied (publickey)")))
        machine.handle(.wake(SSHService.wake(for: .networkChanged)))
        #expect(!machine.mayAttempt)
        machine.handle(.wake(SSHService.wake(for: .systemWake)))
        #expect(machine.mayAttempt)
    }
}
