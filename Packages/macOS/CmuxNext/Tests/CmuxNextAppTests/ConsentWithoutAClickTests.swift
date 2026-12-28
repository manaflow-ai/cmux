import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextPages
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

    /// A wrong finger or password starts no wait, nor does it end the longer waits a program earned.
    @Test func aQuestionThatFailedStartsNoWait() {
        #expect(OwnerAnswer.of(true, nil) == .yes)
        #expect(OwnerAnswer.of(false, LAError(.userCancel)) == .cancelled)
        for code in [LAError.Code.authenticationFailed, .notInteractive, .passcodeNotSet] {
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

    /// A question that macOS or cmux took away waits 10 s each time: it never grows, and never cuts or grows the wait of a cancel.
    @Test func aQuestionTakenAwayWaitsTenSecondsEachTime() {
        for code in [LAError.Code.systemCancel, .appCancel, .invalidContext] {
            #expect(OwnerAnswer.of(false, LAError(code)) == .takenAway, "\(code.rawValue)")
        }
        var clock = ContinuousClock.now
        var pause = OwnerQuestionPause(now: { clock })
        for _ in 0..<5 {
            pause.ended(.takenAway)
            #expect(pause.left == .seconds(10))
            clock += .seconds(10)
            #expect(!pause.waits)
        }
        pause.ended(.cancelled)
        #expect(pause.left == .seconds(10), "it made the wait of a cancel longer")
        clock += .seconds(10)
        pause.ended(.cancelled)
        pause.ended(.takenAway)
        #expect(pause.left == .seconds(20), "it cut the wait of a cancel")
    }

    /// A program that starts a `--confirm` card, presses its other way, ends its command and starts again gets one
    /// question in 10 s. The person's own click on the card does not wait.
    @Test func aCommandThatEndsAndStartsAgainDoesNotRepeatTheQuestion() async throws {
        _ = NSApplication.shared
        var clock = ContinuousClock.now
        let gate = PageWideningGate()
        gate.ownerPause = OwnerQuestionPause(now: { clock })
        let card = CmuxPersonConfirmation(isPersonEvent: { _ in false })
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let spec = CmuxPersonConfirmation.spec(title: "Change it?", body: "to on", confirm: "Change", cancel: "Cancel", otherWay: "Use Touch ID")
        var questions = 0
        func command() async -> Task<Bool, Never> {
            let task = Task {
                await card.ask(spec, over: window, waits: { gate.ownerWaits }, otherWay: {
                    await gate.confirmOnce { await OwnerAnswer.question(evaluate: { _ in questions += 1 }, takeAway: {}) }
                })
            }
            while card.panel.dialogView == nil { await Task.yield() }
            return task
        }
        for round in 1...3 {
            for _ in 0..<3 {
                let running = await command()
                try #require(card.panel.dialogView?.buttonView(CmuxPersonConfirmation.otherWayID)).performClick(nil)
                for _ in 0..<50 { await Task.yield() }
                running.cancel()
                #expect(await !running.value)
                for _ in 0..<50 { await Task.yield() }
            }
            #expect(questions == round, "\(questions) questions in \(round) waits")
            #expect(gate.ownerPause.left == .seconds(10), "the wait grows")
            if round < 3 { clock += .seconds(10) }
        }
        let running = await command()
        card.panel.onPersonPress?(CmuxPersonConfirmation.confirmID)
        #expect(await running.value, "the person's own click waits")
    }

    /// The same on the sheet and on the card of a folder: a question that was taken away is not asked at once.
    @Test func aQuestionTakenAwayFromAConsentCardIsNotAskedAtOnce() async throws {
        let fake = JoinConsentTests.Fake()
        fake.confirm = .takenAway
        let sheet = JoinConsentModel(services: fake.services())
        await sheet.refresh()
        sheet.refused(JoinConsentRefusal(requester: "lane-vm-3", surface: .control))
        for _ in 0..<3 { await sheet.answerByOwner() }
        #expect(fake.confirms == ["control"] && fake.writes.isEmpty && sheet.ownerPause.waits)
        fake.confirm = .confirmed
        #expect(await sheet.answer(allow: true) == nil, "the person's own click waits")

        var confirms = 0
        let ask = ReadGrantAsk(id: "a", kind: .trust, machine: "", name: nil, action: "trust", folder: "/srv/app", at: 1)
        let folder = ReadGrantAskModel(services: ReadGrantAskServices(
            asks: { [ask] }, answer: { _, _ in true }, confirmOwner: { _ in confirms += 1; return .takenAway }))
        await folder.refresh()
        for _ in 0..<3 { await folder.answerByOwner() }
        #expect(confirms == 1 && folder.ask != nil && folder.ownerPause.waits)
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
