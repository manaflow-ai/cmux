import AppKit
import CmuxNextDesign
@testable import CmuxNextApps
import Testing

@MainActor
@Suite struct AppSceneMenuCacheTests {
    @Test func appSceneMenuCachesContextMenuTitleSizeAndPaintInkAcrossRepeatPasses() {
        _ = NSApplication.shared
        let items: [AppJSON] = [
            ["title": .string("Refresh")],
            ["divider": .bool(true)],
            ["title": .string("Delete"), "destructive": .bool(true)],
        ]
        let initial = AppSceneNode(type: .menu, props: [
            "title": .string("Actions"),
            "menu": .array(items),
        ])
        let view = AppSceneMenuNSView(id: "menu-1", node: initial)
        view.appearance = NSAppearance(named: .aqua)

        var menuBuilds = 0
        view.buildMenu = { jsonItems, pick in
            menuBuilds += 1
            return AppSceneContextMenu(items: jsonItems, pick: pick)
        }
        var titleMeasures = 0
        view.measureTitleSize = { label in
            titleMeasures += 1
            return label.naturalSize
        }
        var inkApplies = 0
        view.onApplyInk = { inkApplies += 1 }

        view.configure(initial)
        #expect(menuBuilds == 1)

        // Repeat configure with identical menu items (even when title/disabled change) skips NSMenu rebuild.
        let titleChanged = AppSceneNode(type: .menu, props: [
            "title": .string("More Actions"),
            "disabled": .bool(true),
            "menu": .array(items),
        ])
        view.configure(titleChanged)
        #expect(menuBuilds == 1)

        // Changing menu items rebuilds NSMenu.
        let updatedItems: [AppJSON] = [
            ["title": .string("Refresh")],
            ["title": .string("Archive")],
        ]
        let menuChanged = AppSceneNode(type: .menu, props: [
            "title": .string("More Actions"),
            "menu": .array(updatedItems),
        ])
        view.configure(menuChanged)
        #expect(menuBuilds == 2)

        // contentNaturalWidth, contentHeight, and layoutContent share one cached title measurement.
        _ = view.contentNaturalWidth
        _ = view.contentHeight(width: 160)
        view.layoutContent(in: CGRect(x: 0, y: 0, width: 160, height: 28))
        #expect(titleMeasures == 1)

        // Title change invalidates cached title measurement.
        let renamed = AppSceneNode(type: .menu, props: [
            "title": .string("Options"),
            "menu": .array(updatedItems),
        ])
        view.configure(renamed)
        _ = view.contentNaturalWidth
        #expect(titleMeasures == 2)
        #expect(menuBuilds == 2)

        // paint() skips redundant ink writes at unchanged appearance and updates on appearance flip.
        view.performWithTheme { view.paint() }
        #expect(inkApplies == 1)
        view.performWithTheme { view.paint() }
        #expect(inkApplies == 1)

        view.appearance = NSAppearance(named: .darkAqua)
        view.performWithTheme { view.paint() }
        #expect(inkApplies == 2)
    }
}
