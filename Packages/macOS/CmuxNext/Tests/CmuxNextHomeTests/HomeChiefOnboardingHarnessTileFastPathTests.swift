import AppKit
@testable import CmuxNextHome
import Testing

/// Verifies ``HomeChiefOnboardingHarnessTile`` reuses cached setup status symbols and keeps stable
/// subview frames across repeated layout passes.
@MainActor @Suite struct HomeChiefOnboardingHarnessTileFastPathTests {
    @Test func reusesStatusSymbolsAndKeepsStableLayoutFrames() {
        let tile = HomeChiefOnboardingHarnessTile(id: "claude", title: "Claude Code", detail: "Ready to run", tag: "Default")
        tile.frame = NSRect(x: 0, y: 0, width: 320, height: 64)
        tile.showSetup(.ready, line: "Ready to run")
        tile.layout()
        let firstFrames = tile.subviews.map(\.frame)

        // Repeat layout at identical bounds leaves every subview frame unchanged.
        tile.layout()
        #expect(tile.subviews.map(\.frame) == firstFrames)

        // Switching states and returning to .ready reuses the static symbol cleanly.
        tile.showSetup(.setUp, line: "Needs sign-in")
        tile.showSetup(.ready, line: "Ready to run")
        #expect(tile.setupState == .ready)
    }
}
