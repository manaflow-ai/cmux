import AppKit
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// Native popup owners open at once, with no opacity or transform entrance;
/// every close fades out at full size (opacity only, no scale animation).
@MainActor @Suite(.serialized, .closesItsWindows) struct PopupGrowMotionTests {
    private static let pivot = CGPoint(x: 150, y: 200)

    /// A borderless window on screen, at alpha 0 as a popup owner leaves it before an open.
    private static func popupWindow() throws -> (NSWindow, CALayer) {
        let window = NSWindow(contentRect: NSRect(x: 240, y: 240, width: 300, height: 200), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = try #require(window.contentView)
        content.wantsLayer = true
        let layer = try #require(content.layer)
        window.alphaValue = 0
        window.orderFrontRegardless()
        try #require(window.screen != nil)
        return (window, layer)
    }

    @Test(.enabled("needs an awake display that can advance animations") { await GUIAnimationTestSupport.animatesHere() })
    func anOpenHasNoEntranceAnimation() throws {
        let design = DesignSettings.shared
        let oldSettings = (design.animationsEnabled, design.disabledAnimationCategories, design.animationSpeed)
        design.animationsEnabled = true
        design.disabledAnimationCategories.remove(.overlays)
        design.animationSpeed = .fast
        defer {
            design.animationsEnabled = oldSettings.0
            design.disabledAnimationCategories = oldSettings.1
            design.animationSpeed = oldSettings.2
        }
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        let (window, layer) = try Self.popupWindow()
        defer { window.resetPopupScale(); window.closeAfterTest() }

        window.openPopup(pivot: Self.pivot)

        #expect(window.alphaValue == 1)
        #expect(layer.animation(forKey: "opacity") == nil, "the popup entrance fades in")
        #expect(layer.animation(forKey: "sublayerTransform") == nil, "the popup entrance grows in")
        #expect(layer.opacity == 1)
        #expect(CATransform3DIsIdentity(layer.sublayerTransform))
    }

    @Test(.enabled("needs an awake display that can advance animations") { await GUIAnimationTestSupport.animatesHere() })
    func anOpenAlwaysShowsTheCardAtOnce() throws {
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        let (window, layer) = try Self.popupWindow()
        defer { window.resetPopupScale(); window.closeAfterTest() }

        window.openPopup(pivot: Self.pivot)

        #expect(window.alphaValue == 1)
        #expect(layer.animation(forKey: "opacity") == nil, "the menu fades in")
        #expect(layer.animation(forKey: "sublayerTransform") == nil, "the menu grows in")
        #expect(layer.opacity == 1)
        #expect(CATransform3DIsIdentity(layer.sublayerTransform))
    }

    @Test(.enabled("needs an awake display that can advance animations") { await GUIAnimationTestSupport.animatesHere() })
    func aCloseFadesOutWithoutScalingAndThenEnds() async throws {
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        let (window, layer) = try Self.popupWindow()
        defer { window.closeAfterTest() }
        window.openPopup(pivot: Self.pivot)

        var ended = false
        window.closePopup(pivot: Self.pivot) { ended = true }

        #expect(window.alphaValue == 1, "the window alpha fade does not show on the glass card")
        let fade = try #require(layer.animation(forKey: "opacity"), "the card does not fade out")
        #expect(layer.opacity == 0)
        #expect(fade.duration > 0, "the fade duration must be positive")
        #expect(layer.animation(forKey: "sublayerTransform") == nil, "the popup close must fade only, never scale")
        #expect(CATransform3DIsIdentity(layer.sublayerTransform))
        // The end needs frames on screen; a mini whose display does not advance skips this part.
        if await GUIAnimationTestSupport.animatesHere() {
            #expect(await GUIAnimationTestSupport.settle { ended }, "the close never ended")
        }
        window.resetPopupScale()
        #expect(layer.opacity == 1 && CATransform3DIsIdentity(layer.sublayerTransform))
    }

    @Test(.enabled("needs an awake display that can advance animations") { await GUIAnimationTestSupport.animatesHere() })
    func underReduceMotionThePopupStillOpensAtOnce() throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let (window, layer) = try Self.popupWindow()
        defer { window.resetPopupScale(); window.closeAfterTest() }

        window.openPopup(pivot: Self.pivot)

        #expect(window.alphaValue == 1)
        #expect(layer.animation(forKey: "sublayerTransform") == nil, "Reduce Motion: no grow")
        #expect(layer.animation(forKey: "opacity") == nil, "Reduce Motion: no entrance fade")
        #expect(CATransform3DIsIdentity(layer.sublayerTransform))
        #expect(layer.opacity == 1)
    }
}
