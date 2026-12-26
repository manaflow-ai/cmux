import AppKit
@testable import CmuxNextServer
import Foundation
import Testing

/// The read grant card: acpmux's oldest pending ask shows; Allow needs the device owner before anything is
/// sent; Not now sends a deny and never shows that ask again; a key or program press of Allow sends nothing.
@MainActor @Suite(.serialized) struct ReadGrantAskTests {
    /// The card's panel asks the app whether it is active: a test process has no `NSApp` until it is made.
    init() { _ = NSApplication.shared }

    @MainActor final class Fake {
        var asks: [ReadGrantAsk]? = []
        var answers: [(String, Bool)] = []
        var takes = true
        var confirm: JoinConsentConfirm = .confirmed
        var confirms = 0
        var shown: [Bool] = []

        func model() -> ReadGrantAskModel {
            let model = ReadGrantAskModel(services: ReadGrantAskServices(
                asks: { [unowned self] in asks },
                answer: { [unowned self] id, allow in
                    answers.append((id, allow))
                    if takes { asks?.removeAll { $0.id == id } }
                    return takes
                },
                confirmOwner: { [unowned self] _ in
                    confirms += 1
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

    /// Trust pressed in the app on another computer: the card names the folder, never the other
    /// computer (its name is not proven), and Allow asks for this Mac's owner first.
    @Test func aTrustAskNamesTheFolderAndConfirmsAsTrust() async throws {
        let ask = try #require(ReadGrantAsk.parse(["id": "t1", "kind": "trust", "machine": "", "action": "trust",
                                                   "folder": "/Users/p/Projects/app", "at": 5]))
        #expect(ask.kind == .trust)
        #expect(ReadGrantAskStrings.title(ask).contains("another computer"))
        #expect(ReadGrantAskStrings.lines(ask).first == "/Users/p/Projects/app")
        #expect(ReadGrantAskStrings.confirm(ask) != ReadGrantAskStrings.confirmReason)
        let fake = Fake()
        fake.asks = [ask]
        let model = fake.model()
        await model.refresh()
        fake.confirm = .cancelled
        #expect(await model.answer(allow: true) == ReadGrantAskStrings.confirmCancelled)
        #expect(fake.answers.isEmpty)
        fake.confirm = .confirmed
        #expect(await model.answer(allow: true) == nil)
        #expect(fake.answers.map(\.0) == ["t1"])
    }

    /// A folder's name is another program's text: it draws as one line that reads as it is, on the card and
    /// in the Touch ID prompt, which names the folder.
    @Test func aFolderNameCannotPassForAnother() throws {
        let folder = "/Users/p/safe\nTrusted by you \u{202E}gpj\u{200B}"
        let ask = try #require(ReadGrantAsk.parse(["id": "t1", "kind": "trust", "machine": "", "action": "trust", "folder": folder, "at": 5]))
        let clean = "/Users/p/safe\\u{A}Trusted by you \\u{202E}gpj\\u{200B}"
        #expect(ReadGrantAskStrings.lines(ask).first == clean)
        #expect(ReadGrantAskStrings.confirm(ask) == "let agents work in " + clean)
        #expect(ask.folder == folder, "the answer is about the folder itself")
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

    @Test func consentWatchIgnoresUnrelatedFilesInConsentFolder() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cn-read-grants-watch-\(UUID().uuidString)")
        let folder = root.appending(path: "machine-consent")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let watched = folder.appending(path: "read-grants.json")
        try Data("{}".utf8).write(to: watched)

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func inc() { lock.lock(); n += 1; lock.unlock() }
            var value: Int { lock.lock(); defer { lock.unlock() }; return n }
        }
        let yields = Counter()
        let stream = await MachineConsentChanges(folder: folder, files: ["read-grants.json"]).events()
        let watching = Task {
            for await _ in stream { yields.inc() }
        }
        defer { watching.cancel() }

        let initialDeadline = ContinuousClock.now + .seconds(5)
        while yields.value == 0, ContinuousClock.now < initialDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(yields.value == 1, "initial armed snapshot yields once")

        // Write and replace unrelated files in the same consent folder (e.g. refusal.json, grantor-ask.json).
        let refusal = folder.appending(path: "refusal.json")
        try Data("{\"at\":1}".utf8).write(to: refusal)
        let refusalTmp = folder.appending(path: ".refusal.json.tmp")
        try Data("{\"at\":2}".utf8).write(to: refusalTmp)
        _ = try FileManager.default.replaceItemAt(refusal, withItemAt: refusalTmp)
        try Data("{\"at\":3}".utf8).write(to: folder.appending(path: "grantor-ask.json"))

        // Now modify the watched file itself; only this should trigger a yield (yields == 2).
        let watchedTmp = folder.appending(path: ".read-grants.json.tmp")
        try Data("{\"asks\":[1]}".utf8).write(to: watchedTmp)
        _ = try FileManager.default.replaceItemAt(watched, withItemAt: watchedTmp)

        let updateDeadline = ContinuousClock.now + .seconds(5)
        while yields.value < 2, ContinuousClock.now < updateDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(yields.value == 2, "unrelated writes should not cause spurious read_grants_get wakeups")
    }
}
