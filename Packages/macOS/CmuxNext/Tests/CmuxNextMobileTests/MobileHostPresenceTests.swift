import Foundation
import Testing
@testable import CmuxNextMobile

/// CMUX-2252: where the person is, on hostd's stdin. hostd sends an agent's ask to the phone quiet while the person
/// is at the Mac and rings it when they are away (cmux-mobile-host `presence.rs`).
struct MobileHostPresenceTests {
    @Test func lineIsExactlyTheHostProtocol() {
        #expect(String(decoding: MobileHostLaunch.presenceLine(away: false, ringsAlways: false), as: UTF8.self)
            == #"{"type":"presence","away":false,"phone_alerts":"when_away"}"# + "\n")
        #expect(String(decoding: MobileHostLaunch.presenceLine(away: true, ringsAlways: true), as: UTF8.self)
            == #"{"type":"presence","away":true,"phone_alerts":"always"}"# + "\n")
    }

    /// Nothing said yet: no line, so hostd rings every ask as before; once said, each new hostd hears it first.
    @Test func aNewHostdHearsWhereThePersonIsOnlyOnceTheAppKnows() async {
        let supervisor = MobileHostSupervisor()
        #expect(await supervisor.switches.presenceLine == nil)
        await supervisor.setPresence(away: false, ringsAlways: false)
        #expect(await supervisor.switches.presenceLine == MobileHostLaunch.presenceLine(away: false, ringsAlways: false))
    }
}
