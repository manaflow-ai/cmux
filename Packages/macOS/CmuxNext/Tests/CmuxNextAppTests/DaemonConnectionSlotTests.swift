import CmuxNextDaemon
import CmuxNextDaemonService
import Foundation
import Testing

/// The control socket must be able to obtain the daemon connection while the app actor is
/// occupied by an updater install. A slot read is deliberately independent of that actor.
@Suite struct DaemonConnectionSlotTests {
    @Test func connectionIsReadableOffTheAppActor() async {
        let connection = DaemonConnection(endpoint: DaemonEndpoint(socketPath: "/tmp/cmux-sync-slot-test"))
        let slot = DaemonConnectionSlot()
        slot.set(connection)

        let read = await Task.detached { slot.value === connection }.value
        #expect(read)
        slot.set(nil)
        #expect(slot.value == nil)
    }
}
