import AppKit
import CmuxNextDesign
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeChiefOnboardingPopupCacheTests {
    @Test func cachesShowScaleInkMeasurementsAndLayout() {
        let popup = HomeChiefOnboardingPopup(frame: NSRect(x: 0, y: 0, width: 180, height: 25))
        var widthMeasures = 0
        var heightMeasures = 0
        var showWrites = 0
        var scaleApplies = 0
        var inkApplies = 0
        var layoutPasses = 0
        popup.measureTitleWidth = { label in
            widthMeasures += 1
            return ceil(label.attributedStringValue.size().width)
        }
        popup.measureLabelHeight = { label in
            heightMeasures += 1
            return ceil(label.intrinsicContentSize.height)
        }
        popup.onShowWrite = { showWrites += 1 }
        popup.onApplyScale = { scaleApplies += 1 }
        popup.onApplyInk = { inkApplies += 1 }
        popup.onLayoutPass = { layoutPasses += 1 }

        let items = [
            HomeChiefOnboardingEngine.Item(value: nil, title: "Default"),
            HomeChiefOnboardingEngine.Item(value: "opus", title: "Claude Opus"),
        ]
        popup.show(items: items, selected: "opus", title: "Claude Opus")
        #expect(showWrites == 1)
        popup.show(items: items, selected: "opus", title: "Claude Opus")
        #expect(showWrites == 1)

        popup.applyScale(1)
        #expect(scaleApplies == 0)

        _ = popup.fittingWidth
        _ = popup.fittingWidth
        #expect(widthMeasures == 1)

        popup.layout()
        popup.layout()
        #expect(heightMeasures == 1)
        #expect(layoutPasses == 1)

        popup.applyInk(.light)
        #expect(inkApplies == 1)
        popup.applyInk(.light)
        #expect(inkApplies == 1)
        popup.applyInk(.dark)
        #expect(inkApplies == 2)

        popup.applyScale(1.25)
        #expect(scaleApplies == 1)
        popup.layout()
        #expect(layoutPasses == 2)
    }
}
