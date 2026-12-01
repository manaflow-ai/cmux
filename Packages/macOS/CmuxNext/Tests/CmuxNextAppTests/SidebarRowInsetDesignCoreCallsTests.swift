import CmuxNextCompat
import CoreGraphics
import Dispatch
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// a136 (CMUX NEXT Stable perf): the sidebar's row inset (`SidebarStyle.horizontalInset`, `sidebarRows.outerInset`)
/// puts Home's house under the red traffic light, so it derives from `TrafficLightsLine.defaultLeadingX`. Every read
/// asked the design core (Rust, over JSON) for the pane chrome and the lights' placement again, and every row frame,
/// rail and trailing column reads the inset: the fleet profile of 400 workspaces had it at 6 % of the main thread
/// while switching workspaces and 17 % while 15 workspaces ticked in two windows. The lights' place changes only with
/// the pane chrome (the density, the text size, the tunables), so a read between two changes asks the core nothing.
@MainActor @Suite(.serialized) struct SidebarRowInsetDesignCoreCallsTests {
    /// Lets the main queue run, so a token change's settling window closes (``TokenMemo``).
    private func mainTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    /// What crossed the Swift-to-Rust bridge while `body` ran.
    private func bridge(_ body: () -> Void) -> BridgeByteMeter.Reading {
        let meter = BridgeByteMeter()
        BridgeByteMeter.$current.withValueInTask(meter, operation: body)
        return meter.reading
    }

    @Test func rowInsetReadsAskTheDesignCoreNothingBetweenChanges() async {
        await mainTurn()
        let first = SidebarStyle.horizontalInset
        var reads: [CGFloat] = []
        let reading = bridge {
            for _ in 0..<200 { reads.append(SidebarStyle.horizontalInset) }
        }
        let design = reading.ops.filter { $0.key.hasPrefix("design.") }
        #expect(design.isEmpty, "200 row inset reads made \(design.values.reduce(0) { $0 + $1.calls }) design core calls:\n\(reading.summary)")
        #expect(reads.allSatisfy { $0 == first })
    }

    /// The kept place follows the density: after a change the lights' place and the row inset are the new density's.
    @Test(arguments: DensityPreset.allCases)
    func theKeptPlaceFollowsTheDensity(preset: DensityPreset) async {
        let design = DesignSettings.shared
        let saved = design.densityTokens
        defer { design.densityTokens = saved }
        _ = TrafficLightsLine.defaultLeadingX()
        design.densityTokens = preset.tokens
        #expect(TrafficLightsLine.defaultLeadingX() == TrafficLightsLine.uncachedDefaultLeadingX(scale: 2), "\(preset), before the main queue turns")
        await mainTurn()
        let kept = TrafficLightsLine.defaultLeadingX()
        #expect(kept == TrafficLightsLine.uncachedDefaultLeadingX(scale: 2), "\(preset), kept")
        #expect(TrafficLightsLine.defaultLeadingX() == kept)
    }
}
