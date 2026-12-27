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

    private func asked(from: String = "studio-mini", account: String? = nil) -> Fake {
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
        #expect(sheet.model.ask != nil, "a new one shows")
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
        #expect(lines.count == 3 && lines.contains { $0.contains("name") }, "\(lines)")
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

    /// Counts join status reads (each starts a process and asks the hub).
    private func counting(_ fake: Fake, status: @escaping @MainActor (Int) -> JoinStatus?) -> (JoinConsentModel, () -> Int) {
        let base = fake.services()
        let count = Counter()
        let model = JoinConsentModel(services: JoinConsentServices(
            status: { count.value += 1; return status(count.value) }, openLine: base.openLine, enabled: base.enabled,
            confirmOwner: base.confirmOwner, askShown: base.askShown, markAskShown: base.markAskShown))
        return (model, { count.value })
    }
    private final class Counter { var value = 0 }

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
