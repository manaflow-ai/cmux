import AppKit
import CmuxNextDesign
@testable import CmuxNextApps
import Testing

@MainActor
@Suite struct AppSceneButtonCacheTests {
    @Test func appSceneButtonCachesTitleSizeAndPaintInkAcrossLayoutAndRedraws() {
        _ = NSApplication.shared
        let initial = AppSceneNode(type: .button, props: ["title": .string("Run")])
        let button = AppSceneButtonNSView(id: "btn-1", node: initial)
        button.appearance = NSAppearance(named: .aqua)

        var titleMeasures = 0
        button.measureTitleSize = { label in
            titleMeasures += 1
            return label.naturalSize
        }
        var inkApplies = 0
        button.onApplyInk = { inkApplies += 1 }

        button.configure(initial)
        _ = button.contentNaturalWidth
        _ = button.contentHeight(width: 120)
        button.layoutContent(in: CGRect(x: 0, y: 0, width: 120, height: 28))
        #expect(titleMeasures == 1)

        // Repeat configure with identical title preserves cached title size.
        button.configure(initial)
        _ = button.contentNaturalWidth
        #expect(titleMeasures == 1)

        // New title invalidates cached title size.
        let renamed = AppSceneNode(type: .button, props: ["title": .string("Run Now")])
        button.configure(renamed)
        _ = button.contentNaturalWidth
        #expect(titleMeasures == 2)

        // paint() skips redundant ink writes at unchanged appearance and updates on destructive/appearance changes.
        button.paint()
        #expect(inkApplies == 1)
        button.paint()
        #expect(inkApplies == 1)

        let destructive = AppSceneNode(type: .button, props: ["title": .string("Run Now"), "destructive": .bool(true)])
        button.configure(destructive)
        button.paint()
        #expect(inkApplies == 2)

        button.appearance = NSAppearance(named: .darkAqua)
        button.paint()
        #expect(inkApplies == 3)
    }
}
