import AppKit
@testable import CmuxNextHome
import Testing

@MainActor
struct HomeStarterChipsCacheTests {
    @Test func cachesRepaintMeasurementsAndChipPlacementUntilInputsChange() {
        let view = HomeStarterChips(frame: NSRect(x: 0, y: 0, width: 320, height: 80))
        let lightText = NSColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1)
        let lightFill = NSColor(srgbRed: 0.92, green: 0.92, blue: 0.95, alpha: 1)
        let darkText = NSColor(srgbRed: 0.92, green: 0.92, blue: 0.95, alpha: 1)
        let darkFill = NSColor(srgbRed: 0.18, green: 0.18, blue: 0.22, alpha: 1)

        view.setPrompts(["Summarize PR", "Run tests"])
        #expect(view.repaintApplyCount == 1)

        view.applyColors(text: lightText, fill: lightFill)
        #expect(view.repaintApplyCount == 2)

        view.applyColors(text: lightText, fill: lightFill)
        #expect(view.repaintApplyCount == 2)

        view.applyScale(1)
        #expect(view.repaintApplyCount == 2)

        view.applyColors(text: darkText, fill: darkFill)
        #expect(view.repaintApplyCount == 3)

        let measuredHeight = view.measure(width: 320, place: false)
        #expect(view.measureComputeCount == 1)
        #expect(view.layoutPlaceCount == 0)

        let placedHeight = view.measure(width: 320, place: true)
        #expect(placedHeight == measuredHeight)
        #expect(view.measureComputeCount == 1)
        #expect(view.layoutPlaceCount == 1)

        view.layout()
        #expect(view.measureComputeCount == 1)
        #expect(view.layoutPlaceCount == 1)

        view.frame = NSRect(x: 0, y: 0, width: 180, height: 80)
        view.layout()
        #expect(view.measureComputeCount == 2)
        #expect(view.layoutPlaceCount == 2)
    }
}
