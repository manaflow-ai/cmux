#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import Testing

/// Connect your Mac's step numbers: the iPhone's circle stays 22 pt, and at AX3 the number grew past
/// it ("1" half outside a clipped circle). The number stops growing at Large unless the circle grows too.
@Suite struct ConnectMacStepNumberTests {
    @Test func theNumberStaysInsideTheFixedCircle() {
        #expect(ConnectMacSteps.numberTypeLimit(largeMarkers: false) == .large)
        #expect(ConnectMacSteps.numberTypeLimit(largeMarkers: true) == .accessibility5)
    }
}
#endif
