@testable import CmuxNextServer
import Foundation
import Testing

/// The read of a change in acpmux's folder is under way (``JoinConsentAskSafetyTests/changesThatKeepComingEndTheWriteAnyway()``).
private enum Change { @TaskLocal static var reading = false }

/// Not now and Escape on the sheet: what closes it, what it says, and what brings it back.
extension JoinConsentAskSafetyTests {
    /// Put away is for the account that was asked.
    @Test func anotherAccountsAskShowsAfterOneIsPutAway() async {
        let fake = asked(account: "user_1")
        let model = JoinConsentModel(services: fake.services())
        await model.refresh()
        model.putAway()
        fake.record.account = "user_2"
        fake.record.lastRefusalAt = 3000
        await model.refresh()
        #expect(model.ask?.account == "user_2")
    }

    /// Not now is still being kept: Escape closes the sheet, and the answer that lands later counts.
    @Test func escapeClosesTheSheetWhileNotNowIsKept() async {
        let fake = asked()
        let sheet = await Sheet(fake)
        defer { sheet.panel.hide() }
        let start = ContinuousClock.now
        let hidden = Counter()
        fake.beforeWrite = { [weak sheet] in
            sheet?.panel.content.card?.cancelOperation(nil)
            for _ in 0..<200 { await Task.yield() }
            hidden.value = sheet?.model.ask == nil ? 1 : 0
        }
        #expect(await sheet.model.answer(allow: false) == nil)
        #expect(hidden.value == 1, "Escape did nothing during the write")
        #expect(fake.writes == ["signedInMachines false"] && sheet.model.lastError == nil)
        await sheet.model.cameForward(at: start + .seconds(3600))
        #expect(sheet.model.ask == nil, "an answer that was kept is final")
        // Allow's grant is never left to land behind a closed sheet.
        let other = asked()
        let granting = await Sheet(other)
        defer { granting.panel.hide() }
        other.beforeWrite = { [weak granting] in
            granting?.panel.content.card?.cancelOperation(nil)
            for _ in 0..<200 { await Task.yield() }
            hidden.value = granting?.model.ask == nil ? 1 : 0
        }
        #expect(await granting.model.answer(allow: true) == nil)
        #expect(hidden.value == 0)
    }

    private final class Held { weak var model: JoinConsentModel?; var said: String? }

    /// A Not now that is not kept says so before the reads after it, which can take long.
    @Test func theErrorOfANotNowWaitsForNoRead() async {
        let fake = asked()
        fake.takes = false
        let held = Held()
        let (model, reads) = counting(fake) { read in
            if read == 2 { held.said = held.model?.askError }
            return fake.status
        }
        held.model = model
        await model.refresh()
        #expect(await model.answer(allow: false) != nil)
        #expect(reads() == 2 && held.said == JoinConsentStrings.notNowNotSaved)
    }

    /// Whatever the sheet says between two of them, the second Not now that is not kept puts it away.
    @Test func aRefusedAllowBetweenTwoFailedNotNowsChangesNothing() async {
        let fake = asked()
        fake.takes = false
        let model = JoinConsentModel(services: fake.services())
        await model.refresh()
        _ = await model.answer(allow: false)
        model.allowRefused(why: "a test")
        #expect(model.askError == JoinConsentStrings.personOnly)
        _ = await model.answer(allow: false)
        #expect(model.ask == nil)
    }

    /// Changes that never stop coming in acpmux's folder hold no answer up.
    @Test(.timeLimit(.minutes(1))) func changesThatKeepComingEndTheWriteAnyway() async {
        let fake = asked()
        let base = fake.services()
        let held = Held(), reads = Counter()
        let model = JoinConsentModel(services: JoinConsentServices(
            status: {
                // A change lands during each read of the write, which takes a moment. Its own read brings none.
                if !Change.reading {
                    reads.value += 1
                    if reads.value < 200, let model = held.model, model.writing {
                        Task { await Change.$reading.withValue(true) { await model.refresh() } }
                    }
                }
                for _ in 0..<5 { await Task.yield() }
                return fake.status
            }, openLine: base.openLine, enabled: base.enabled, confirmOwner: base.confirmOwner, askShown: base.askShown, markAskShown: base.markAskShown))
        held.model = model
        await model.refresh()
        #expect(await model.answer(allow: false) == nil)
        #expect(reads.value < 10, "\(reads.value) reads before the answer ended")
        #expect(!model.writing && model.ask == nil)
    }
}
