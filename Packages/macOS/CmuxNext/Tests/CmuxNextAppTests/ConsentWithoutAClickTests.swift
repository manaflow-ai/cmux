import AppKit
import CmuxNextDesign
@testable import CmuxNextServer
import Testing

/// The join consent sheet for a person who presses buttons with no click.
@MainActor @Suite(.serialized) struct ConsentWithoutAClickTests {
    /// VoiceOver, Voice Control and Switch Control press a button with no click, and a keyboard with Space: Allow says
    /// why it did nothing, and the sheet then has the other proof of the person, which any press may start.
    @Test(arguments: ["press", "space"]) func aPersonWithNoClickCanAllowWithTouchID(press: String) async throws {
        _ = NSApplication.shared
        let fake = JoinConsentTests.Fake()
        let model = JoinConsentModel(services: fake.services())
        await model.refresh()
        model.refused(JoinConsentRefusal(requester: "lane-vm-3", surface: .control))
        let panel = JoinConsentAskPanel(model: model)
        model.present = { [weak panel] _ in panel?.content.rebuild() }
        panel.setShown(true)
        defer { panel.hide() }
        #expect(panel.content.card?.buttonView("owner") == nil, "only once the click did not work")
        let allow = try #require(panel.content.card?.buttonView("allow"))
        if press == "press" { _ = allow.accessibilityPerformPress() } else { try allow.keyDown(with: Self.space(panel)) }
        for _ in 0..<50 { await Task.yield() }
        #expect(fake.writes.isEmpty && fake.confirms.isEmpty && model.askError == JoinConsentStrings.personOnly)
        let owner = try #require(panel.content.card?.buttonView("owner"))
        #expect(!owner.button.personOnly)
        _ = owner.accessibilityPerformPress() // AppKit's own answer is false here although it presses; the question below proves the press
        for _ in 0..<1000 where model.ask != nil { await Task.yield() }
        #expect(fake.confirms.count == 1, "no Touch ID or password question")
        #expect(fake.writes == ["control true"] && model.ask == nil)
    }

    static func space(_ window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1, windowNumber: window.windowNumber,
                                      context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
    }
}
