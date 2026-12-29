import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct GroupSwatchSliderAndMarqueeFastPathTests {
    @Test func groupCustomSwatchCachesLayoutAndPaintStateAndRestoresDrift() throws {
        let swatch = GroupCustomSwatchView(label: "Custom Color")
        swatch.frame = NSRect(x: 0, y: 0, width: 24, height: 24)
        swatch.layout()

        let resting = try #require(swatch.appliedPaintState)
        #expect(swatch.lastLayoutBounds == swatch.bounds)
        #expect(!resting.isChosen)
        #expect(!resting.glyphHidden)

        // Repeat layout preserves cached layout and paint state.
        swatch.layout()
        #expect(swatch.appliedPaintState == resting)

        // Sublayer drift is restored on the next layout pass.
        let ringLayer = try #require(swatch.layer?.sublayers?.first)
        ringLayer.borderColor = nil
        swatch.layout()
        #expect(ringLayer.borderColor == resting.ringBorderColor)

        // Choosing the swatch updates paint state and accessibility value.
        swatch.isChosen = true
        let chosen = try #require(swatch.appliedPaintState)
        #expect(chosen != resting)
        #expect(chosen.isChosen)
        #expect((swatch.accessibilityValue() as? Int) == 1)
    }

    @Test func nativePopupSliderCachesLayoutAndStopStateAcrossRepeatUpdates() throws {
        let spec = NativePopupSlider(
            stops: [
                NativePopupSliderStop(value: "low", label: "Low", description: "Fast"),
                NativePopupSliderStop(value: "high", label: "High", description: "Careful", accessibilityLabel: "High, recommended"),
            ],
            selectedValue: "low",
            defaultValue: "low",
            recommendedValue: "high",
            recommendedLabel: "Recommended: High",
            minimumLabel: "Faster",
            maximumLabel: "Smarter",
            accessibilityLabel: "Effort",
            style: .accent
        )
        let row = NativePopupRow(id: "effort", kind: .slider, label: "Reasoning", value: "0", minimum: 0, maximum: 1, step: 1, slider: spec)
        let view = NativePopupSliderView(row: row, descriptor: spec)

        let firstStop = try #require(view.appliedStopState)
        #expect(firstStop.index == 0)
        #expect(view.currentLabel.stringValue == "Low")

        view.frame = NSRect(x: 0, y: 0, width: 260, height: 104)
        view.layout()
        #expect(view.lastLayoutBounds == view.bounds)

        // Repeat layout and repeat update with unchanged stop keep cached states.
        view.layout()
        view.update(row: row)
        #expect(view.appliedStopState == firstStop)
        #expect(view.lastLayoutBounds == view.bounds)

        // Updating to stop 1 invalidates and updates label + accessibility description.
        let nextRow = NativePopupRow(id: "effort", kind: .slider, label: "Reasoning", value: "1", minimum: 0, maximum: 1, step: 1, slider: spec)
        view.update(row: nextRow)
        let secondStop = try #require(view.appliedStopState)
        #expect(secondStop.index == 1)
        #expect(view.currentLabel.stringValue == "High")
        #expect(view.slider.themedToolTip == "Careful")
    }

    @Test func marqueeLabelCachesLayoutStateAcrossRepeatPassesAndUpdatesOnResizeOrTextChange() throws {
        let label = MarqueeLabel(gate: Motion.sidebar, frame: NSRect(x: 0, y: 0, width: 120, height: 18))
        label.stringValue = "Short title"
        label.layout()

        let first = try #require(label.appliedLayoutState)
        #expect(first.bounds == label.bounds)

        // Repeat layout at unchanged bounds/text keeps layout state stable.
        label.layout()
        #expect(label.appliedLayoutState == first)

        // Changing text updates geometry and layout state.
        label.stringValue = "A much longer title that overflows the available horizontal width cleanly"
        label.layout()
        let second = try #require(label.appliedLayoutState)
        #expect(second != first)
        #expect(label.isTruncated)

        // Resizing bounds updates layout state.
        label.frame = NSRect(x: 0, y: 0, width: 240, height: 18)
        label.layout()
        let third = try #require(label.appliedLayoutState)
        #expect(third.bounds == label.bounds)
        #expect(third != second)
    }
}
