import AppKit
import CmuxNextDesign
@testable import CmuxNextServer
import CmuxNextSettings
import LocalAuthentication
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

    /// The question any press may start, cancelled on the sheet: nothing is granted, the sheet stays, and a program
    /// that presses on asks no second question at once.
    @Test func aCancelledQuestionOfTheSheetGrantsNothingAndIsNotAskedAtOnce() async throws {
        _ = NSApplication.shared
        let fake = JoinConsentTests.Fake()
        fake.confirm = .cancelled
        let model = JoinConsentModel(services: fake.services())
        await model.refresh()
        model.refused(JoinConsentRefusal(requester: "lane-vm-3", surface: .control))
        let panel = JoinConsentAskPanel(model: model)
        model.present = { [weak panel] _ in panel?.content.rebuild() }
        model.redraw = { [weak panel] in panel?.content.rebuild() }
        panel.setShown(true)
        defer { panel.hide() }
        model.allowRefused(why: "a test's press")
        for _ in 0..<5 { try await Self.pressOwner(panel.content.card) }
        #expect(fake.confirms == ["control"], "\(fake.confirms.count) questions, one after the other")
        #expect(fake.writes.isEmpty && !fake.record.control, "a cancelled question granted it")
        #expect(model.ask != nil && model.askError != nil, "the sheet stays and says why")
        fake.confirm = .confirmed
        #expect(await model.answer(allow: true) == nil, "the person's own click does not wait")
        #expect(fake.writes == ["control true"])
    }

    /// The same for the card of a folder.
    @Test func aCancelledQuestionOfTheFolderCardGrantsNothingAndIsNotAskedAtOnce() async throws {
        _ = NSApplication.shared
        var confirms = 0, answers = 0
        let ask = ReadGrantAsk(id: "a", kind: .trust, machine: "", name: nil, action: "trust", folder: "/Users/p/app", at: 1)
        let model = ReadGrantAskModel(services: ReadGrantAskServices(
            asks: { [ask] }, answer: { _, _ in answers += 1; return true }, confirmOwner: { _ in confirms += 1; return .cancelled }))
        let panel = ReadGrantAskPanel(model: model)
        model.present = { [weak panel] in panel?.setShown($0) }
        model.redraw = { [weak panel] in panel?.content.rebuild() }
        defer { panel.hide() }
        await model.refresh()
        model.allowRefused(why: "a test's press")
        for _ in 0..<5 { try await Self.pressOwner(panel.content.card) }
        #expect(confirms == 1, "\(confirms) questions, one after the other")
        #expect(answers == 0 && model.ask != nil && model.askError != nil)
    }

    /// The wait: 10 s, twice as long after each cancelled question up to 5 minutes, gone with any other answer.
    @Test func theWaitGrowsWithEachCancelledQuestionAndEndsWithAnAnswer() {
        var clock = ContinuousClock.now
        var pause = OwnerQuestionPause(now: { clock })
        #expect(!pause.waits)
        for seconds in [10, 20, 40, 80, 160, 300, 300] {
            pause.ended(.cancelled)
            clock += .seconds(seconds) - .milliseconds(1)
            #expect(pause.waits, "\(seconds) s")
            clock += .milliseconds(1)
            #expect(!pause.waits, "\(seconds) s")
        }
        pause.ended(.yes)
        #expect(!pause.waits)
        pause.ended(.cancelled)
        clock += .seconds(10)
        #expect(!pause.waits, "it starts again at 10 s")
    }

    /// Only the person's Cancel starts the wait: a wrong finger, or macOS or cmux taking the question away, does not, nor
    /// does it end the longer waits a program earned.
    @Test func onlyACancelInTheQuestionStartsTheWait() {
        #expect(OwnerAnswer.of(true, nil) == .yes)
        #expect(OwnerAnswer.of(false, LAError(.userCancel)) == .cancelled)
        for code in [LAError.Code.authenticationFailed, .systemCancel, .appCancel, .notInteractive, .passcodeNotSet, .invalidContext] {
            #expect(OwnerAnswer.of(false, LAError(code)) == .failed, "\(code.rawValue)")
        }
        #expect(OwnerAnswer.of(false, nil) == .failed)
        var clock = ContinuousClock.now
        var pause = OwnerQuestionPause(now: { clock })
        pause.ended(.failed)
        #expect(!pause.waits)
        pause.ended(.cancelled)
        clock += .seconds(10)
        pause.ended(.failed)
        #expect(!pause.waits)
        pause.ended(.cancelled)
        #expect(pause.left == .seconds(20), "a failed question is no answer")
    }

    /// An hour with no cancelled question forgets the earlier ones.
    @Test func aQuietHourStartsTheWaitAtTenSecondsAgain() {
        var clock = ContinuousClock.now
        var pause = OwnerQuestionPause(now: { clock })
        for _ in 0..<7 { pause.ended(.cancelled) }
        clock += .seconds(3599)
        pause.ended(.cancelled)
        #expect(pause.left == .seconds(300), "not yet an hour")
        clock += .seconds(3600)
        pause.ended(.cancelled)
        #expect(pause.left == .seconds(10))
    }

    /// The time left in words, never less than it is: seconds in the last minute, whole minutes before.
    @Test func theTimeLeftIsSaid() {
        for (left, shown) in [(Duration.milliseconds(1), 1), (.milliseconds(9001), 10), (.seconds(59), 59), (.seconds(60), 60), (.seconds(61), 120), (.seconds(300), 300)] {
            let text = Duration.seconds(shown).formatted(.units(allowed: [.minutes, .seconds], width: .wide))
            #expect(OwnerQuestionPause.text(left) == text)
            #expect(SettingsSchema.protectedChangeWaits(left).contains(text) && JoinConsentStrings.confirmWaits(left).contains(text), "\(left)")
        }
    }

    /// Presses the button that asks for Touch ID, as a program can, and lets the model finish.
    private static func pressOwner(_ card: CmuxDialogView?) async throws {
        let owner = try #require(card?.buttonView("owner"))
        _ = owner.accessibilityPerformPress()
        for _ in 0..<200 { await Task.yield() }
    }

    static func space(_ window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1, windowNumber: window.windowNumber,
                                      context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
    }
}
