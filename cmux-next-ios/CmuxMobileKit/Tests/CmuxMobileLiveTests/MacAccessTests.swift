#if os(iOS)
import Testing
@testable import CmuxMobileLive

/// Setup's Connect your Mac reads each Mac's answer about this phone
/// (`LiveCoordinator.macAccess`), not only the focused Mac's pairing state.
@Suite struct MacAccessTests {
    @Test func eachPairingStateSaysWhereTheMacStands() {
        #expect(LiveCoordinator.MacAccess(.waiting(mac: "Studio")) == .asking)
        #expect(LiveCoordinator.MacAccess(.waitingAfterNewKeys(mac: "Studio")) == .asking)
        #expect(LiveCoordinator.MacAccess(.paired) == .allowed)
        #expect(LiveCoordinator.MacAccess(.denied(mac: "Studio")) == .refused)
        #expect(LiveCoordinator.MacAccess(.failed("timeout")) == .refused)
        // Asking again (Retry) or not yet served: no answer, so the page says it is connecting.
        #expect(LiveCoordinator.MacAccess(.idle) == nil)
    }
}
#endif
