import AppKit
@testable import CmuxNextDesign
import Testing

/// `keepVisibleRectTrackingArea`: one `.inVisibleRect` area, added once and kept across `updateTrackingAreas()`
/// calls (each frame of a scroll or a resize), replaced only when its options change, and never touching areas
/// the view did not put in its slot (AppKit's tool-tip areas).
@MainActor
struct VisibleRectTrackingAreaTests {
    final class Probe: NSView {
        var slot: NSTrackingArea?
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways]
        var enabled = true
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            keepVisibleRectTrackingArea(&slot, options: options, enabled: enabled)
        }
    }

    @Test func addsOnceAndKeepsItAcrossUpdates() {
        let view = Probe(frame: NSRect(x: 0, y: 0, width: 100, height: 40))
        view.updateTrackingAreas()
        let first = view.slot
        #expect(first != nil)
        #expect(first?.options.contains(.inVisibleRect) == true)
        for _ in 0..<5 { view.updateTrackingAreas() }
        #expect(view.slot === first)
        #expect(view.trackingAreas.filter { $0.owner === view }.count == 1)
    }

    @Test func replacesOnNewOptionsAndRemovesWhenDisabled() {
        let view = Probe(frame: NSRect(x: 0, y: 0, width: 100, height: 40))
        view.updateTrackingAreas()
        let first = view.slot
        view.options.insert(.mouseMoved)
        view.updateTrackingAreas()
        #expect(view.slot !== first)
        #expect(view.slot?.options.contains(.mouseMoved) == true)
        #expect(view.trackingAreas.filter { $0.owner === view }.count == 1)
        view.enabled = false
        view.updateTrackingAreas()
        #expect(view.slot == nil)
        #expect(view.trackingAreas.isEmpty)
    }

    @Test func leavesOtherAreasAlone() {
        let view = Probe(frame: NSRect(x: 0, y: 0, width: 100, height: 40))
        let other = NSTrackingArea(rect: view.bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: view, userInfo: nil)
        view.addTrackingArea(other)
        view.updateTrackingAreas()
        view.updateTrackingAreas()
        #expect(view.trackingAreas.contains { $0 === other })
        #expect(view.trackingAreas.count == 2)
    }

    @Test func designControlsKeepTheirVisibleRectTrackingAreas() throws {
        let views: [NSView] = [
            CmuxDialogButtonView(CmuxDialogButton(id: "ok", title: "OK", role: .default), hint: nil, target: nil, action: #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            CmuxDialogFieldBox(field: NSTextField(), height: 28),
            CmuxDialogHeaderCloseButton(target: nil, action: #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            SignInButton(onSignIn: {}),
        ]
        for view in views {
            view.frame = NSRect(x: 0, y: 0, width: 120, height: 28)
            view.updateTrackingAreas()
            let initial = view.trackingAreas.filter { $0.owner === view }
            let area = try #require(initial.first, "\(type(of: view)) registered no owned tracking area")
            #expect(initial.count == 1)
            #expect(area.options.contains(.inVisibleRect))
            for step in 1...5 {
                view.frame = NSRect(x: 0, y: 0, width: 120 + CGFloat(step * 4), height: 28)
                view.updateTrackingAreas()
            }
            let after = view.trackingAreas.filter { $0.owner === view }
            #expect(after.count == 1 && after.first === area, "\(type(of: view)) churned its tracking area across updates")
        }
    }
}
