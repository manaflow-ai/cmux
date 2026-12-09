import AppKit
@testable import CmuxNextDesign
import Testing

/// The palette's list runs up under its field and fades there by Raycast's measured curve
/// (`ScrollEdgeFadeView.topCurve`) instead of the shared eased band (Lucas 2026-12-08).
@MainActor @Suite struct ScrollEdgeFadeTopCurveTests {
    static let curve = [CGPoint(x: 0, y: 0), CGPoint(x: 40, y: 0.1), CGPoint(x: 100, y: 1)]

    @Test func aCurveSetsTheTopStopsInPoints() {
        let height: CGFloat = 400
        let fractions = ScrollEdgeFadeView.fadeFractions(height: height, topLength: Self.curve.last?.x)
        let stops = ScrollEdgeFadeView.locations(height: height, fractions: fractions, topClip: 0, topCurve: Self.curve)
        #expect(stops.prefix(3).map { $0 * height } == [0, 40, 100])
        #expect(stops.count == 3 + ScrollEdgeFadeView.bandSamples + 1)
        #expect(fractions.bottom == ScrollEdgeFadeView.fadeFractions(height: height).bottom)
    }

    @Test func aCurveClampsItsStopsAndCollapsesWhenHeld() {
        let fractions = ScrollEdgeFadeView.Fractions(top: 0.25, bottom: 0.125)
        let curve = [CGPoint(x: -8, y: 0), CGPoint(x: 32, y: 0.1), CGPoint(x: 100, y: 1)]
        let stops = ScrollEdgeFadeView.locations(height: 256, fractions: fractions, topClip: 0, topCurve: curve)
        let heldStops = ScrollEdgeFadeView.locations(
            height: 256, fractions: fractions, topClip: 0, holdsTop: true, topCurve: curve
        )

        #expect(stops.prefix(curve.count) == [0, 0.125, 0.25])
        #expect(heldStops.prefix(curve.count) == [0, 0, 0])
        #expect(heldStops.dropFirst(curve.count) == stops.dropFirst(curve.count))
    }

    @Test func theCurveShowsOnlyWithContentAbove() {
        #expect(ScrollEdgeFadeView.alphas(for: .top, topCurve: Self.curve).prefix(3) == [0, 0.1, 1])
        #expect(ScrollEdgeFadeView.alphas(for: [], topCurve: Self.curve).prefix(3) == [1, 1, 1])
    }

    @Test func noCurveKeepsTheEasedBand() {
        #expect(ScrollEdgeFadeView.alphas(for: .top, topCurve: nil) == ScrollEdgeFadeView.alphas(for: .top))
    }
}
