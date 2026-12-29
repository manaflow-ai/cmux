import AppKit
@testable import CmuxNextApps
import CmuxNextDesign
import Testing

@MainActor @Suite struct AppSceneReorderableNSViewCacheTests {
    @Test func cachesInsertionLineLayerUpdatesAcrossSameSlotDragsAndThemeChanges() {
        let node = AppSceneNode(type: .reorderable, props: ["onMove": .bool(true)])
        let view = AppSceneReorderableNSView(id: "list", node: node)
        view.frame = NSRect(x: 0, y: 0, width: 240, height: 180)
        var insertionUpdates = 0
        view.onUpdateInsertion = { insertionUpdates += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        view.updateInsertion(edge: 48)
        #expect(insertionUpdates == 1)

        // Repeated drag events in the same slot hit the InsertionKey cache.
        view.updateInsertion(edge: 48)
        view.updateInsertion(edge: 48)
        #expect(insertionUpdates == 1)

        // Moving to a different slot updates the insertion layer.
        view.updateInsertion(edge: 96)
        #expect(insertionUpdates == 2)

        // Light -> dark theme switch invalidates the resolved insertion ink.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.updateInsertion(edge: 96)
        #expect(insertionUpdates == 3)

        // Hiding updates once and repeats hit cache.
        view.updateInsertion(edge: nil)
        #expect(insertionUpdates == 4)
        view.updateInsertion(edge: nil)
        #expect(insertionUpdates == 4)
    }
}
