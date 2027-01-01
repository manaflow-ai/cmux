import AppKit
@testable import CmuxNextHome
import QuartzCore
import Testing

@MainActor
struct HomeChiefOnboardingZeroShiftTests {
    @Test func onboardingBubbleLayersDisableImplicitCoreAnimationActions() throws {
        let bubble = HomeChiefOnboardingBubble(outgoing: true)
        let sublayers = try #require(bubble.layer?.sublayers)
        let shape = try #require(sublayers.compactMap { $0 as? CAShapeLayer }.first)
        let gradient = try #require(sublayers.compactMap { $0 as? CAGradientLayer }.first)
        let mask = try #require(gradient.mask as? CAShapeLayer)

        for key in ["bounds", "position", "path", "fillColor", "hidden"] {
            #expect(shape.action(forKey: key) is NSNull, "bubble shape should disable implicit action for \(key)")
        }
        for key in ["bounds", "position", "colors", "locations", "startPoint", "endPoint", "hidden"] {
            #expect(gradient.action(forKey: key) is NSNull, "bubble gradient should disable implicit action for \(key)")
        }
        for key in ["bounds", "position", "path"] {
            #expect(mask.action(forKey: key) is NSNull, "bubble gradientMask should disable implicit action for \(key)")
        }

        bubble.applyColors(fill: NSColor(srgbRed: 0.2, green: 0.2, blue: 0.25, alpha: 1), text: .white)
        #expect(shape.animationKeys() ?? [] == [])
    }

    @Test func onboardingAvatarGradientDisablesImplicitGeometryAndColorActions() throws {
        let avatar = HomeChiefOnboardingAvatar(frame: NSRect(x: 0, y: 0, width: 42, height: 42))
        let gradient = try #require(avatar.layer?.sublayers?.compactMap { $0 as? CAGradientLayer }.first)

        for key in ["bounds", "position", "colors", "locations"] {
            #expect(gradient.action(forKey: key) is NSNull, "avatar gradient should disable implicit action for \(key)")
        }
        #expect(gradient.animationKeys() ?? [] == [])
    }
}
