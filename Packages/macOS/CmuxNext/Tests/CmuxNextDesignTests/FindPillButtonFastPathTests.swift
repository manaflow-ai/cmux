import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct FindPillButtonFastPathTests {
    @Test func cachesColorStateAndIntrinsicSizeAndRestoresLayerDrift() throws {
        _ = NSApplication.shared
        let titled = FindPillButton(image: nil, title: "Aa", toggle: true, target: nil, action: #selector(NSObject.description))
        titled.applyColors()

        let offState = try #require(titled.appliedColorState)
        #expect(titled.layer?.backgroundColor == offState.fillColor)
        #expect(titled.alphaValue == offState.alpha)

        let size1 = titled.intrinsicContentSize
        #expect(titled.cachedIntrinsicSize == size1)
        #expect(size1.height == FindPillMetrics.buttonSize)
        #expect(size1.width >= FindPillMetrics.buttonSize)

        // Repeat applyColors preserves cached intrinsic size and color state.
        titled.applyColors()
        #expect(titled.appliedColorState == offState)
        #expect(titled.cachedIntrinsicSize == size1)

        // External layer drift is restored on the next applyColors().
        titled.layer?.backgroundColor = nil
        titled.applyColors()
        #expect(titled.layer?.backgroundColor == offState.fillColor)

        // State and enabled changes update AppliedColorState cleanly.
        titled.state = .on
        let onState = try #require(titled.appliedColorState)
        #expect(onState != offState)
        #expect(titled.layer?.backgroundColor == onState.fillColor)

        titled.isEnabled = false
        let disabledState = try #require(titled.appliedColorState)
        #expect(disabledState.alpha == 0.4)
        #expect(titled.alphaValue == 0.4)

        // Direct attributedTitle attribute mutation invalidates cached intrinsic size even when string length is unchanged.
        titled.attributedTitle = NSAttributedString(string: "Aa", attributes: [.font: NSFont.systemFont(ofSize: 28, weight: .bold)])
        let enlarged = titled.intrinsicContentSize
        #expect(enlarged.width > size1.width)

        // Icon-only button returns fixed square buttonSize directly without populating title cache.
        let iconOnly = FindPillButton(image: NSImage(size: NSSize(width: 12, height: 12)), title: "", target: nil, action: #selector(NSObject.description))
        let iconSize = iconOnly.intrinsicContentSize
        #expect(iconSize == NSSize(width: FindPillMetrics.buttonSize, height: FindPillMetrics.buttonSize))
        #expect(iconOnly.cachedIntrinsicSize == nil)
    }
}
