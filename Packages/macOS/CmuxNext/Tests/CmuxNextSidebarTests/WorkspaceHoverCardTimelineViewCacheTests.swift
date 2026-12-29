import AppKit
import CmuxNextDesign
import CmuxNextIcons
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct WorkspaceHoverCardTimelineViewCacheTests {
    @Test func cachesIconsRowLayoutAndResolvedThemeColors() {
        let view = WorkspaceHoverCardTimelineView()
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        var iconLookups: [IconName] = []
        var layoutPasses = 0
        var colorApplies = 0
        view.resolveIcon = { name, _ in
            iconLookups.append(name)
            return NSImage(size: NSSize(width: 12, height: 12))
        }
        view.onLayoutRows = { layoutPasses += 1 }
        view.onApplyColors = { colorApplies += 1 }

        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let entries = [
            SidebarTimelineEntry(kind: .prompt, date: now.addingTimeInterval(-30), text: "Fix build"),
            SidebarTimelineEntry(kind: .waiting, date: now.addingTimeInterval(-60), text: "Approve command"),
            SidebarTimelineEntry(kind: .prompt, date: now.addingTimeInterval(-120), text: "Run tests"),
        ]

        view.configure(entries, width: 280, maxHeight: 180, textLines: 2, now: now)
        #expect(layoutPasses == 1)
        #expect(colorApplies == 1)
        // Two .prompt rows share one cached icon lookup.
        #expect(iconLookups.count == 2)

        // Repeat configure with identical entries/width/lines skips row layout and recolor.
        view.configure(entries, width: 280, maxHeight: 180, textLines: 2, now: now.addingTimeInterval(5))
        #expect(layoutPasses == 1)
        #expect(colorApplies == 1)
        #expect(iconLookups.count == 2)

        // Width change re-lays out rows but reuses cached icons without recoloring.
        view.configure(entries, width: 320, maxHeight: 180, textLines: 2, now: now.addingTimeInterval(10))
        #expect(layoutPasses == 2)
        #expect(colorApplies == 1)
        #expect(iconLookups.count == 2)

        // Theme switch invalidates ColorsKey once.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == 2)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == 2)
    }
}
