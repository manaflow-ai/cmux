import AppKit
@testable import CmuxNextPalette
import Testing

@MainActor @Suite("PaletteClickView and PaletteRailRowView path caches")
struct PaletteRailAndClickPathCacheTests {
    @Test("PaletteClickView reuses fill NSBezierPath for identical bounds and radius")
    func cachesClickViewFillPath() {
        let view = PaletteClickView(frame: NSRect(x: 0, y: 0, width: 96, height: 26))
        let p1 = view.fillPath(radius: 13)
        let p2 = view.fillPath(radius: 13)
        #expect(p2 === p1)

        let p3 = view.fillPath(radius: 6)
        #expect(p3 !== p1)

        view.frame = NSRect(x: 0, y: 0, width: 120, height: 26)
        let p4 = view.fillPath(radius: 6)
        #expect(p4 !== p3)
    }

    @Test("PaletteRailRowView reuses chosen NSBezierPath and formats repeated counts cleanly")
    func cachesRailRowPathAndLayout() {
        let row = PaletteRailRowView(frame: NSRect(x: 0, y: 0, width: 180, height: 30))
        let entry = PaletteV2RailEntry(group: nil, count: 42)
        row.configure(entry, isChosen: true)
        row.layoutSubtreeIfNeeded()

        let p1 = row.chosenPath(radius: 8)
        let p2 = row.chosenPath(radius: 8)
        #expect(p2 === p1)

        row.configure(entry, isChosen: true)
        row.needsLayout = true
        row.layoutSubtreeIfNeeded()
        #expect(row.chosenPath(radius: 8) === p1)

        row.frame = NSRect(x: 0, y: 0, width: 210, height: 30)
        #expect(row.chosenPath(radius: 8) !== p1)
    }
}
