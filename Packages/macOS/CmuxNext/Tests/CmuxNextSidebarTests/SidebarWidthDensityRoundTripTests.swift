import AppKit
import CmuxNextDesign
import CmuxNextDesignTestSupport
@testable import CmuxNextSidebar
import Testing

/// Appearance > Density Default > Comfy > Default shrank a sidebar the person had widened by hand: the
/// container followed every change of the density's `sidebarWidth` token and set the model to it,
/// so the drag was lost (https://github.com/manaflow-ai/cmux/issues/83982). A sidebar still at the
/// default follows the density; a width the person chose stays.
@MainActor @Suite(.designSettingsHeld, .serialized) struct SidebarWidthDensityRoundTripTests {
    @Test func densityRoundTripKeepsAWidenedSidebarAndMovesAnUnresizedOne() async throws {
        _ = NSApplication.shared
        let design = DesignSettings.shared
        let before = design.densityTokens
        defer { design.densityTokens = before }

        let defaultWidth = Metrics.sidebarWidth
        let widened = SidebarModel()
        let unresized = SidebarModel()
        let containers = [SidebarContainerView(model: widened), SidebarContainerView(model: unresized)]
        #expect(await eventually { containers.allSatisfy { $0.lastDefaultWidth == defaultWidth } }, "both containers saw the default")
        let dragged = min(defaultWidth + 60, widened.widthRange.upperBound)
        widened.width = dragged
        #expect(unresized.width == defaultWidth)

        // Comfy, or whichever built-in density gives the sidebar another default width.
        for preset in [DensityPreset.comfortable] + DensityPreset.allCases where Metrics.sidebarWidth == defaultWidth {
            design.densityTokens = preset.tokens
        }
        let otherWidth = Metrics.sidebarWidth
        try #require(otherWidth != defaultWidth, "a built-in density with another sidebar width")
        #expect(await eventually { unresized.width == min(max(otherWidth, unresized.widthRange.lowerBound), unresized.widthRange.upperBound) },
                "a sidebar at the default follows the density")
        #expect(widened.width == dragged, "a widened sidebar keeps its width when the density changes")

        design.densityTokens = before
        #expect(await eventually { unresized.width == defaultWidth }, "back to the first density")
        #expect(widened.width == dragged, "the density round trip keeps the person's width")
    }

    private func eventually(_ timeout: Duration = .seconds(2), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }
}
