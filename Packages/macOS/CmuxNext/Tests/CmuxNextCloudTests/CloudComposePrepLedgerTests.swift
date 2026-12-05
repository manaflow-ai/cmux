@testable import CmuxNextCloud
import Foundation
import Testing

/// A Cloud compose's prep: copy then warm on the reserved machine once both the intent and the machine are known; a
/// Send adopts it only for the same folder and machine; release and another folder end it.
@MainActor @Suite struct CloudComposePrepLedgerTests {
    typealias Ledger = CloudComposePrepLedger<String>

    @MainActor final class Fake {
        var allowed = true
        var copies: [Ledger.Job] = []
        var warms: [(Ledger.Job, Ledger.Copied)] = []
        var cancelled: [String] = []
        var copyGate: CheckedContinuation<Void, Never>?
        var holdCopy = false
        var copyAnswer: Ledger.Copied? = .init(chat: "/root/app", trusted: true)
        var keys = 0
        var owner = "me"
        var changedSince = false
        var asked: [(String, UInt64)] = []

        func ledger() -> Ledger {
            Ledger(.init(
                allowed: { [unowned self] in allowed },
                owner: { [unowned self] in owner },
                copy: { [unowned self] job in
                    copies.append(job)
                    if holdCopy { await withCheckedContinuation { copyGate = $0 } }
                    return copyAnswer
                },
                warm: { [unowned self] job, copied, replace in
                    replace()
                    warms.append((job, copied))
                    let agent = job.intent.agent
                    return { [unowned self] in cancelled.append(agent) }
                },
                log: { _ in },
                clock: { 42 },
                changed: { [unowned self] folder, since in
                    asked.append((folder, since))
                    return changedSince
                }
            ), newKey: { [unowned self] in keys += 1; return "copy\(keys)" })
        }

        func releaseCopy() {
            copyGate?.resume()
            copyGate = nil
        }
    }

    private func intent(_ agent: String = "claude", key: String = "k1", folder: String = "/Users/me/app") -> Ledger.Intent {
        .init(composeKey: key, folder: folder, uploadRoot: folder, agent: agent)
    }

    @Test func copiesThenWarmsOnceTheMachineIsKnownAndTheSendAdoptsIt() async {
        let fake = Fake(), ledger = fake.ledger()
        ledger.prepare(intent())
        #expect(fake.copies.isEmpty) // no machine yet
        ledger.reserved("k1", machine: "vm1")
        let adopted = await ledger.adopt("k1", uploadRoot: "/Users/me/app", chat: "/Users/me/app", machine: "vm1")
        #expect(adopted == Ledger.Adopted(copyKey: "copy1", tabKey: "cloud-start-chat-copy1"))
        #expect(fake.copies.map(\.machine) == ["vm1"])
        #expect(fake.warms.map(\.0.intent.agent) == ["claude"])
        #expect(fake.warms.first?.1 == Ledger.Copied(chat: "/root/app", trusted: true))
        // Asked whether the folder changed since the copy began.
        #expect(fake.asked.map(\.0) == ["/Users/me/app"])
        #expect(fake.asked.map(\.1) == [42])
        // A taken prep leaves the ledger, and a retry of the same Send gets the same keys without asking again.
        #expect(await ledger.adopt("k1", uploadRoot: "/Users/me/app", chat: "/Users/me/app", machine: "vm1") == adopted)
        #expect(fake.asked.count == 1)
        // Another folder or machine on the same compose gets none; a release forgets it.
        #expect(await ledger.adopt("k1", uploadRoot: "/Users/me/web", chat: "/Users/me/web", machine: "vm1") == nil)
        ledger.release("k1")
        #expect(await ledger.adopt("k1", uploadRoot: "/Users/me/app", chat: "/Users/me/app", machine: "vm1") == nil)
    }

    @Test func aFolderChangedAfterTheCopyBeganIsCopiedAgainAtTheSend() async {
        let fake = Fake(), ledger = fake.ledger()
        fake.changedSince = true
        ledger.reserved("k1", machine: "vm1")
        ledger.prepare(intent())
        #expect(await ledger.adopt("k1", uploadRoot: "/Users/me/app", chat: "/Users/me/app", machine: "vm1") == nil)
        // Its warm agent, made for the old copy, ends.
        #expect(fake.cancelled == ["claude"])
    }

    @Test func anotherAccountAdoptsNothing() async {
        let fake = Fake(), ledger = fake.ledger()
        ledger.reserved("k1", machine: "vm1")
        ledger.prepare(intent())
        fake.owner = "someone else"
        #expect(await ledger.adopt("k1", uploadRoot: "/Users/me/app", chat: "/Users/me/app", machine: "vm1") == nil)
    }

    @Test func aSendOfAnotherFolderOrMachineAdoptsNothing() async {
        let fake = Fake(), ledger = fake.ledger()
        ledger.reserved("k1", machine: "vm1")
        ledger.prepare(intent())
        #expect(await ledger.adopt("k1", uploadRoot: "/Users/me/other", chat: "/Users/me/other", machine: "vm1") == nil)
        #expect(await ledger.adopt("k1", uploadRoot: "/Users/me/app", chat: "/Users/me/app", machine: "vm2") == nil)
        #expect(await ledger.adopt("k2", uploadRoot: "/Users/me/app", chat: "/Users/me/app", machine: "vm1") == nil)
    }

    /// Waits for the prep's first warm, without taking the prep as a Send would.
    private func settle(_ fake: Fake) async {
        for _ in 0..<10_000 where fake.warms.isEmpty { await Task.yield() }
        #expect(!fake.warms.isEmpty)
    }

    @Test func anotherAgentRewarmsOnTheSameCopyAndEndsTheFirstPrewarm() async {
        let fake = Fake(), ledger = fake.ledger()
        ledger.reserved("k1", machine: "vm1")
        ledger.prepare(intent("claude"))
        await settle(fake)
        ledger.prepare(intent("codex"))
        let adopted = await ledger.adopt("k1", uploadRoot: "/Users/me/app", chat: "/Users/me/app", machine: "vm1")
        #expect(adopted?.copyKey == "copy1")
        #expect(fake.copies.count == 1)
        #expect(fake.warms.map(\.0.intent.agent) == ["claude", "codex"])
        #expect(fake.cancelled == ["claude"])
    }

    @Test func theSameIntentAgainChangesNothing() async {
        let fake = Fake(), ledger = fake.ledger()
        ledger.reserved("k1", machine: "vm1")
        ledger.prepare(intent("codex"))
        await settle(fake)
        ledger.prepare(intent("codex"))
        _ = await ledger.adopt("k1", uploadRoot: "/Users/me/app", chat: "/Users/me/app", machine: "vm1")
        #expect(fake.copies.count == 1)
        #expect(fake.warms.count == 1)
    }

    @Test func anotherFolderCopiesAgainUnderANewKey() async {
        let fake = Fake(), ledger = fake.ledger()
        ledger.reserved("k1", machine: "vm1")
        ledger.prepare(intent(folder: "/Users/me/app"))
        await settle(fake)
        ledger.prepare(intent(folder: "/Users/me/web"))
        let adopted = await ledger.adopt("k1", uploadRoot: "/Users/me/web", chat: "/Users/me/web", machine: "vm1")
        #expect(adopted?.copyKey == "copy2")
        #expect(fake.cancelled == ["claude"])
    }

    @Test func releaseEndsThePrepAndASendAfterItAdoptsNothing() async {
        let fake = Fake(), ledger = fake.ledger()
        ledger.reserved("k1", machine: "vm1")
        ledger.prepare(intent())
        await settle(fake)
        ledger.release("k1")
        #expect(fake.cancelled == ["claude"])
        #expect(await ledger.adopt("k1", uploadRoot: "/Users/me/app", chat: "/Users/me/app", machine: "vm1") == nil)
        // A later intent waits for a new reserve.
        ledger.prepare(intent())
        #expect(fake.copies.count == 1)
    }

    @Test func aReleaseDuringTheCopyWarmsNothing() async {
        let fake = Fake(), ledger = fake.ledger()
        fake.holdCopy = true
        ledger.reserved("k1", machine: "vm1")
        ledger.prepare(intent())
        while fake.copyGate == nil { await Task.yield() }
        ledger.release("k1")
        fake.releaseCopy()
        for _ in 0..<20 { await Task.yield() }
        #expect(fake.warms.isEmpty)
    }

    @Test func aFailedCopyWarmsNothingAndIsNotAdopted() async {
        let fake = Fake(), ledger = fake.ledger()
        fake.copyAnswer = nil
        ledger.reserved("k1", machine: "vm1")
        ledger.prepare(intent())
        #expect(await ledger.adopt("k1", uploadRoot: "/Users/me/app", chat: "/Users/me/app", machine: "vm1") == nil)
        #expect(fake.warms.isEmpty)
    }

    @Test func aPrepThatIsNotAllowedIsIgnored() async {
        let fake = Fake(), ledger = fake.ledger()
        fake.allowed = false
        ledger.reserved("k1", machine: "vm1")
        ledger.prepare(intent())
        #expect(await ledger.adopt("k1", uploadRoot: "/Users/me/app", chat: "/Users/me/app", machine: "vm1") == nil)
        #expect(fake.copies.isEmpty)
    }
}
