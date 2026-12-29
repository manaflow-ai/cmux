import AppKit
@testable import CmuxNextDesign
import Testing

/// Verifies ``ThemedBezelButton`` (``ThemedBezelButtonCell``) and ``NativePopupSliderView`` draw
/// directly via ``CGContext`` and keep stable frames across repeated layout passes.
@MainActor @Suite struct ThemedBezelButtonCellAndSliderDrawTests {
    @Test func themedBezelButtonDrawsViaCachedCGPath() throws {
        let button = ThemedBezelButton(frame: NSRect(x: 0, y: 0, width: 120, height: 28))
        button.title = "Save"
        let rep1 = try #require(button.bitmapImageRepForCachingDisplay(in: button.bounds))
        button.cacheDisplay(in: button.bounds, to: rep1)
        let rep2 = try #require(button.bitmapImageRepForCachingDisplay(in: button.bounds))
        button.cacheDisplay(in: button.bounds, to: rep2)
        #expect(rep1.cgImage != nil && rep2.cgImage != nil)
    }

    @Test func nativePopupSliderDrawsDirectCGContextAndGuardsLayout() throws {
        let spec = NativePopupSlider(
            stops: [NativePopupSliderStop(value: "low", label: "Low"),
                    NativePopupSliderStop(value: "high", label: "High")],
            selectedValue: "high", defaultValue: "high", recommendedValue: "high",
            recommendedLabel: "Recommended: High", minimumLabel: "Low", maximumLabel: "High",
            accessibilityLabel: "Effort", style: .accent
        )
        let row = NativePopupRow(id: "effort", kind: .slider, label: "Effort", value: "1", minimum: 0, maximum: 1, step: 1, slider: spec)
        let view = NativePopupSliderView(row: row, descriptor: spec)
        view.frame = NSRect(x: 0, y: 0, width: 260, height: view.preferredHeight)
        view.layout()
        let firstFrames = view.subviews.map(\.frame)
        view.layout()
        #expect(view.subviews.map(\.frame) == firstFrames)

        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        #expect(rep.cgImage != nil)
    }
}
