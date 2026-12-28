import AppKit
import CmuxNextCompat
@testable import CmuxNextServer
import CmuxNextWakeups
import Foundation
import Testing
@testable import CmuxNextApp

/// SECURITY: another Mac's ask comes up at any time over whatever the person does, so its sheet answers only a click
/// they aimed at it, says whose word the name is, belongs to one account, and costs little to follow.
@MainActor @Suite(.serialized) struct JoinConsentAskSafetyTests {
    typealias Fake = JoinConsentTests.Fake

    func asked(from: String = "studio-mini", account: String? = nil) -> Fake {
        let fake = Fake()
        fake.enabled = false
        fake.record = JoinConsentRecord(lastRefusal: .signedInMachines, consentRequired: true, lastRefusalFrom: from,
                                        signedInMachinesAskOpen: true, lastRefusalAt: 2000, account: account)
        return fake
    }

    /// The sheet as the app shows it, and clicks on its buttons.
    @MainActor final class Sheet {
        let model: JoinConsentModel, panel: JoinConsentAskPanel
        private var genuine: Set<Int> = [], number = 0, current: NSEvent?

        init(_ fake: Fake) async {
            _ = NSApplication.shared
            model = JoinConsentModel(services: fake.services())
            panel = JoinConsentAskPanel(model: model)
            model.present = { [weak panel] in panel?.setShown($0) }
            model.redraw = { [weak panel] in panel?.setShown(true) }
            panel.isPersonEvent = { [weak self] in self?.genuine.contains($0.eventNumber) ?? false }
            panel.eventInHand = { [weak self] in self?.current }
            await model.refresh()
            panel.contentView?.layoutSubtreeIfNeeded()
        }

        func button(_ id: String) throws -> NSButton {
            try #require(AddDeviceShotsTests.find(panel.content, id: "cmux.joinConsentAsk.\(id)") as? NSButton)
        }

        /// A click `after` seconds from now, its action run in it as AppKit does.
        func click(_ id: String, after: TimeInterval, person: Bool = true) async throws {
            let button = try button(id)
            let at = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            let time = ProcessInfo.processInfo.systemUptime + after
            func event(_ type: NSEvent.EventType, _ time: TimeInterval) throws -> NSEvent {
                number += 1
                if person { genuine.insert(number) }
                return try #require(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: time, windowNumber: panel.windowNumber,
                                                       context: nil, eventNumber: number, clickCount: 1, pressure: 0))
            }
            let down = try event(.leftMouseDown, time), up = try event(.leftMouseUp, time + 0.05)
            current = down
            panel.dispatch(down) {}
            current = up
            panel.dispatch(up) { button.performClick(nil) }
            current = nil
            for _ in 0..<200 { await Task.yield() }
        }
    }

    @Test func aClickAsTheSheetAppearsAnswersNothing() async throws {
        let fake = asked()
        let sheet = await Sheet(fake)
        defer { sheet.panel.hide() }
        try await sheet.click("deny", after: 0)
        try await sheet.click("allow", after: 0.01)
        #expect(sheet.model.ask != nil && fake.confirms.isEmpty && fake.writes.isEmpty, "a click aimed at what was there before")
        try await sheet.click("allow", after: 60)
        #expect(fake.confirms == ["signedInMachines"] && fake.writes == ["signedInMachines true"] && sheet.model.ask == nil)
    }

    @Test func aPostedClickOnNotNowAnswersNothing() async throws {
        let fake = asked()
        let sheet = await Sheet(fake)
        defer { sheet.panel.hide() }
        try await sheet.click("deny", after: 60, person: false)
        #expect(sheet.model.ask != nil && fake.writes.isEmpty)
        try await sheet.click("deny", after: 120)
        #expect(sheet.model.ask == nil && fake.writes == ["signedInMachines false"], "the person's own answers for good")
    }

    /// Escape and an Accessibility press put the sheet away, for a person who has no click; they are no lasting answer.
    @Test func aPressOfNotNowThatIsNoClickIsNoLastingAnswer() async throws {
        let fake = asked()
        let sheet = await Sheet(fake)
        defer { sheet.panel.hide() }
        try sheet.button("deny").performClick(nil)
        for _ in 0..<200 { await Task.yield() }
        #expect(sheet.model.ask == nil && fake.writes.isEmpty)
        await sheet.model.refresh()
        #expect(sheet.model.ask == nil, "the same ask comes back at once")
        fake.record.lastRefusalAt = 3000
        await sheet.model.refresh()
        #expect(sheet.model.ask == nil, "a new one brings the sheet back before its time")
        fake.enabled = true
        fake.record.lastRefusal = .control
        await sheet.model.refresh()
        #expect(sheet.model.ask == nil && !fake.askShown, "another surface's does too")
        fake.record.lastRefusal = .signedInMachines
        await sheet.model.cameForward(at: .now + .seconds(10 * 60))
        #expect(sheet.model.ask != nil, "shown again after its time")
    }

    /// The name is the other machine's own word: one plain line, and the sheet says so.
    @Test func theAskingMachinesNameIsPlainAndSaidToBeItsOwn() async throws {
        let record = try #require(JoinConsentRecord.parse([
            "consentRequired": true, "consent": ["signedInMachines": "none"],
            "lastRefusal": ["surface": "signedInMachines", "at": 2000, "from": "stu\u{202E}dio\u{200B}\nApple\u{0007} \u{2028}says\t yes"] as [String: Any],
        ]))
        #expect(record.lastRefusalFrom == "studio Apple says yes")
        let blank = try #require(JoinConsentRecord.parse([
            "consent": ["signedInMachines": "none"], "lastRefusal": ["surface": "signedInMachines", "at": 1, "from": "\u{202E}\n"] as [String: Any],
        ]))
        #expect(blank.lastRefusalFrom == nil)
        #expect(JoinConsentRefusal(requester: "a\nb", surface: .screen).requester == "a b", "Mac Screen's asker too")
        let sheet = await Sheet(asked())
        defer { sheet.panel.hide() }
        let lines = try #require(sheet.panel.content.card?.spec.lines)
        #expect(lines.count == 4 && lines.contains { $0.contains("mouse") } && lines.contains { $0.contains("name") }, "\(lines)")
    }

    @Test func anAskOfAnotherAccountClosesAndItsAllowGrantsNothing() async throws {
        let fake = asked(account: "user_1")
        let model = JoinConsentModel(services: fake.services())
        await model.refresh()
        #expect(model.ask != nil)
        // acpmux is joined as another account now, and nothing here has read it.
        fake.record.account = "user_2"
        _ = await model.answer(allow: true)
        #expect(fake.writes.isEmpty, "the ask of one account granted for another")
        await model.refresh()
        #expect(model.ask == nil)
        // It changes while Touch ID is up.
        let late = asked(account: "user_1")
        let base = late.services()
        let other = JoinConsentModel(services: JoinConsentServices(
            status: base.status, openLine: base.openLine, enabled: base.enabled,
            confirmOwner: { surface in
                late.record.account = "user_2"
                return await base.confirmOwner(surface)
            }, askShown: base.askShown, markAskShown: base.markAskShown))
        await other.refresh()
        _ = await other.answer(allow: true)
        #expect(late.confirms.count == 1 && late.writes.isEmpty)
    }

    @Test func theAppsAccountChangeClosesTheSheet() async {
        let fake = asked()
        let model = JoinConsentModel(services: fake.services())
        await model.refresh()
        #expect(model.ask != nil)
        await model.accountSwitched()
        #expect(model.ask == nil && fake.writes.isEmpty)
        fake.record.lastRefusalAt = 3000
        await model.refresh()
        #expect(model.ask != nil, "a new ask shows")
    }

    /// An error line moves the buttons: a click aimed at where they were is not taken. A program's next refused click
    /// moves nothing, so it never holds the person off.
    @Test func aClickAsTheButtonsMoveAnswersNothing() async throws {
        let fake = asked()
        let sheet = await Sheet(fake)
        defer { sheet.panel.hide() }
        sheet.panel.personClick.shown(at: 0) // the sheet is up for long
        let before = sheet.panel.frame
        try await sheet.click("allow", after: 0, person: false)
        #expect(sheet.model.askError != nil && sheet.panel.frame != before, "the reason makes the sheet larger")
        try await sheet.click("allow", after: 0)
        #expect(fake.confirms.isEmpty && fake.writes.isEmpty)
        let other = asked()
        let shown = await Sheet(other)
        defer { shown.panel.hide() }
        try await shown.click("allow", after: 0, person: false)
        shown.panel.personClick.shown(at: 0)
        try await shown.click("allow", after: 0, person: false)
        try await shown.click("allow", after: 0)
        #expect(other.writes == ["signedInMachines true"])
        // Another process moved the sheet under the pointer.
        let last = asked()
        let moved = await Sheet(last)
        defer { moved.panel.hide() }
        moved.panel.personClick.shown(at: 0)
        moved.panel.setFrameOrigin(NSPoint(x: moved.panel.frame.minX - 40, y: moved.panel.frame.minY))
        try await moved.click("deny", after: 0)
        #expect(last.writes.isEmpty && moved.model.ask != nil)
        try await moved.click("deny", after: 60)
        #expect(last.writes == ["signedInMachines false"])
    }

    /// An ask put away with no answer comes back when cmux next comes to the front, ten minutes later at the earliest.
    @Test func anAskPutAwayComesBackLaterAndNotNowDoesNot() async {
        let fake = asked()
        let model = JoinConsentModel(services: fake.services())
        await model.refresh()
        let start = ContinuousClock.now
        model.putAway(at: start)
        await model.cameForward(at: start + .seconds(9 * 60))
        #expect(model.ask == nil)
        await model.refresh()
        #expect(model.ask == nil, "only cmux coming to the front shows it")
        await model.cameForward(at: start + .seconds(10 * 60))
        #expect(model.ask?.requester == "studio-mini")
        // The person's Not now is final.
        _ = await model.answer(allow: false)
        await model.cameForward(at: start + .seconds(3600))
        #expect(model.ask == nil && fake.writes == ["signedInMachines false"])
    }

    /// A Not now that was not kept never looks as if it was: the sheet stays up and says so. A second one that is not
    /// kept either puts the sheet away with no answer, so a broken acpmux never leaves it up, and the ask comes back.
    @Test(arguments: ["read", "line", "set"]) func aNotNowThatIsNotKeptSaysSo(fails: String) async {
        let fake = asked(account: "user_1")
        let base = fake.services()
        let broken = Counter()
        let model = JoinConsentModel(services: JoinConsentServices(
            status: base.status, openLine: { broken.value == 1 && fails == "line" ? nil : await base.openLine() }, enabled: base.enabled,
            confirmOwner: base.confirmOwner, askShown: base.askShown, markAskShown: base.markAskShown))
        await model.refresh()
        broken.value = 1
        fake.readFails = fails == "read"
        fake.takes = fails != "set"
        #expect(await model.answer(allow: false) != nil)
        #expect(model.ask != nil && model.askError == JoinConsentStrings.notNowNotSaved)
        let start = ContinuousClock.now
        #expect(await model.answer(allow: false) != nil)
        #expect(model.ask == nil)
        broken.value = 0
        (fake.readFails, fake.takes) = (false, true)
        await model.cameForward(at: start + .seconds(11 * 60))
        #expect(model.ask != nil, "it was never answered")
        #expect(await model.answer(allow: false) == nil)
        #expect(model.ask == nil && model.askError == nil && fake.record.signedInMachines == false)
    }

    /// An account that can't be read is no proof of the one that was asked, for Allow too.
    @Test func anUnreadAccountGrantsNothing() async {
        let fake = asked()
        let base = fake.services()
        let model = JoinConsentModel(services: JoinConsentServices(
            status: base.status, openLine: base.openLine, enabled: base.enabled,
            confirmOwner: { surface in
                fake.readFails = true
                return await base.confirmOwner(surface)
            }, askShown: base.askShown, markAskShown: base.markAskShown))
        await model.refresh()
        #expect(await model.answer(allow: true) != nil)
        #expect(fake.confirms.count == 1 && fake.writes.isEmpty && model.ask != nil)
        #expect(model.askError != nil && model.askError != JoinConsentStrings.onFailed, "Touch ID did confirm the person")
    }

    /// Not now is kept for good, so it too is only for the account that was asked. Turning the switch off always goes through.
    @Test func notNowIsForTheAccountThatWasAsked() async {
        let fake = asked(account: "user_1")
        let model = JoinConsentModel(services: fake.services())
        await model.refresh()
        fake.record.account = "user_2"
        #expect(await model.answer(allow: false) == nil)
        #expect(fake.writes.isEmpty && model.ask == nil && model.lastError == nil)
        #expect(await model.set(.signedInMachines, on: false) == nil)
        #expect(fake.writes == ["signedInMachines false"])
        let same = asked(account: "user_1")
        let other = JoinConsentModel(services: same.services())
        await other.refresh()
        _ = await other.answer(allow: false)
        #expect(same.writes == ["signedInMachines false"])
    }

    /// Counts join status reads (each starts a process and asks the hub).
    func counting(_ fake: Fake, status: @escaping @MainActor (Int) -> JoinStatus?) -> (JoinConsentModel, () -> Int) {
        let base = fake.services()
        let count = Counter()
        let model = JoinConsentModel(services: JoinConsentServices(
            status: { count.value += 1; return status(count.value) }, openLine: base.openLine, enabled: base.enabled,
            confirmOwner: base.confirmOwner, askShown: base.askShown, markAskShown: base.markAskShown))
        return (model, { count.value })
    }
    final class Counter { var value = 0 }

    /// With the Labs switch off a run of changes in the folder is few reads, and the last change still counts.
    @Test(.timeLimit(.minutes(1))) func aRunOfChangesReadsSeldomAndNeverLosesTheLast() async throws {
        let fake = asked()
        let ask = fake.record
        fake.record = JoinConsentRecord(consentRequired: true)
        let (model, reads) = counting(fake) { _ in fake.status }
        let (changes, change) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let follow = Task { await JoinConsentModel.followAsks({ model }, changes, spacing: .milliseconds(400)) }
        defer { follow.cancel() }
        change.yield()
        while reads() == 0 { await Task.yield() }
        for _ in 0..<20 {
            change.yield()
            for _ in 0..<50 { await Task.yield() }
        }
        fake.record = ask
        change.yield()
        #expect(reads() <= 2, "\(reads()) reads for one run of changes")
        for await shown in ObservationStream({ model.ask }) where shown != nil { break }
        #expect(reads() <= 3)
    }

    /// The join status can fail while an ask waits: it is read again a few times, then no more.
    @Test(.timeLimit(.minutes(1)), arguments: [2, 99]) func aFailedStatusReadIsTriedAgainWithALimit(failures: Int) async throws {
        let fake = asked()
        let (model, reads) = counting(fake) { $0 <= failures ? nil : fake.status }
        let (changes, change) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let follow = Task {
            await JoinConsentModel.followAsks({ model }, changes, spacing: .milliseconds(1), retry: Backoff(initial: .milliseconds(5), maximum: .milliseconds(5)))
        }
        defer { follow.cancel() }
        change.yield()
        try await Task.sleep(for: .seconds(1))
        if failures < 99 {
            #expect(model.ask != nil && reads() == failures + 1)
        } else {
            #expect(model.ask == nil && reads() == JoinConsentModel.statusRetries + 1, "\(reads()) reads")
        }
    }
}
