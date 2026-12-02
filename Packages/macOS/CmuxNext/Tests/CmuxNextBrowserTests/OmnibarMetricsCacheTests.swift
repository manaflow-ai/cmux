import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import Observation
import Testing

/// `OmnibarMetrics.current` is kept (`TokenMemo`) until an input changes: a browser pane's layout read it about ten
/// times (the toolbar's button size, inset, gaps and each collapse level's width), and each read re-derived it from
/// density tokens, Interface Size and cmux.json's overrides, on every pane, every step of a live window resize. The kept
/// value must never differ from a fresh derivation, and a read answered from it must still register the Observation
/// dependency a view laid out with it relies on to lay out again when density or an override changes.
@MainActor @Suite(.serialized) struct OmnibarMetricsCacheTests {
    // Nonisolated: onChange runs outside the main actor (this target is main-actor by default).
    private nonisolated final class Flag: @unchecked Sendable { var raised = false }

    @Test func repeatedReadsWithNoChangeDeriveOnce() async {
        // A change an earlier test made settles on the main queue's next turn (`TokenMemo`); until then reads are fresh.
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        let memo = OmnibarGlassAppearance.shared.metricsMemo
        _ = OmnibarMetrics.current
        let derivations = memo.computes
        #expect(derivations > 0, "OmnibarMetrics.current is not kept: every read derives it afresh")
        for _ in 0..<50 { _ = OmnibarMetrics.current }
        #expect(memo.computes == derivations, "50 reads with unchanged inputs derived \(memo.computes - derivations) times")
    }

    /// Synchronous on purpose: the shared settings it changes are back before any other suite runs on the main actor.
    @Test func theKeptValueIsAFreshDerivationAfterEveryKindOfChange() {
        let design = DesignSettings.shared, appearance = OmnibarGlassAppearance.shared
        let density = design.densityTokens, text = design.overrides[.chromeFontSize]
        let height = appearance.height, fontSize = appearance.fontSize
        defer {
            design.densityTokens = density
            design.setOverride(.chromeFontSize, text)
            appearance.applySize(height: height, fontSize: fontSize)
        }
        design.densityTokens = .compact
        design.setOverride(.chromeFontSize, nil)
        appearance.applySize(height: nil, fontSize: nil)

        let changes: [(String, () -> Void)] = [
            ("density", { design.densityTokens = DensityPreset.comfortable.tokens }),
            ("density back", { design.densityTokens = .compact }),
            ("text size", { design.setOverride(.chromeFontSize, 18) }),
            ("text size cleared", { design.setOverride(.chromeFontSize, nil) }),
            ("bar height", { appearance.applySize(height: 44, fontSize: nil) }),
            ("bar text size", { appearance.applySize(height: 44, fontSize: 20) }),
            ("bar size cleared", { appearance.applySize(height: nil, fontSize: nil) }),
        ]
        for (name, change) in changes {
            let before = OmnibarMetrics.current  // kept from here on
            change()
            #expect(OmnibarMetrics.derived != before, "\(name) does not change the metrics, so it proves nothing")
            #expect(OmnibarMetrics.current == OmnibarMetrics.derived, "after \(name) the kept value is stale")
        }
    }

    @Test func aScopedDensityOrAppearanceIsNeverServedTheAppsValue() {
        _ = OmnibarMetrics.current  // the app's value is kept
        let app = OmnibarMetrics.derived
        DensityTokens.$scoped.withValue(DensityPreset.comfortable.tokens) {
            #expect(OmnibarMetrics.current == OmnibarMetrics.derived, "a preview's density was served the app's metrics")
            #expect(OmnibarMetrics.current != app)
        }
        let scoped = OmnibarGlassAppearance()
        scoped.applySize(height: 50, fontSize: nil)
        OmnibarGlassAppearance.$scoped.withValue(scoped) {
            #expect(OmnibarMetrics.current.barHeight == 50, "a scoped appearance was served the app's bar")
        }
        #expect(OmnibarMetrics.current == app, "after the scopes the app's metrics came back")
    }

    @Test func aKeptReadStillTracksADensityOrSizeChange() {
        let design = DesignSettings.shared, appearance = OmnibarGlassAppearance.shared
        let density = design.densityTokens, height = appearance.height, fontSize = appearance.fontSize
        defer {
            design.densityTokens = density
            appearance.applySize(height: height, fontSize: fontSize)
        }
        _ = OmnibarMetrics.current  // the next read is a hit
        let densityChanged = Flag()
        withObservationTracking { _ = OmnibarMetrics.current } onChange: { densityChanged.raised = true }
        design.densityTokens = density == .compact ? DensityPreset.comfortable.tokens : .compact
        #expect(densityChanged.raised, "a toolbar laid out with the kept metrics would not lay out again on a density change")

        _ = OmnibarMetrics.current
        let sizeChanged = Flag()
        withObservationTracking { _ = OmnibarMetrics.current } onChange: { sizeChanged.raised = true }
        appearance.applySize(height: (height ?? 30) + 6, fontSize: fontSize)
        #expect(sizeChanged.raised, "a toolbar laid out with the kept metrics would not lay out again on a browser.omnibar.height change")
    }
}
