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

    /// Across sidebar widths the pull to create a space stays bounded in trackpad points and inside `pullLimit`
    /// so the fingers can overshoot the "+" threshold without running out of trackpad.
    @MainActor @Test func theFingersCanPullPastTheCreatePull() {
        for width in [160, 208, 240, 300, 360] as [CGFloat] {
            let threshold = SidebarSpacePaging.createPull(forWidth: width)
            #expect(abs(threshold * width - SidebarSpacePaging.createPullPoints) < 0.01)
            #expect(SpacePager.pullLimit > threshold)
        }
        for narrow in [-10, 0, 60] as [CGFloat] {
            let threshold = SidebarSpacePaging.createPull(forWidth: narrow)
            #expect(threshold > 0 && threshold < SpacePager.pullLimit)
        }
    }
}
