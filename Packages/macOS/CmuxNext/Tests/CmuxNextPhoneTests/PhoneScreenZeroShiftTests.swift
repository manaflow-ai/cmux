import AppKit
@testable import CmuxNextPhone
import QuartzCore
import Testing

@MainActor struct PhoneScreenZeroShiftTests {
    @Test func contentLayerDisablesImplicitActions() throws {
        let view = PhoneScreenView(frame: NSRect(x: 0, y: 0, width: 300, height: 600))
        let content = try #require(view.layer?.sublayers?.first)
        for key in ["bounds", "position", "frame", "contents", "cornerRadius", "backgroundColor", "hidden", "onOrderIn", "onOrderOut"] {
            #expect(content.actions?[key] is NSNull, "PhoneScreenView content layer must suppress implicit \(key) action")
        }
    }
}
