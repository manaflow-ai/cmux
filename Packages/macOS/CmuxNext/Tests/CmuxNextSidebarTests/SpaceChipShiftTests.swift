import CoreGraphics
@testable import CmuxNextSidebar
import Testing

/// The dots' chip moves with a space swipe (Lucas 2026-12-05: "consider the animation down here too"): 1:1 between
/// dots, toward the "+" as a pull past the last space fills, and a lean with the band past the first.
@Suite struct SpaceChipShiftTests {
    /// Three spaces 28 pt apart, then the "+".
    static let centers: [CGFloat] = [100, 128, 156, 184]

    @Test func betweenSpacesTheChipMovesWithThePages() {
        #expect(SpaceChipShift.shift(offset: 0.5, fill: 0, active: 0, centers: Self.centers) == 14)
        #expect(SpaceChipShift.shift(offset: -0.25, fill: 0, active: 2, centers: Self.centers) == -7)
        #expect(SpaceChipShift.shift(offset: 1, fill: 0, active: 1, centers: Self.centers) == 28)
    }

    @Test func pastTheLastSpaceTheChipGoesToThePlusAsThePullFills() {
        #expect(SpaceChipShift.shift(offset: 0.1, fill: 0.5, active: 2, centers: Self.centers) == 14)
        #expect(SpaceChipShift.shift(offset: 0.14, fill: 1.4, active: 2, centers: Self.centers) == 28)
    }

    @Test func pastTheFirstSpaceTheChipLeansWithTheBand() {
        #expect(abs(SpaceChipShift.shift(offset: -0.1, fill: 0, active: 0, centers: Self.centers) + 2.8) < 1e-9)
    }

    @Test func atRestOrWithNoSpaceTheChipStays() {
        #expect(SpaceChipShift.shift(offset: 0, fill: 0, active: 1, centers: Self.centers) == 0)
        #expect(SpaceChipShift.shift(offset: 0.5, fill: 0, active: 0, centers: [100]) == 0)
    }

    /// A harder pull (Lucas 2026-12-05: "push harder"): the fingers can still pull past the "+" threshold.
    @MainActor @Test func theFingersCanPullPastTheCreatePull() {
        #expect(SidebarSpacePaging.createPull >= 1.5)
        #expect(SpacePager.pullLimit > SidebarSpacePaging.createPull)
    }
}
