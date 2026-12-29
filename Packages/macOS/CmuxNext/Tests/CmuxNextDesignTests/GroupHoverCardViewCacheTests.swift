import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
struct GroupHoverCardViewCacheTests {
    @Test func skipsRedundantConfigureAndTitleColorWritesUntilSummaryOrThemeChanges() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(host)

        let view = GroupHoverCardView()
        host.addSubview(view)

        let summaryA = GroupHoverCardSummary(
            title: "Build Group",
            blocks: [GroupHoverCardSummary.Block(section: .status, lines: ["Running"], tone: .working)]
        )
        let summaryB = GroupHoverCardSummary(
            title: "Release Group",
            blocks: [GroupHoverCardSummary.Block(section: .status, lines: ["Waiting"], tone: .attention)]
        )

        view.configure(summaryA)
        #expect(view.configureApplyCount == 1)
        #expect(view.titleColorApplyCount == 1)

        view.configure(summaryA)
        #expect(view.configureApplyCount == 1)
        #expect(view.titleColorApplyCount == 1)

        view.applyColors()
        #expect(view.titleColorApplyCount == 1)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.applyColors()
        #expect(view.titleColorApplyCount == 2)

        view.configure(summaryB)
        #expect(view.configureApplyCount == 2)
        #expect(view.titleColorApplyCount == 2)
    }
}
