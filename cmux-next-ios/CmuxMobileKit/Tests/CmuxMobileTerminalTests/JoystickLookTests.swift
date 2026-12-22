import Foundation
import Testing
@testable import CmuxMobileTerminal

/// The cursor knob's looks (`devswitch.terminal.knob`): an unknown or missing value draws the
/// shipped Bloom on touch, and each look lights the mark on the drag's side and none a quarter turn away.
@Suite struct JoystickLookTests {
    @Test func missingOrUnknownValueIsTheShippedBloom() {
        #expect(JoystickLook.shipped == .bloom)
        #expect(JoystickLook(stored: nil) == .bloom)
        #expect(JoystickLook(stored: "") == .bloom)
        #expect(JoystickLook(stored: "record") == .bloom)
        for look in JoystickLook.allCases { #expect(JoystickLook(stored: look.rawValue) == look) }
    }

    @Test func emphasisLightsTheDragsSideOnly() {
        #expect(JoystickLook.emphasis(angle: 0, direction: nil) == 0)
        for heading in JoystickHeading.allCases {
            #expect(JoystickLook.emphasis(angle: heading.angle, direction: heading) == 1)
            #expect(JoystickLook.emphasis(angle: heading.angle + .pi / 2, direction: heading) < 1e-9)
            #expect(JoystickLook.emphasis(angle: heading.angle + .pi, direction: heading) == 0)
        }
        // Across the wrap: a ridge just above "right" is near "right", not three quarters away.
        #expect(JoystickLook.emphasis(angle: 2 * .pi - 0.1, direction: .right) > 0.9)
    }

    @Test func onlyTheDialKeepsItsThumbInPlace() {
        for look in JoystickLook.allCases {
            #expect((look.floatingThumbDiameter == nil) == (look == .dial))
        }
        #expect(JoystickLook.dot.floatingThumbDiameter == 12)
    }

    /// Only a look with a floating thumb can wear an arrow, and the old dot wears none.
    @Test func leadArrowNeedsAFloatingThumb() {
        for look in JoystickLook.allCases where look.leadsWithArrow { #expect(look.floatingThumbDiameter != nil) }
        #expect(!JoystickLook.dot.leadsWithArrow)
    }

    #if os(iOS)
    /// The dial's notch turns the short way: never more than a half turn from up.
    @Test func dialNotchTurnsTheShortWay() {
        #expect(JoystickFace.notchTurn(nil) == 0)
        #expect(abs(JoystickFace.notchTurn(.up)) < 1e-9)
        #expect(abs(JoystickFace.notchTurn(.right) - .pi / 2) < 1e-9)
        #expect(abs(JoystickFace.notchTurn(.left) + .pi / 2) < 1e-9)
        for heading in JoystickHeading.allCases { #expect(abs(JoystickFace.notchTurn(heading)) <= .pi + 1e-9) }
    }
    #endif
}
