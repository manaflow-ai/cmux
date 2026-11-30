import CmuxMobileTransport
import XCTest

final class StreamCostPolicyTests: XCTestCase {
    func testWiFiIsFullQuality() {
        XCTAssertEqual(StreamCostPolicy.caps(for: .free, fullQualityOnCellular: false), StreamCaps(maxFps: 60, maxWidth: nil))
    }

    func testCellularIsCappedByDefault() {
        let cost = NetworkCost(isExpensive: true, isConstrained: false)
        XCTAssertEqual(StreamCostPolicy.caps(for: cost, fullQualityOnCellular: false), StreamCaps(maxFps: 15, maxWidth: 1280))
    }

    func testCellularFullQualityWhenTurnedOn() {
        let cost = NetworkCost(isExpensive: true, isConstrained: false)
        XCTAssertEqual(StreamCostPolicy.caps(for: cost, fullQualityOnCellular: true), StreamCostPolicy.full)
    }

    func testLowDataModeAlwaysSmallest() {
        for expensive in [false, true] {
            for fullQuality in [false, true] {
                let cost = NetworkCost(isExpensive: expensive, isConstrained: true)
                XCTAssertEqual(StreamCostPolicy.caps(for: cost, fullQualityOnCellular: fullQuality), StreamCaps(maxFps: 5, maxWidth: 960))
            }
        }
    }
}
