import AppKit
import CmuxHomeRender
@testable import CmuxNextHome
import Testing

/// Verifies CoreGraphics ellipse/rounded-rect draw paths in ``HomeRecipientAvatarView``,
/// ``HomeChatColorSwatch``, ``HomeChiefOnboardingButton``, and ``HomeChiefOnboardingSwitch``.
@MainActor @Suite struct HomeAvatarSwatchAndOnboardingDrawTests {
    @Test func drawsRecipientAvatarSwatchAndOnboardingFocusRings() throws {
        let avatar = HomeRecipientAvatarView(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        avatar.show(nil, name: "Jane Doe")
        let avatarRep = try #require(avatar.bitmapImageRepForCachingDisplay(in: avatar.bounds))
        avatar.cacheDisplay(in: avatar.bounds, to: avatarRep)
        #expect(avatarRep.pixelsWide > 0)

        let swatch = HomeChatColorSwatch(color: HomeColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1), auto: false)
        let swatchRep = try #require(swatch.bitmapImageRepForCachingDisplay(in: swatch.bounds))
        swatch.cacheDisplay(in: swatch.bounds, to: swatchRep)
        #expect(swatchRep.pixelsWide > 0)

        let button = HomeChiefOnboardingButton(style: .primary, title: "Continue")
        button.frame = NSRect(x: 0, y: 0, width: 120, height: 29)
        button.layout()
        let toggle = HomeChiefOnboardingSwitch(frame: NSRect(x: 0, y: 0, width: 32, height: 19))
        toggle.layout()
        let maskRep = try #require(button.bitmapImageRepForCachingDisplay(in: button.bounds))
        let ctx = try #require(NSGraphicsContext(bitmapImageRep: maskRep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        button.drawFocusRingMask()
        toggle.drawFocusRingMask()
        swatch.drawFocusRingMask()
        NSGraphicsContext.restoreGraphicsState()
        #expect(maskRep.pixelsWide > 0)
    }
}
