import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextUpdatedCard
import CmuxNextUpdater
import Testing

/// The native Updated card measures its height directly in AppKit typography tokens, so a live
/// text-size / density change grows the card immediately without waiting on a web page report.
@MainActor
@Suite(.serialized)
struct UpdatedCardLiveScaleTests {
    @Test func aLiveTypographyChangeResizesTheNativeCard() {
        _ = NSApplication.shared
        let design = DesignSettings.shared
        let saved = design.densityTokens
        defer { design.densityTokens = saved }
        design.densityTokens = DensityPreset.compact.tokens
        let view = UpdatedCardView(frame: NSRect(x: 0, y: 0, width: 220, height: 60))
        var text = UpdatedCardText(
            UpdateHighlights(version: "1.0.0-nightly.200", build: "200", fromVersion: "1.0.0-nightly.100", fromBuild: "100",
                             notes: ReleaseNotes.debugFake(version: "1.0.0-nightly.200", changes: 2), appcast: nil),
            background: false)
        // Long enough to wrap past the composer's 48 pt box at both densities, which a short line rests in.
        text.line = "Sidebar cards wrap their words cleanly while the sidebar divider is dragged narrower and wider again"
        view.text = text
        let compactHeight = view.fittingHeight(width: 220)
        design.densityTokens = DensityPreset.spacious.tokens
        let spaciousHeight = view.fittingHeight(width: 220)
        #expect(spaciousHeight > compactHeight, "Spacious (\(spaciousHeight)) should be taller than Compact (\(compactHeight))")
    }
}
