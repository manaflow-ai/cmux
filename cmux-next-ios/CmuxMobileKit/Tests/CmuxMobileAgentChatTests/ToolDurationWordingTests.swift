import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// A tool's or turn's duration: never "60.0s", which reads as a minute shown in seconds.
@Suite struct ToolDurationWordingTests {
    private let wording = ToolWording()

    @Test func roundsBeforePickingTheUnit() {
        #expect(wording.duration(59.94) == "59.9s")
        #expect(wording.duration(59.96) == "1m 0s")
        #expect(wording.duration(59.99) == "1m 0s")
        #expect(wording.duration(60) == "1m 0s")
    }

    @Test func otherRangesAreUnchanged() {
        #expect(wording.duration(0.25) == "250ms")
        #expect(wording.duration(1) == "1.0s")
        #expect(wording.duration(41) == "41.0s")
        #expect(wording.duration(125) == "2m 5s")
    }
}
