import AppKit
@testable import CmuxNextServer
import CmuxNextSettings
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
        /// Reads of acpmux, and how many of the next ones fail.
        var reads = 0
        var failing = 0

        func model(pace: ClosedRange<Duration> = ReadGrantAskModel.pace) -> ReadGrantAskModel {
            let model = ReadGrantAskModel(services: ReadGrantAskServices(
                asks: { [unowned self] in
                    reads += 1
                    guard failing > 0 else { return asks }
                    failing -= 1
                    return nil
                },
                answer: { [unowned self] id, allow in
                    answers.append((id, allow))
                    if takes { asks?.removeAll { $0.id == id } }
                    return takes
                },
                confirmOwner: { [unowned self] _ in
                    confirms += 1
                    return confirm
                }), pace: pace)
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

    /// acpmux can be starting when the folder changes: the question still shows, and a dead one is not asked for ever.
    @Test func aReadAcpmuxDidNotAnswerIsTriedAgainAndEnds() async {
        let fake = Fake()
        fake.asks = [Self.read("a", at: 10)]
        fake.failing = 2
        let model = fake.model()
        await model.refresh()
        #expect(model.ask?.id == "a")
        #expect(fake.reads == 3)
        fake.failing = 100
        await model.refresh()
        #expect((4...12).contains(fake.reads), "\(fake.reads) reads")
        #expect(model.ask?.id == "a", "a read that failed hides no question")
    }

    /// acpmux can need longer to start than the first reads take: while a question waits in its file, the app goes on
    /// asking, slower each time, until acpmux answers. With no question there, it stops.
    @Test func aQuestionWaitsForASlowAcpmux() async throws {
        for waits in [true, false] {
            let fake = Fake()
            fake.asks = [Self.read("a", at: 10)]
            fake.failing = 12
            let model = fake.model(pace: .microseconds(100)...(.microseconds(200)))
            let (changes, change) = AsyncStream.makeStream(of: Void.self)
            model.follow({ changes }, waits: { waits })
            change.yield()
            let deadline = ContinuousClock.now + .seconds(waits ? 20 : 1)
            while model.ask == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            #expect((model.ask?.id == "a") == waits)
            #expect(waits ? fake.reads == 13 : fake.reads == ReadGrantAskModel.readAttempts, "\(fake.reads) reads")
            model.following = nil
        }
    }

    /// The person comes back to cmux: a question no read has shown yet shows then.
    @Test func comingBackToTheAppReadsTheQuestions() async throws {
        let fake = Fake()
        let model = fake.model()
        fake.asks = [Self.read("a", at: 10)]
        model.personCameBack()
        let deadline = ContinuousClock.now + .seconds(5)
        while model.ask == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.ask?.id == "a")
    }

    /// `~` alone says little: the home folder shows by its full path, in the prompt too.
    @Test func theHomeFolderShowsItsFullPath() throws {
        let home = NSHomeDirectory()
        for folder in [home, home + "/"] {
            let ask = try #require(ReadGrantAsk.parse(["id": "t1", "kind": "trust", "machine": "", "action": "trust", "folder": folder, "at": 5]))
            #expect(ReadGrantAskStrings.lines(ask).first == ReadGrantAskStrings.plain(folder))
            #expect(ReadGrantAskStrings.confirm(ask).contains(ReadGrantAskStrings.plain(home)))
        }
        #expect(ReadGrantAskStrings.shown(home + "/Projects") == "~/Projects")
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
        fake.confirm = .failed
        #expect(await model.answer(allow: true) == JoinConsentStrings.confirmFailed)
        fake.confirm = .unavailable
        #expect(await model.answer(allow: true) == ReadGrantAskStrings.confirmUnavailable)
        #expect(fake.answers.isEmpty)
        fake.confirm = .confirmed
        #expect(await model.answer(allow: true) == nil)
        #expect(fake.answers.map(\.0) == ["a"])
        #expect(fake.answers.map(\.1) == [true])
        #expect(fake.confirms == 4)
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

    /// As on the join consent sheet: a press that is no click says why, and Touch ID or the password allows.
    @Test(arguments: ["press", "space"]) func aPersonWithNoClickCanAllowWithTouchID(press: String) async throws {
        let fake = Fake()
        fake.asks = [Self.read("a", at: 10)]
        let model = fake.model()
        var clock = ContinuousClock.now
        model.ownerPause = OwnerQuestionPause(now: { clock })
        await model.refresh()
        let panel = ReadGrantAskPanel(model: model)
        model.redraw = { [weak panel] in panel?.content.rebuild() }
        panel.setShown(true)
        defer { panel.hide() }
        #expect(panel.content.card?.buttonView("owner") == nil)
        let allow = try #require(panel.content.card?.buttonView("allow"))
        if press == "press" {
            _ = allow.accessibilityPerformPress()
        } else {
            allow.keyDown(with: try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
                windowNumber: panel.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)))
        }
        for _ in 0..<50 { await Task.yield() }
        #expect(model.askError == JoinConsentStrings.personOnly && fake.answers.isEmpty && fake.confirms == 0)
        let owner = try #require(panel.content.card?.buttonView("owner"))
        fake.confirm = .cancelled
        _ = owner.accessibilityPerformPress() // AppKit's own answer is false here although it presses; the question below proves the press
        for _ in 0..<1000 where fake.confirms == 0 || model.writing { await Task.yield() }
        #expect(fake.confirms == 1 && fake.answers.isEmpty && model.ask != nil, "a cancelled question allows nothing")
        fake.confirm = .confirmed
        _ = try #require(panel.content.card?.buttonView("owner")).accessibilityPerformPress()
        for _ in 0..<200 { await Task.yield() }
        #expect(fake.confirms == 1 && fake.answers.isEmpty && model.askError == JoinConsentStrings.confirmWaits(OwnerQuestionPause.first), "asked again at once")
        clock += OwnerQuestionPause.first
        _ = try #require(panel.content.card?.buttonView("owner")).accessibilityPerformPress()
        for _ in 0..<1000 where model.ask != nil { await Task.yield() }
        #expect(fake.answers.map(\.1) == [true])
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
        #expect(yields.value >= 1, "no initial snapshot")

        // Unrelated files in the same consent folder (refusal.json, grantor-ask.json), written and replaced one
        // after the other, each long enough apart to be a wake of its own.
        for (index, name) in ["refusal.json", "grantor-ask.json", "refusal.json", "grantor-ask.json"].enumerated() {
            try Data("{\"at\":\(index)}".utf8).write(to: folder.appending(path: name), options: .atomic)
            try await Task.sleep(for: .milliseconds(250))
        }

        // One wake more than the file's own changes does no harm (a late event of the first write); one for each
        // unrelated write does.
        let before = yields.value
        #expect(before <= 2, "unrelated writes cause read_grants_get wakeups: \(before)")

        // The watched file itself always wakes it.
        let watchedTmp = folder.appending(path: ".read-grants.json.tmp")
        try Data("{\"asks\":[1]}".utf8).write(to: watchedTmp)
        _ = try FileManager.default.replaceItemAt(watched, withItemAt: watchedTmp)

        let updateDeadline = ContinuousClock.now + .seconds(5)
        while yields.value <= before, ContinuousClock.now < updateDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(yields.value > before, "a change of the watched file was missed")
    }
}
