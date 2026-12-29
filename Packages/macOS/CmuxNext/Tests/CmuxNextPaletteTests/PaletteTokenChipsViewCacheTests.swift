import AppKit
@testable import CmuxNextPalette
import Testing

@MainActor @Suite struct PaletteTokenChipsViewCacheTests {
    @Test func cachesLayoutAcrossRepeatedPassesAndInvalidatesOnResizeOrTokenChange() {
        _ = NSApplication.shared
        let view = PaletteTokenChipsView(frame: NSRect(x: 0, y: 0, width: 240, height: 28))
        var layouts = 0
        view.onApplyLayout = { layouts += 1 }

        view.update(chips: [(title: "Alice", symbol: "person"), (title: "Bob", symbol: "person")])
        view.layout()
        #expect(layouts == 1)

        // Repeated layout with identical bounds and chips hits cache.
        view.layout()
        #expect(layouts == 1)

        // Identical chip titles do not rebuild or invalidate layout cache.
        view.update(chips: [(title: "Alice", symbol: "person"), (title: "Bob", symbol: "person")])
        view.layout()
        #expect(layouts == 1)

        // Resizing bounds invalidates layout cache once.
        view.frame = NSRect(x: 0, y: 0, width: 180, height: 28)
        view.layout()
        #expect(layouts == 2)
        view.layout()
        #expect(layouts == 2)

        // Changing tokens invalidates layout cache once.
        view.update(chips: [(title: "Alice", symbol: "person")])
        view.layout()
        #expect(layouts == 3)
        view.layout()
        #expect(layouts == 3)
    }
}
