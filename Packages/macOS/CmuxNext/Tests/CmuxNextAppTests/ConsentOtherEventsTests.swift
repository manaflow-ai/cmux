import AppKit
@testable import CmuxNextServer
import Testing

/// The person's click on Allow of the shown sheet, with the events a real one has around it (a trackpad's touches, the
/// pointer's tracking, the window server's notices): the sheet takes it.
@MainActor @Suite(.serialized) struct ConsentOtherEventsTests {
    @Test func theSheetTakesAClickWithOtherEventsAroundIt() async throws {
        _ = NSApplication.shared
        let fake = JoinConsentTests.Fake()
        let model = JoinConsentModel(services: fake.services())
        await model.refresh()
        model.refused(JoinConsentRefusal(requester: "studio", surface: .signedInMachines))
        let panel = JoinConsentAskPanel(model: model)
        panel.isPersonEvent = { _ in true }
        panel.personClick.leftButtonHeld = { _ in true }
        var current: NSEvent?
        panel.eventInHand = { current }
        panel.content.rebuild()
        panel.setContentSize(panel.content.fittingSize)
        panel.contentView?.layoutSubtreeIfNeeded()
        let allow = try #require(panel.content.allow)
        let at = allow.convert(NSPoint(x: allow.bounds.midX, y: allow.bounds.midY), to: nil)
        let around: () throws -> Void = {
            for type in [NSEvent.EventType.systemDefined, .appKitDefined] { // subtype 7: a mouse button's change
                current = try #require(NSEvent.otherEvent(with: type, location: at, modifierFlags: [], timestamp: 1, windowNumber: panel.windowNumber,
                                                          context: nil, subtype: 7, data1: 1, data2: 1))
                if let current { panel.dispatch(current) {} }
            }
            current = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: at, modifierFlags: [], timestamp: 1, windowNumber: panel.windowNumber,
                                                      context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
            if let current { panel.dispatch(current) {} }
        }
        for (number, type) in [NSEvent.EventType.leftMouseDown, .leftMouseUp].enumerated() {
            try around()
            let half = try #require(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: TimeInterval(number + 1),
                                                       windowNumber: panel.windowNumber, context: nil, eventNumber: number, clickCount: 1, pressure: 1))
            current = half
            panel.dispatch(half) {}
        }
        for _ in 0..<1000 where model.ask != nil { await Task.yield() }
        #expect(fake.writes == ["signedInMachines true"] && model.ask == nil && model.askError == nil)
    }

    /// The sheet moves while the button is held: that click answers nothing. Shown again in the same place, it still counts.
    @Test(arguments: [true, false]) func aMoveOfTheSheetEndsTheClick(_ moves: Bool) async throws {
        _ = NSApplication.shared
        let fake = JoinConsentTests.Fake()
        let model = JoinConsentModel(services: fake.services())
        await model.refresh()
        model.refused(JoinConsentRefusal(requester: "studio", surface: .signedInMachines))
        let panel = JoinConsentAskPanel(model: model)
        panel.isPersonEvent = { _ in true }
        panel.setShown(true)
        defer { panel.hide() }
        var current: NSEvent?
        panel.eventInHand = { current }
        let allow = try #require(panel.content.allow)
        let at = allow.convert(NSPoint(x: allow.bounds.midX, y: allow.bounds.midY), to: nil)
        for (number, type) in [NSEvent.EventType.leftMouseDown, .leftMouseUp].enumerated() {
            let half = try #require(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: TimeInterval(number + 1),
                                                       windowNumber: panel.windowNumber, context: nil, eventNumber: number, clickCount: 1, pressure: 1))
            current = half
            panel.dispatch(half) {}
            guard type == .leftMouseDown else { continue }
            if moves { panel.setFrameOrigin(NSPoint(x: panel.frame.minX - 40, y: panel.frame.minY)) } else { panel.present(panel.content) }
        }
        for _ in 0..<1000 where !moves && model.ask != nil { await Task.yield() }
        for _ in 0..<50 { await Task.yield() }
        #expect(fake.writes == (moves ? [] : ["signedInMachines true"]) && (model.ask != nil) == moves)
    }
}
