import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite
struct NativePopupSliderViewCacheTests {
    @Test func layoutAndStopRefreshSkipRedundantWork() {
        let descriptor = NativePopupSlider(
            stops: [
                NativePopupSliderStop(value: "low", label: "Low"),
                NativePopupSliderStop(value: "high", label: "High"),
            ],
            selectedValue: "low",
            defaultValue: "low"
        )
        let row = NativePopupRow(
            id: "effort",
            kind: .slider,
            label: "Effort",
            value: "0",
            minimum: 0,
            maximum: 1,
            step: 1,
            slider: descriptor
        )
        let view = NativePopupSliderView(row: row, descriptor: descriptor)
        #expect(view.stopRefreshApplyCount == 1)

        view.frame = NSRect(x: 0, y: 0, width: 280, height: view.preferredHeight)
        view.layout()
        #expect(view.layoutApplyCount == 1)

        view.layout()
        view.layout()
        #expect(view.layoutApplyCount == 1)

        view.update(row: row)
        #expect(view.stopRefreshApplyCount == 1)

        var nextRow = row
        nextRow.value = "1"
        nextRow.slider?.selectedValue = "high"
        view.update(row: nextRow)
        #expect(view.stopRefreshApplyCount == 2)
        #expect(view.currentLabel.stringValue == "High")
    }
}
