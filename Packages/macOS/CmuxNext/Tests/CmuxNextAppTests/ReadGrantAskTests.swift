import AppKit
@testable import CmuxNextServer
import Foundation
import Testing

/// The read grant card: acpmux's oldest pending ask shows; Allow needs the device owner before anything is
/// sent; Not now sends a deny and never shows that ask again; a key or program press of Allow sends nothing.
/// Always Allow This Folder and Allow All Reads send their scope; Settings' list follows the grants and Remove revokes.
@MainActor @Suite(.serialized) struct ReadGrantAskTests {
    @MainActor final class Fake {
        var asks: [ReadGrantAsk]? = []
        var answers: [(String, Bool)] = []
        var scopes: [ReadGrantScope] = []
        var grants: [ReadGrantEntry] = []
        var allowsAll = false
        var revoked: [String] = []
        var reasons: [ReadGrantScope] = []
        var takes = true
        var confirm: JoinConsentConfirm = .confirmed
        var confirms = 0
        var shown: [Bool] = []

        func model() -> ReadGrantAskModel {
            let model = ReadGrantAskModel(services: ReadGrantAskServices(
                read: { [unowned self] in asks.map { ReadGrantsRead(asks: $0, grants: grants, allowsAll: allowsAll) } },
                answer: { [unowned self] id, allow, scope in
                    answers.append((id, allow))
                    scopes.append(scope)
                    if takes { asks?.removeAll { $0.id == id } }
                    return takes
                },
                revoke: { [unowned self] id in
                    revoked.append(id)
                    grants.removeAll { $0.id == id }
                    return takes
                },
                confirmOwner: { [unowned self] _, scope in
                    confirms += 1
                    reasons.append(scope)
                    return confirm
                }))
            model.present = { [unowned self] in shown.append($0) }
            return model
        }
    }

    static func read(_ id: String, at: Double, folder: String = "/Users/p/Projects/app") -> ReadGrantAsk {
        ReadGrantAsk(id: id, kind: .read, machine: "vm-1", name: "cloud-a", action: "read", folder: folder, at: at)
    }

    @Test func parsesAcpmuxAsksAndSkipsWhatIsNotOne() {
        let ask = ReadGrantAsk.parse(["id": "a1", "kind": "owner", "machine": "vm-1", "action": "exec", "folder": "/Users/p/.ssh",
                                      "paths": ["/Users/p/.ssh/id_ed25519"], "at": 12])
        #expect(ask == ReadGrantAsk(id: "a1", kind: .owner, machine: "vm-1", name: nil, action: "exec", folder: "/Users/p/.ssh",
                                    paths: ["/Users/p/.ssh/id_ed25519"], at: 12))
        #expect(ask?.who == "vm-1")
        #expect(ReadGrantAsk.parse(["id": "a1", "kind": "write", "machine": "vm-1", "action": "x", "folder": "/"]) == nil)
        #expect(ReadGrantAsk.parse(["kind": "read"]) == nil)
    }

    @Test func showsTheOldestAskAndHidesWhenNoneIsLeft() async {
        let fake = Fake()
        fake.asks = [Self.read("b", at: 20), Self.read("a", at: 10)]
        let model = fake.model()
        await model.refresh()
        #expect(model.ask?.id == "a")
        #expect(fake.shown.last == true)
        #expect(ReadGrantAskStrings.title(model.ask!).contains("cloud-a"))
        #expect(ReadGrantAskStrings.lines(model.ask!).first == "/Users/p/Projects/app")
        fake.asks = []
        await model.refresh()
        #expect(model.ask == nil)
        #expect(fake.shown.last == false)
    }

    @Test func allowConfirmsTheOwnerFirstAndSendsNothingWhenCancelled() async {
        let fake = Fake()
        fake.asks = [Self.read("a", at: 10)]
        let model = fake.model()
        await model.refresh()
        fake.confirm = .cancelled
        #expect(await model.answer(allow: true) == ReadGrantAskStrings.confirmCancelled)
        #expect(fake.answers.isEmpty)
        #expect(model.ask?.id == "a")
        fake.confirm = .unavailable
        #expect(await model.answer(allow: true) == ReadGrantAskStrings.confirmUnavailable)
        #expect(fake.answers.isEmpty)
        fake.confirm = .confirmed
        #expect(await model.answer(allow: true) == nil)
        #expect(fake.answers.map(\.0) == ["a"])
        #expect(fake.answers.map(\.1) == [true])
        #expect(fake.confirms == 3)
        #expect(model.ask == nil)
    }

    @Test func notNowDeniesWithoutTheOwnerAndNeverShowsThatAskAgain() async {
        let fake = Fake()
        fake.asks = [Self.read("a", at: 10), Self.read("b", at: 20)]
        fake.takes = false
        let model = fake.model()
        await model.refresh()
        #expect(await model.answer(allow: false) == ReadGrantAskStrings.notTaken)
        #expect(model.ask?.id == "a")
        fake.takes = true
        #expect(await model.answer(allow: false) == nil)
        #expect(fake.confirms == 0)
        #expect(model.ask?.id == "b")
    }

    /// Leo 2026-12-13: "i also want it to be screenshot/screen-recordable": the card keeps the default sharing
    /// type, so a screenshot or a recording shows it; Allow still takes only the person's click.
    @Test func cardShowsInScreenshotsAndRecordings() async {
        let fake = Fake()
        fake.asks = [Self.read("a", at: 10)]
        let model = fake.model()
        await model.refresh()
        let panel = ReadGrantAskPanel(model: model)
        #expect(panel.sharingType != .none)
    }

    @Test func allowPressedByAnythingButThePersonsClickSendsNothing() async {
        let fake = Fake()
        fake.asks = [Self.read("a", at: 10)]
        let model = fake.model()
        await model.refresh()
        let panel = ReadGrantAskPanel(model: model)
        panel.isPersonEvent = { _ in false }
        panel.allowActionPressed()
        await Task.yield()
        await Task.yield()
        #expect(model.askError == JoinConsentStrings.personOnly)
        #expect(fake.answers.isEmpty)
        #expect(fake.confirms == 0)
    }

    @Test func allowAllReadsSendsTheAllScopeOnlyWhereAcpmuxTakesIt() async {
        let fake = Fake()
        fake.asks = [Self.read("a", at: 10)]
        let model = fake.model()
        await model.refresh()
        #expect(model.allowsAll == false)
        #expect(!ReadGrantAskStrings.lines(model.ask!).joined().contains(ReadGrantAskStrings.allowAll))
        fake.allowsAll = true
        await model.refresh()
        #expect(model.allowsAll)
        #expect(ReadGrantAskStrings.lines(model.ask!, allowsAll: true).joined().contains(ReadGrantAskStrings.allowAll))
        #expect(await model.answer(allow: true, scope: .all) == nil)
        #expect(fake.scopes == [.all])
        #expect(fake.reasons == [.all])
        fake.asks = [Self.read("b", at: 20)]
        await model.refresh()
        #expect(await model.answer(allow: true) == nil)
        #expect(fake.scopes == [.all, .folder])
    }

    @Test func theGrantsListFollowsAcpmuxAndRemoveRevokes() async {
        let fake = Fake()
        fake.grants = [ReadGrantEntry(id: "g1", machine: "vm-1", name: "cloud-a", folder: "/Users/p/Projects/app", all: false),
                       ReadGrantEntry(id: "g2", machine: "vm-2", name: nil, folder: "/", all: true)]
        let model = fake.model()
        await model.refresh()
        #expect(model.grants.map(\.id) == ["g1", "g2"])
        #expect(model.grants.map(\.who) == ["cloud-a", "vm-2"])
        #expect(await model.revoke("g1"))
        #expect(fake.revoked == ["g1"])
        #expect(model.grants.map(\.id) == ["g2"])
        #expect(fake.confirms == 0)
        #expect(ReadGrantEntry.parse(["id": "g3", "machine": "vm-3", "folder": "/", "all": true])?.all == true)
        #expect(ReadGrantEntry.parse(["id": "g3", "machine": "vm-3", "folder": "/x"])?.all == false)
        #expect(ReadGrantEntry.parse(["id": "g3"]) == nil)
    }
}
