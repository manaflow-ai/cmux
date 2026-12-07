import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import Observation
import CmuxNextDesignTestSupport
import Testing

/// `OmnibarMetrics.current` is kept (`TokenMemo`) until an input changes: a browser pane's layout read it about ten
/// times (the toolbar's button size, inset, gaps and each collapse level's width), and each read re-derived it from
/// density tokens, Interface Size and cmux.json's overrides, on every pane, every step of a live window resize. Each input
/// must drop the kept value: a read answered from it registers only the memo's own Observation access, so a view laid out
/// with it lays out again only when the memo drops. A drop's recompute after it settles is `TokenMemoTests`' part.
@MainActor @Suite(.designSettingsHeld, .serialized) struct OmnibarMetricsCacheTests {
    // Nonisolated: onChange runs outside the main actor (this target is main-actor by default).
    private nonisolated final class Flag: @unchecked Sendable { var raised = false }

    private static var memo: TokenMemo<OmnibarMetrics> { OmnibarGlassAppearance.shared.metricsMemo }

    /// Waits until a read of `current` is answered from the memo, at most 5 main-queue turns: a change (this suite's last
    /// test, or another suite's on the shared settings) settles on the main queue's next turn (`TokenMemo`), and until
    /// then every read derives afresh. True when the memo holds the value; the caller then stays synchronous, so nothing
    /// else runs between this check and its own reads.
    private func untilKept() async -> Bool {
        for _ in 0..<5 {
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            _ = OmnibarMetrics.current
            let derivations = Self.memo.computes
            for _ in 0..<50 { _ = OmnibarMetrics.current }
            if derivations > 0, Self.memo.computes == derivations { return true }
        }
        return false
    }

    @Test func repeatedReadsWithNoChangeDeriveOnce() async {
        #expect(await untilKept(), "OmnibarMetrics.current is not kept: 50 reads with unchanged inputs derived it again")
    }

    /// Each input `OmnibarMetrics.derived` reads that a person changes, and how to change and restore it.
    nonisolated enum Input: String, CaseIterable, Sendable {
        case density, chromeTextSize, barHeight, barFontSize

        /// Changes the input and returns its restore.
        @MainActor func change() -> () -> Void {
            let design = DesignSettings.shared, appearance = OmnibarGlassAppearance.shared
            let height = appearance.height, fontSize = appearance.fontSize
            switch self {
            case .density:
                // A preset whose omnibar is not the current one (two presets can share one: Default's is Compact's).
                let old = design.densityTokens, now = OmnibarMetrics.derived
                design.densityTokens = DensityPreset.allCases.map(\.tokens).first { tokens in
                    DensityTokens.$scoped.withValue(tokens) { OmnibarMetrics.derived } != now
                } ?? DensityPreset.comfortable.tokens
                return { design.densityTokens = old }
            case .chromeTextSize:
                let old = design.overrides[.chromeFontSize]
                design.setOverride(.chromeFontSize, (old ?? Metrics.tokens.bodySize) + 4)
                return { design.setOverride(.chromeFontSize, old) }
            case .barHeight:
                appearance.applySize(height: (height ?? 30) + 8, fontSize: fontSize)
                return { appearance.applySize(height: height, fontSize: fontSize) }
            case .barFontSize:
                appearance.applySize(height: height, fontSize: (fontSize ?? 14) + 4)
                return { appearance.applySize(height: height, fontSize: fontSize) }
            }
        }
    }

    /// A read answered from the memo, tracked as a layout tracks it, is dropped by each input's change. Synchronous after
    /// the wait: the shared settings it changes are back before any other job runs.
    @Test(arguments: Input.allCases)
    func aKeptReadIsDroppedByEachInput(_ input: Input) async throws {
        try #require(await untilKept(), "the memo never held the metrics, so a read is not answered from it")
        let before = OmnibarMetrics.current
        let dropped = Flag()
        withObservationTracking { _ = OmnibarMetrics.current } onChange: { dropped.raised = true }
        let restore = input.change()
        defer { restore() }
        #expect(OmnibarMetrics.derived != before, "changing \(input) does not change the metrics, so it proves nothing")
        #expect(dropped.raised, "a toolbar laid out with the kept metrics would not lay out again when \(input) changes")
    }

    /// A preview's density and a test's appearance are read fresh, never served the app's kept metrics.
    @Test func aScopedDensityOrAppearanceIsNeverServedTheAppsValue() async throws {
        try #require(await untilKept(), "the memo never held the metrics")
        let app = OmnibarMetrics.current
        // Another suite may hold the shared density at any preset across its own awaits, and two presets can share an
        // omnibar (Default's is Compact's): scope to a preset whose metrics are not the app's now.
        let other = try #require(DensityPreset.allCases.map(\.tokens).first { tokens in
            DensityTokens.$scoped.withValue(tokens) { OmnibarMetrics.derived } != app
        })
        DensityTokens.$scoped.withValue(other) {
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
}
