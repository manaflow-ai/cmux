import AppKit
@testable import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextSidebar
import Observation
import Testing

/// The row tokens every sidebar row reads are derived once per look change and shared (`SidebarStyleMemos`): the
/// columns (six reads per workspace row layout, each deriving about ten tokens) and the row symbols' side (a pin drawn
/// and measured per read, per hover button). The kept value is never one a fresh derivation would not give, and a
/// read answered from it still registers the dependency a layout relies on to run again.
@MainActor @Suite(.serialized) struct SidebarStyleMemoTests {
    // Nonisolated: onChange runs outside the main actor (this target is main-actor by default).
    private nonisolated final class Flag: @unchecked Sendable { var raised = false }

    /// A change an earlier test made settles on the main queue's next turn (`TokenMemo`); until then reads are fresh.
    private func settled() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    private func fresh(_ width: CGFloat, _ depth: Int) -> SidebarColumns {
        var columns = SidebarStyle.derivedColumns
        (columns.rowWidth, columns.depth) = (width, depth)
        return columns
    }

    @Test func aRowLayoutsWorthOfReadsDerivesTheColumnsOnce() async {
        await settled()
        let memo = SidebarStyleMemos.columns
        _ = SidebarStyle.columns(rowWidth: 240)
        #expect(memo.computes >= 1, "the columns are not read through their memo: every read derives them")
        let before = memo.computes
        for row in 0..<200 { _ = SidebarStyle.columns(rowWidth: 240, depth: row % 3) }
        #expect(memo.computes == before, "200 reads with nothing changed derived the columns \(memo.computes - before) times")
    }

    @Test func aHoverButtonsReadsDeriveTheRowSymbolSideOnce() async {
        await settled()
        let memo = SidebarStyleMemos.rowSymbolSide
        _ = SidebarStyle.rowSymbolSide
        #expect(memo.computes >= 1, "the row symbol side is not read through its memo: every read draws and measures the pin")
        let before = memo.computes
        for _ in 0..<200 { _ = SidebarStyle.rowSymbolSide }
        #expect(memo.computes == before, "200 reads with nothing changed drew and measured the pin \(memo.computes - before) times")
    }

    @Test func theKeptTokensAreAFreshDerivationAfterEveryKindOfChange() {
        let settings = DesignSettings.shared
        let density = settings.densityTokens, sections = settings.sidebarSections
        let inset = settings.overrides[.sidebarRowInset], padding = settings.overrides[.sidebarRowPadding]
        defer {
            settings.densityTokens = density
            settings.sidebarSections = sections
            settings.setOverride(.sidebarRowInset, inset)
            settings.setOverride(.sidebarRowPadding, padding)
        }
        let changes: [(String, () -> Void)] = [
            ("app density", { settings.densityTokens = DensityPreset.comfortable.tokens }),
            ("app density back", { settings.densityTokens = .compact }),
            ("sidebar density", { settings.sidebarSections.density = .comfortable }),
            ("sidebar density expanded", { settings.sidebarSections.density = .expanded }),
            ("text size", { settings.sidebarSections.textSize = .larger }),
            ("text size back", { settings.sidebarSections.textSize = .standard }),
            ("a look's row inset", { settings.setOverride(.sidebarRowInset, 11) }),
            ("a look's row padding", { settings.setOverride(.sidebarRowPadding, 13) }),
            ("the look's metrics cleared", { settings.setOverride(.sidebarRowInset, nil); settings.setOverride(.sidebarRowPadding, nil) }),
            ("sidebar density back", { settings.sidebarSections.density = .compact }),
        ]
        for (name, change) in changes {
            change()
            for _ in 0..<2 { // the second read is answered from the memo
                #expect(SidebarStyle.columns(rowWidth: 240, depth: 1) == fresh(240, 1), "after \(name) the columns are stale")
                #expect(SidebarStyle.rowSymbolSide == SidebarStyle.derivedRowSymbolSide, "after \(name) the row symbol side is stale")
            }
        }
        // A scoped density (a preview drawing at another density) is an input too.
        DensityTokens.$scoped.withValue(DensityPreset.comfortable.tokens) {
            #expect(SidebarStyle.columns(rowWidth: 240) == fresh(240, 0), "a preview's density was served the app's columns")
            #expect(SidebarStyle.rowSymbolSide == SidebarStyle.derivedRowSymbolSide)
        }
        #expect(SidebarStyle.columns(rowWidth: 240) == fresh(240, 0), "after the preview the app's columns came back")
    }

    /// The width, depth and offset are the caller's: two rows of different widths never share them.
    @Test func eachReadKeepsItsOwnWidthDepthAndOffset() {
        let narrow = SidebarStyle.columns(rowWidth: 180, depth: 2, leadingOffset: 4)
        let wide = SidebarStyle.columns(rowWidth: 320)
        #expect((narrow.rowWidth, narrow.depth, narrow.leadingOffset) == (180, 2, 4))
        #expect((wide.rowWidth, wide.depth, wide.leadingOffset) == (320, 0, 0))
    }

    @Test func aReadFromTheMemoStillTracksADensityChange() {
        let settings = DesignSettings.shared
        let sections = settings.sidebarSections
        defer { settings.sidebarSections = sections }
        _ = SidebarStyle.columns(rowWidth: 240) // the next read is a hit
        let changed = Flag()
        withObservationTracking { _ = SidebarStyle.columns(rowWidth: 240) } onChange: { changed.raised = true }
        settings.sidebarSections.density = sections.density == .compact ? .comfortable : .compact
        #expect(changed.raised, "a row laid out with the kept columns would not lay out again on a density change")
    }
}
