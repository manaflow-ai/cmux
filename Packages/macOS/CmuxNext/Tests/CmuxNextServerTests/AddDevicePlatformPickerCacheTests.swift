import AppKit
import CmuxNextDesign
@testable import CmuxNextServer
import Testing

@MainActor
@Suite struct AddDevicePlatformPickerCacheTests {
    @Test func platformButtonCachesAttributedTitleWidthAndLayerStyle() throws {
        _ = NSApplication.shared
        let picker = AddDevicePlatformPicker(selected: .macOrLinux, onSelect: { _ in })
        let selectedButton = try #require(picker.buttons.first)

        var trackApplies = 0
        picker.onApplyTrackTheme = { trackApplies += 1 }
        picker.viewDidChangeEffectiveAppearance()
        picker.viewDidMoveToWindow()
        #expect(trackApplies == 0)

        var titleBuilds = 0
        var widthMeasures = 0
        var layerApplies = 0
        selectedButton.makeAttributedTitle = { title, font, color in
            titleBuilds += 1
            return NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: color])
        }
        selectedButton.measureTitleWidth = { attr in
            widthMeasures += 1
            return ceil(attr.size().width)
        }
        selectedButton.onApplyLayerStyle = { layerApplies += 1 }

        // First intrinsicContentSize measures once; repeated calls hit cache.
        let s1 = selectedButton.intrinsicContentSize
        let s2 = selectedButton.intrinsicContentSize
        #expect(s1 == s2)
        #expect(widthMeasures == 1)

        // Redundant appearance/backing callbacks and highlight toggle on a selected button keep title ink unchanged.
        selectedButton.viewDidChangeEffectiveAppearance()
        selectedButton.viewDidChangeBackingProperties()
        #expect(titleBuilds == 0)
        #expect(layerApplies == 0)

        selectedButton.isHighlighted = true
        #expect(layerApplies == 1)
        #expect(titleBuilds == 0)
        selectedButton.isHighlighted = true
        #expect(layerApplies == 1)
        selectedButton.isHighlighted = false
        #expect(layerApplies == 2)
        #expect(titleBuilds == 0)

        // Changing density before applyTheme() must not poison cachedIntrinsicWidth with the old font's width.
        let compact = DensityPreset.compact.tokens
        let roomy = DensityTokens(id: "roomy", name: "Roomy", level: 1.75, spacing: 1.25, fontSize: 18)
        let compactButton = DensityTokens.$scoped.withValue(compact) {
            AddDevicePlatformPicker(selected: .macOrLinux, onSelect: { _ in }).buttons[0]
        }
        var densityMeasures = 0
        compactButton.measureTitleWidth = { attr in
            densityMeasures += 1
            return ceil(attr.size().width)
        }
        let compactSize = DensityTokens.$scoped.withValue(compact) { compactButton.intrinsicContentSize }
        #expect(densityMeasures == 1)

        DensityTokens.$scoped.withValue(roomy) {
            let staleRead = compactButton.intrinsicContentSize
            #expect(densityMeasures == 2)
            #expect(compactButton.cachedIntrinsicWidth?.width == compactSize.width)
            compactButton.applyTheme()
            let refreshedSize = compactButton.intrinsicContentSize
            #expect(densityMeasures == 3)
            #expect(refreshedSize.width > staleRead.width)
            #expect(refreshedSize.width > compactSize.width)
            let cachedSize = compactButton.intrinsicContentSize
            #expect(densityMeasures == 3)
            #expect(cachedSize == refreshedSize)
        }
    }
}
