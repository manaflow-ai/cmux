import CoreGraphics
import Testing
@testable import CmuxMobileShellUI

@Suite struct WorkspaceOwnedBarStatusBandTests {
    private let barHeight: CGFloat = 50

    @Test func cornerOwningTheWholeBandRaisesTheBarClearOfTheCorner() {
        let band = WorkspaceOwnedBarStatusBand.placement(
            topInset: 82,
            topTrailingCorner: CGSize(width: 130, height: 82),
            barHeight: barHeight
        )

        #expect(band == WorkspaceOwnedBarStatusBand(raise: 50, trailingClearance: 130))
    }

    @Test func fullWidthStatusBarKeepsTheBarBelowTheSafeArea() {
        // A notch or Dynamic Island reports no corner region.
        let band = WorkspaceOwnedBarStatusBand.placement(
            topInset: 59,
            topTrailingCorner: .zero,
            barHeight: barHeight
        )

        #expect(band == .none)
    }

    @Test func cornerShorterThanTheBandKeepsTheBarBelowTheSafeArea() {
        // Something other than the trailing corner owns part of the top edge.
        let band = WorkspaceOwnedBarStatusBand.placement(
            topInset: 82,
            topTrailingCorner: CGSize(width: 130, height: 40),
            barHeight: barHeight
        )

        #expect(band == .none)
    }

    @Test func bandShorterThanTheBarKeepsTheBarBelowTheSafeArea() {
        // Landscape on the Duo moves the indicators to the trailing edge.
        let band = WorkspaceOwnedBarStatusBand.placement(
            topInset: 24,
            topTrailingCorner: CGSize(width: 84, height: 24),
            barHeight: barHeight
        )

        #expect(band == .none)
    }

    @Test func sidebarRowBelowTheSafeAreaLowersTheBarOntoTheRow() {
        // Duo landscape: no top inset; the sidebar toggle spans y 26...70.
        let band = WorkspaceOwnedBarStatusBand.aligned(
            withSidebarRow: CGRect(x: 16, y: 26, width: 44, height: 44),
            container: WorkspaceOwnedBarContainerTop(barTop: 0, topInset: 0, topTrailingCorner: .zero),
            barHeight: 54
        )

        #expect(band == WorkspaceOwnedBarStatusBand(raise: -21, trailingClearance: 0, controlOutset: 2))
    }

    @Test func sidebarRowInsideTheStatusBandKeepsTheBarBelowIt() {
        // Duo portrait: the sidebar row sits in the 82 pt band beside the
        // corner content, so the detail bar stays below the safe area.
        let band = WorkspaceOwnedBarStatusBand.aligned(
            withSidebarRow: CGRect(x: 16, y: 26, width: 44, height: 44),
            container: WorkspaceOwnedBarContainerTop(
                barTop: 82,
                topInset: 82,
                topTrailingCorner: CGSize(width: 144, height: 82)
            ),
            barHeight: 54
        )

        #expect(band == nil)
    }

    // The system bar region below is UIKit's `.bar(onEdge: .top, extent: 44)`
    // in window coordinates, as measured on the iPhone Duo simulator (iOS 27.2).
    // The row is 54 pt: a 44 pt control, the 2 pt glass rim the system toolbar
    // draws around it, and 3 pt of padding above and below.
    private let regionRowHeight: CGFloat = 54

    @Test func barRegionCentresTheRowOnTheStatusItemsUpright() {
        // Unfolded upright: 82 pt top inset; the region spans x 16...525,
        // y 26...70, ending where the time and connection cluster begins.
        let band = WorkspaceOwnedBarStatusBand.placement(
            barRegion: CGRect(x: 16, y: 26, width: 509, height: 44),
            row: WorkspaceOwnedBarRowSpan(top: 82, minX: 0, maxX: 669),
            rowHeight: regionRowHeight,
            rowHorizontalPadding: 16,
            isRightToLeft: false
        )

        // Row centre 48 = the region's centre, so the glass spans y 24...72 like
        // the system toolbar's; the trailing control ends at x 525 because the
        // row's own 16 pt padding is counted once.
        #expect(band == WorkspaceOwnedBarStatusBand(raise: 61, trailingClearance: 128, controlOutset: 2))
    }

    @Test func barRegionLowersTheRowOutOfTheCornerSideways() {
        // Unfolded sideways: no top inset and a trailing 84 pt strip, so the
        // row's safe span already ends where the region ends.
        let band = WorkspaceOwnedBarStatusBand.placement(
            barRegion: CGRect(x: 16, y: 26, width: 851, height: 44),
            row: WorkspaceOwnedBarRowSpan(top: 0, minX: 0, maxX: 867),
            rowHeight: regionRowHeight,
            rowHorizontalPadding: 16,
            isRightToLeft: false
        )

        #expect(band == WorkspaceOwnedBarStatusBand(raise: -21, trailingClearance: 0, controlOutset: 2))
    }

    @Test func barRegionClearanceFollowsTheLayoutDirection() {
        // The status cluster stays on the physical right; in a right-to-left
        // layout that edge is the row's leading edge.
        let band = WorkspaceOwnedBarStatusBand.placement(
            barRegion: CGRect(x: 16, y: 26, width: 509, height: 44),
            row: WorkspaceOwnedBarRowSpan(top: 82, minX: 0, maxX: 669),
            rowHeight: regionRowHeight,
            rowHorizontalPadding: 16,
            isRightToLeft: true
        )

        #expect(band == WorkspaceOwnedBarStatusBand(
            raise: 61,
            trailingClearance: 0,
            leadingClearance: 128,
            controlOutset: 2
        ))
    }

    @Test func missingBarRegionFallsBackToTheCornerHeuristic() {
        // Before iOS 27.1, or built with an older SDK, there is no region.
        let band = WorkspaceOwnedBarStatusBand.placement(
            barRegion: .null,
            row: WorkspaceOwnedBarRowSpan(top: 82, minX: 0, maxX: 669),
            rowHeight: regionRowHeight,
            rowHorizontalPadding: 16,
            isRightToLeft: false
        )

        #expect(band == nil)
    }

    @Test func regionReadingAppliesOnlyToTheLayoutItWasMeasuredIn() {
        // The region is published after layout, so a rotation can briefly pair
        // the upright reading (row top 82) with the sideways container (top 0).
        // Container values as measured on the unfolded iPhone Duo simulator
        // (iOS 27.2): upright, the detail's global frame already starts below
        // the 82 pt safe area, so its barTop reads 164.
        let upright = WorkspaceOwnedBarRowSpan(top: 82, minX: 0, maxX: 669)
        let uprightContainer = WorkspaceOwnedBarContainerTop(
            barTop: 164,
            topInset: 82,
            topTrailingCorner: CGSize(width: 144, height: 82)
        )
        let sidewaysContainer = WorkspaceOwnedBarContainerTop(barTop: 0, topInset: 0, topTrailingCorner: .zero)

        #expect(upright.matches(uprightContainer))
        #expect(!upright.matches(sidewaysContainer))
    }

    @Test func unmeasuredSidebarRowLeavesTheBarInPlace() {
        let band = WorkspaceOwnedBarStatusBand.aligned(
            withSidebarRow: .zero,
            container: .zero,
            barHeight: 54
        )

        #expect(band == nil)
    }
}
