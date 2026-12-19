import CmuxNextDesign
import CmuxNextTestSupport
import CoreGraphics
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// The chat page reports its tools' width while it is in the tab row and 0 when the row ends;
/// ``AgentPaneTabRow`` keeps the last positive width as the tools' need, which decides whether a
/// narrow pane offers the row at all (`PaneTabRowSharing.fitsTabRow`).
@MainActor
struct AgentPaneTabRowNeedTests {
    @Test func theLastPositiveWidthIsTheNeed() {
        let row = AgentPaneTabRow()
        #expect(row.neededWidth == 0)
        row.report(width: 180)
        #expect(row.neededWidth == 180)
        row.report(width: 0)
        #expect(row.toolsWidth == 0)
        #expect(row.neededWidth == 180)
        row.report(width: 210)
        #expect(row.neededWidth == 210)
    }

    /// The rolling summary takes only the row's leftover room: it is in the width the tabs give up, never in the
    /// need, so a pane split narrower than the width it was measured at still offers the row and the tools stay in it
    /// (Leo 2026-11-22: "the icons on the top right have gotten displaced due to putting things on a line").
    @Test func theNeedLeavesOutTheSummary() {
        let row = AgentPaneTabRow()
        row.report(width: 420, need: 140)
        #expect(row.toolsWidth == 420)
        #expect(row.neededWidth == 140)
        #expect(row.sharedNeed(zoom: 2) == 280)
        // An older page sends no need: its width is the need, as before; a need over the width is no more than it.
        row.report(width: 180)
        #expect(row.neededWidth == 180)
        row.report(width: 160, need: 900)
        #expect(row.neededWidth == 160)
    }

    @Test func aReloadedPageKeepsTheNeed() {
        let row = AgentPaneTabRow()
        row.report(width: 180)
        row.pageLoaded()
        #expect(row.toolsWidth == 0)
        #expect(row.neededWidth == 180)
    }
}

/// A page that loaded again keeps its tools' place in the row until it reports (Leo 2026-11-07, Trace-ID
/// ask-11b77f340e); a 0 it reports is its tools leaving the row.
@MainActor
struct AgentPaneTabRowReloadTests {
    @Test func aReloadedPageKeepsItsPlaceUntilItReports() {
        let row = AgentPaneTabRow()
        row.report(width: 180)
        row.pageLoaded()
        #expect(row.sharedWidth(zoom: 1) == 180)
        row.report(width: 0)
        #expect(row.sharedWidth(zoom: 1) == nil)
        #expect(row.sharedNeed(zoom: 1) == 180)
    }

    /// After a relaunch the chat is under the strip from its first layout: a row that waited for the page's first
    /// report laid it below the strip and then under it, a 34 px drop of the composer after every launch.
    @Test func aRelaunchedRowStartsWhereTheLastLaunchLeftIt() throws {
        let suite = "AgentPaneTabRowKept-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(AgentPaneTabRow(defaults: defaults).sharedWidth(zoom: 1) == nil)
        AgentPaneTabRow(defaults: defaults).report(width: 180)
        let relaunched = AgentPaneTabRow(defaults: defaults)
        #expect(relaunched.sharedWidth(zoom: 1) == 180)
        #expect(relaunched.sharedNeed(zoom: 1) == 180)
        relaunched.report(width: 0)
        #expect(relaunched.sharedWidth(zoom: 1) == nil)
    }

    /// A first launch (nothing kept) starts under the strip too, from the shipped width, until the page reports.
    @Test func aFirstLaunchRowStartsFromTheShippedWidth() throws {
        let suite = "AgentPaneTabRowFirst-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = AgentPaneTabRow(defaults: defaults, firstLaunchWidth: 128)
        #expect(first.sharedWidth(zoom: 1) == 128)
        #expect(first.sharedNeed(zoom: 1) == 128)
        first.report(width: 150)
        #expect(first.sharedWidth(zoom: 1) == 150)
        // The report is kept: the next launch starts from it, not from the shipped width.
        #expect(AgentPaneTabRow(defaults: defaults, firstLaunchWidth: 128).sharedWidth(zoom: 1) == 150)
    }

    @Test func toolsThatLeaveGiveTheRowBack() {
        let row = AgentPaneTabRow()
        row.report(width: 180)
        row.report(width: 0)
        #expect(row.sharedWidth(zoom: 1) == nil)
    }
}
