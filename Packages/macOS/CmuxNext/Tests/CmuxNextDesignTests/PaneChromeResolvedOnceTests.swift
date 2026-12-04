import CoreGraphics
@testable import CmuxNextDesign
import CmuxNextCompat
import Testing

/// A window resize step lays out every pane's strip, omnibar and top row, and each reads the pane chrome's resolved
/// scalars (strip height, tab gap, pill top) several times. Those came from cmux-design-core on every read: a JSON
/// encode, the Rust op and a JSON decode for inputs that never change in a drag (try5 window drags on the other Mac,
/// 2026-12-02: `PaneChromeMetrics.resolved` was 853 of 9889 main-thread samples under the window's set_frame, 8.6%).
/// The op is pure on its request, so the reply is kept per request: one bridge call per distinct (metrics, scale), and
/// a new call when any input changes (another density's metrics, another display's scale).
@Suite struct PaneChromeResolvedOnceTests {
    /// Metrics no other test reads, so the first read here is the first anywhere in the process (a second pass of these
    /// tests in one process, `--repetitions`, finds them kept and sees no call).
    private static func unique(_ padding: CGFloat) -> PaneChromeMetrics {
        PaneChromeMetrics(stripHeight: 37.25, tabHeight: 26.5, panePadding: padding, outlinedContent: false)
    }

    private static func calls(_ meter: BridgeByteMeter) -> Int { meter.reading.ops["design.tokens.chrome_pane"]?.calls ?? 0 }

    @Test func repeatedReadsOfOnePanesChromeCrossTheBridgeOnce() async {
        let meter = BridgeByteMeter()
        let metrics = Self.unique(3.173)
        var sum: CGFloat = 0
        await BridgeByteMeter.$current.withValue(meter) {
            for _ in 0..<40 {
                sum += metrics.resolvedStripHeight(scale: 2) + metrics.tabGap(scale: 2) + metrics.pillTop(scale: 2) + metrics.pillLeading(scale: 2)
            }
        }
        #expect(sum > 0, "SETUP: the op answered")
        #expect(Self.calls(meter) == 1, "160 reads of one pane chrome at one scale crossed the bridge \(Self.calls(meter)) times")
    }

    @Test func anotherScaleOrAnotherDensityAsksTheCoreAgainAndGetsItsOwnAnswer() async {
        let meter = BridgeByteMeter()
        let metrics = Self.unique(3.287)
        let denser = Self.unique(1.031)
        await BridgeByteMeter.$current.withValue(meter) {
            let at2 = metrics.pillTop(scale: 2)
            _ = metrics.pillTop(scale: 2)
            #expect(Self.calls(meter) == 1, "two reads at one scale asked the core \(Self.calls(meter)) times")
            // The window moves to a 1x display: a new request, asked once, and its own answer.
            let at1 = metrics.pillTop(scale: 1)
            _ = metrics.pillTop(scale: 1)
            #expect(Self.calls(meter) == 2, "a scale change asked the core \(Self.calls(meter) - 1) more times")
            #expect(at1 != at2, "SETUP: these metrics' pill top differs between 1x and 2x (\(at1), \(at2))")
            // Another density (other metrics): a new request too, and not the old metrics' answer.
            let other = denser.pillTop(scale: 2)
            _ = denser.pillTop(scale: 2)
            #expect(Self.calls(meter) == 3, "a metrics change asked the core \(Self.calls(meter) - 2) more times")
            #expect(other != at2, "the denser metrics got the other metrics' pill top (\(other))")
            // Back to the first metrics and scale: the kept answer, no new call.
            #expect(metrics.pillTop(scale: 2) == at2)
            #expect(Self.calls(meter) == 3)
        }
    }
}
