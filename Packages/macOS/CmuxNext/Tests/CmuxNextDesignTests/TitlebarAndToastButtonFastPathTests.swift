import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct TitlebarAndToastButtonFastPathTests {
    @Test func titlebarBandButtonCachesInkStateAndLayoutKey() throws {
        let button = TitlebarBandButton(symbol: "chevron.left")
        let restInk = try #require(button.appliedInkState)
        button.isEnabled = true
        #expect(button.appliedInkState == restInk)
        button.isEnabled = false
        let disabledInk = try #require(button.appliedInkState)
        #expect(disabledInk != restInk)

        button.frame = NSRect(x: 0, y: 0, width: 28, height: 28)
        button.layoutSubtreeIfNeeded()
        let firstLayout = try #require(button.cachedLayoutKey)
        button.needsLayout = true
        button.layoutSubtreeIfNeeded()
        #expect(button.cachedLayoutKey == firstLayout)
    }

    @Test func toastButtonCachesIntrinsicWidthStyleLayerAndLayoutKey() throws {
        let button = CmuxToastButton(style: .filled, title: "Undo", target: nil, action: nil)
        let style1 = try #require(button.appliedLayerStyle)
        button.showHover(false)
        #expect(button.appliedLayerStyle == style1)

        let size1 = button.intrinsicContentSize
        let widthCache1 = try #require(button.cachedIntrinsicWidth)
        #expect(button.intrinsicContentSize == size1)
        #expect(button.cachedIntrinsicWidth?.key == widthCache1.key)

        button.frame = NSRect(origin: .zero, size: size1)
        button.layoutSubtreeIfNeeded()
        let layout1 = try #require(button.cachedLayoutKey)
        button.needsLayout = true
        button.layoutSubtreeIfNeeded()
        #expect(button.cachedLayoutKey == layout1)

        button.setTitle("Reopen Tab")
        #expect(button.cachedIntrinsicWidth == nil)
        let size2 = button.intrinsicContentSize
        #expect(size2.width > size1.width)

        // Repeated effective-appearance callbacks run hover.refresh() first; filled background stays restored.
        button.viewDidChangeEffectiveAppearance()
        #expect(button.layer?.backgroundColor != nil)
        button.viewDidChangeEffectiveAppearance()
        #expect(button.layer?.backgroundColor != nil)
    }
}
