import Foundation
import Testing
@testable import CmuxNextMobile

/// CMUX-2252: the person's `mobile.phoneAlerts` on hostd's stdin. hostd reads whether the person is at the Mac itself,
/// sends an agent's ask to the phone quiet while they are and rings it when they are away, or always with `always`
/// (cmux-mobile-host `presence.rs`).
struct MobileHostPresenceTests {
    @Test func lineIsExactlyTheHostProtocol() {
        #expect(String(decoding: MobileHostLaunch.phoneAlertsLine(ringsAlways: false), as: UTF8.self)
            == #"{"type":"phone_alerts","phone_alerts":"when_away"}"# + "\n")
        #expect(String(decoding: MobileHostLaunch.phoneAlertsLine(ringsAlways: true), as: UTF8.self)
            == #"{"type":"phone_alerts","phone_alerts":"always"}"# + "\n")
    }

    /// Rings only when away until the person says always; each new hostd hears the latest.
    @Test func aNewHostdHearsThePhoneAlertsSetting() async {
        let supervisor = MobileHostSupervisor()
        #expect(await !supervisor.switches.ringsAlways)
        await supervisor.setPhoneAlerts(ringsAlways: true)
        #expect(await supervisor.switches.ringsAlways)
    }
}
