import AppKit
@testable import CmuxNextHomeEngine
import QuartzCore
import Testing

@MainActor struct HomeChiefFormGroupZeroShiftTests {
    @Test func hairlinesDisableImplicitActions() throws {
        let group = HomeChiefFormGroup()
        let rowA = NSView(frame: NSRect(x: 0, y: 0, width: 180, height: 24))
        let rowB = NSView(frame: NSRect(x: 0, y: 36, width: 180, height: 24))
        group.add(rowA)
        group.add(rowB)
        group.frame = NSRect(x: 0, y: 0, width: 200, height: 80)
        group.layout()

        let hairlines = (group.layer?.sublayers ?? []).filter { $0.delegate == nil }
        let line = try #require(hairlines.first)
        for key in ["bounds", "position", "frame", "backgroundColor", "hidden", "onOrderIn", "onOrderOut"] {
            #expect(line.actions?[key] is NSNull, "HomeChiefFormGroup hairline must suppress implicit \(key) action")
        }
    }
}
