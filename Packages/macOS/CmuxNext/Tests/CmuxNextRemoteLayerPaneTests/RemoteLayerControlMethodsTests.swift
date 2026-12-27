import CmuxNextControl
@testable import CmuxNextRemoteLayerPane
import CmuxNextSettings
import Darwin
import Foundation
import Testing

/// `remoteLayer.open`'s admission (PROTOCOL.md, "Which helpers cmux shows"): a helper the person added, or a new build
/// of one built on this Mac (which opens in Preview), opens with no card; other signed code waits for the person's
/// answer on the card; unsigned code never opens and asks nothing.
@MainActor @Suite(.serialized)
struct RemoteLayerControlMethodsTests {
    static let signed = RemoteLayerHelperApprovalTests.signed

    /// The requests the card showed; each is answered `answer` at once (nil: left waiting).
    final class Card {
        var shown: [RemoteLayerApprovalRequest] = []

        init(_ panes: RemoteLayerPanes, answer: RemoteLayerApprovalAnswer?) {
            panes.prompt.present = { [weak self, weak prompt = panes.prompt] request in
                guard let request else { return }
                self?.shown.append(request)
                if let answer { prompt?.answer(answer) }
            }
        }
    }

    @Test func aNewBuildOfAHelperBuiltHereOpensWithNoCard() async throws {
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        var earlier = try RemoteLayerCode.file(Self.signed).get().signer
        earlier.cdhash = String(repeating: "0", count: 40)
        earlier.cdhashes = [earlier.cdhash]
        _ = await approvals.add(earlier, name: "sleep")
        let panes = RemoteLayerPanes(approvals: approvals)
        let card = Card(panes, answer: nil)
        let refusal = await RemoteLayerControlMethods.admit(.launch(path: Self.signed, arguments: []), panes: panes, asker: nil)
        #expect(refusal == nil)
        #expect(card.shown.isEmpty)
        // The launcher then starts it in Preview: the person's input does not reach it until they use it.
        #expect(try RemoteLayerHelperLauncher.admit(RemoteLayerCode.file(Self.signed), approvals: approvals) != nil)
    }

    @Test func anAddedHelperOpensWithNoCard() async throws {
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        _ = try await approvals.add(RemoteLayerCode.file(Self.signed).get().signer, name: "sleep")
        let panes = RemoteLayerPanes(approvals: approvals)
        let card = Card(panes, answer: nil)
        #expect(await RemoteLayerControlMethods.admit(.launch(path: Self.signed, arguments: []), panes: panes, asker: nil) == nil)
        #expect(card.shown.isEmpty)
    }

    @Test func codeThePersonHasNotAddedWaitsForTheirAnswer() async throws {
        let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        let card = Card(panes, answer: .declined)
        let refusal = await RemoteLayerControlMethods.admit(.launch(path: Self.signed, arguments: []), panes: panes, asker: nil)
        #expect(refusal?["code"] as? String == "declined")
        #expect(card.shown.map(\.requester) == [.outsideCmux("an unknown program")])
        #expect(card.shown.first?.changed == false)
    }

    @Test func addedOnTheCardItOpens() async throws {
        let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        let card = Card(panes, answer: .added)
        #expect(await RemoteLayerControlMethods.admit(.launch(path: Self.signed, arguments: []), panes: panes, asker: nil) == nil)
        #expect(card.shown.count == 1)
        #expect(await panes.check(path: Self.signed).isAdded)
    }

    @Test func unsignedCodeNeverOpensAndAsksNothing() async throws {
        let script = try RemoteLayerHelperApprovalTests.scratch("helper.sh", Data("#!/bin/sh\nexit 0\n".utf8))
        let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        let card = Card(panes, answer: .added)
        let refusal = await RemoteLayerControlMethods.admit(.launch(path: script, arguments: []), panes: panes, asker: nil)
        #expect(refusal?["code"] as? String == "not_signed")
        #expect(card.shown.isEmpty)
    }

    private final class NoActions: ControlActionExecutor {
        func performAction(_ request: ControlActionRequest) -> ControlActionOutcome { .ran }
    }

    /// The tabs `remoteLayer.open` opened, by the pane each call named.
    private final class Opens {
        var panes: [String] = []
    }

    /// An open whose tab has no place (a `pane` no workspace has) is refused before the card, and the person is never
    /// asked about a helper whose tab would then fail to open. Opens into workspaces made in the background each asked,
    /// each Add went through, and each tab then failed with `no pane` (2026-12-16).
    @Test func anOpenWithNoPlaceForItsTabAsksNothing() async throws {
        let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        let card = Card(panes, answer: .added)
        let opens = Opens()
        let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                   executor: NoActions(), configuration: .init(requestDeadline: .seconds(30)))
        router.register(RemoteLayerControlMethods.make(panes, appBundle: URL(filePath: "/nonexistent.app"), caller: { _ in nil },
                                                       target: { params in
                                                           params["pane"] as? String == "nowhere" ? ["error": "no pane nowhere", "code": "not_found"] : nil
                                                       },
                                                       open: { params, _ in
                                                           opens.panes.append(params["pane"] as? String ?? "")
                                                           return ["tab": "t"]
                                                       }))
        let nowhere = ControlRequest(id: "1", method: "remoteLayer.open", params: ["path": .string(Self.signed), "pane": "nowhere"])
        guard case .failure(let error) = await router.handle(nowhere) else {
            Issue.record("an open with no place for its tab went through")
            return
        }
        #expect(error.code == "not_found")
        #expect(card.shown.isEmpty)
        #expect(opens.panes.isEmpty)
        #expect(await !panes.check(path: Self.signed).isAdded)

        // A pane that is there: the card asks, and on Add the tab opens in it.
        let here = ControlRequest(id: "2", method: "remoteLayer.open", params: ["path": .string(Self.signed), "pane": "here"])
        guard case .success = await router.handle(here) else {
            Issue.record("an open into a pane that is there was refused")
            return
        }
        #expect(card.shown.count == 1)
        #expect(opens.panes == ["here"])
    }

    /// A refusal is a control error, so `cmux helper` exits non-zero and MCP fails the call; a plain reply is not.
    @Test func aRefusalIsAControlErrorWithItsCode() throws {
        #expect(throws: ControlError.self) { try RemoteLayerControlMethods.answer(["error": "the person did not add /x", "code": "declined"]) }
        do {
            _ = try RemoteLayerControlMethods.answer(["error": "the person did not add /x", "code": "declined"])
        } catch let error as ControlError {
            #expect(error.code == "declined")
        }
        #expect(try RemoteLayerControlMethods.answer(["tab": "k"]) == .object(["tab": .string("k")]))
    }

    /// A pane's state is a reply, not a refusal. It once carried the helper's last error as `error` (empty when none),
    /// so every `remoteLayer.state {tab}`, `remoteLayer.quit` and `remoteLayer.restart` came back a control error with
    /// an empty message: `cmux helper state` failed, and a fresh launch's first open looked like a tab that never showed.
    @Test func aPanesStateIsAReplyNotARefusal() throws {
        let session = RemoteLayerPaneSession(source: nil, launcher: RemoteLayerPaneSessionTests.StandInLauncher())
        #expect(session.report["error"] == nil)
        #expect(session.report["last_error"] as? String == "")
        let reply = try RemoteLayerControlMethods.answer(session.report)
        guard case .object(let fields) = reply else {
            Issue.record("the state is not an object")
            return
        }
        if case .string(let phase) = fields["phase"] { #expect(phase == "empty") } else { Issue.record("no phase") }
        let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        #expect(throws: ControlError.self) { try RemoteLayerControlMethods.answer(panes.state(tab: "no-such-tab")) }
    }

    /// A repeat of a question the person just declined is refused at once, with no card, and says so (the code stays
    /// `declined`); each refusal names what happened.
    @Test func aRepeatOfADeclineSaysCmuxDidNotAskAgain() async throws {
        let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        let card = Card(panes, answer: .declined)
        let first = await RemoteLayerControlMethods.admit(.launch(path: Self.signed, arguments: []), panes: panes, asker: nil)
        let again = await RemoteLayerControlMethods.admit(.launch(path: Self.signed, arguments: []), panes: panes, asker: nil)
        #expect(card.shown.count == 1)
        #expect(first?["code"] as? String == "declined")
        #expect(again?["code"] as? String == "declined")
        #expect((again?["error"] as? String)?.contains("did not ask again") == true)
        let messages = [RemoteLayerApprovalAnswer.declined, .declinedRecently, .timedOut].map {
            RemoteLayerControlMethods.refusal($0, path: "/x")["error"] as? String
        }
        #expect(Set(messages).count == 3)
        #expect(RemoteLayerControlMethods.refusal(.timedOut, path: "/x")["code"] as? String == "timed_out")
    }

    /// The card names an agent by its program, a command at a cmux terminal's shell as that, and a caller cmux cannot
    /// see as unknown.
    @Test func theCardNamesWhoAsked() {
        #expect(RemoteLayerControlMethods.requester(ControlCallerProcess(pid: 9, insideCmux: true, name: "claude")) == .insideCmux("claude"))
        #expect(RemoteLayerControlMethods.requester(ControlCallerProcess(pid: 9, insideCmux: true, name: nil)) == .cmuxTerminal)
        #expect(RemoteLayerControlMethods.requester(ControlCallerProcess(pid: 9, insideCmux: false, name: "node")) == .outsideCmux("node"))
        #expect(RemoteLayerControlMethods.requester(nil) == .outsideCmux("an unknown program"))
    }

    /// `helper check`'s next step names the path, as one shell word.
    @Test func checkSaysTheCommandThatAddsThisPath() {
        #expect(RemoteLayerHelperCheck.quoted("/usr/local/bin/viewer") == "/usr/local/bin/viewer")
        #expect(RemoteLayerHelperCheck.quoted("/Users/me/My Helper.app") == "'/Users/me/My Helper.app'")
        #expect(RemoteLayerHelperCheck.quoted("/tmp/it's") == "'/tmp/it'\\''s'")
    }

    /// An added helper whose code is not sealed (signed without the hardened runtime) opens only on the person's word,
    /// asked for each start, which adds nothing; a sealed one opens with no card. Their Add of a helper not yet added
    /// is their word for its first start.
    @Test func anAddedHelperThatIsNotSealedIsAskedAboutForEachStart() async throws {
        let plain = try RemoteLayerSealedHelperTests.helper("plain", options: [])
        let signer = try RemoteLayerCode.file(plain).get().signer
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        let entry = await approvals.add(signer, name: "plain")
        let panes = RemoteLayerPanes(approvals: approvals)
        let check = await panes.check(path: plain)
        #expect(check.isAdded)
        #expect(check.sealed == false)
        #expect(check.asksEachStart)
        #expect(check.json["sealed"] as? Bool == false)
        #expect((check.json["next"] as? String)?.contains("codesign --options runtime") == true)

        let card = Card(panes, answer: .added)
        let source = RemoteLayerHelperSource.launch(path: plain, arguments: [])
        let first = await RemoteLayerControlMethods.admission(source, panes: panes, asker: nil)
        let second = await RemoteLayerControlMethods.admission(source, panes: panes, asker: nil)
        #expect(first.refusal == nil && second.refusal == nil)
        #expect(first.once == signer && second.once == signer)
        #expect(card.shown.count == 2)
        #expect(card.shown.allSatisfy { $0.once && !$0.changed })
        #expect(await approvals.all() == [entry])

        let declining = Card(panes, answer: .declined)
        let declined = await RemoteLayerControlMethods.admission(source, panes: panes, asker: nil)
        #expect(declining.shown.count == 1)
        #expect(declined.refusal?["code"] as? String == "declined")
        #expect((declined.refusal?["error"] as? String)?.contains("this time") == true)
        #expect(declined.once == nil)
        #expect(await approvals.all() == [entry])

        let sealed = try RemoteLayerSealedHelperTests.helper("sealed", options: ["--options", "runtime"])
        await approvals.add(try RemoteLayerCode.file(sealed).get().signer, name: "sealed")
        let quiet = Card(panes, answer: nil)
        let opened = await RemoteLayerControlMethods.admission(.launch(path: sealed, arguments: []), panes: panes, asker: nil)
        #expect(opened.refusal == nil && opened.once == nil)
        #expect(quiet.shown.isEmpty)
        #expect(await panes.check(path: sealed).asksEachStart == false)

        let fresh = try RemoteLayerSealedHelperTests.helper("fresh", options: [])
        let freshSigner = try RemoteLayerCode.file(fresh).get().signer
        let adding = Card(panes, answer: .added)
        let added = await RemoteLayerControlMethods.admission(.launch(path: fresh, arguments: []), panes: panes, asker: nil)
        #expect(adding.shown.map(\.once) == [false])
        #expect(added.once == freshSigner)
    }

    /// The person's word for one start goes with the one tab `remoteLayer.open` opens, to that tab's first start alone.
    @Test func thePersonsWordGoesToTheOpenedTabsFirstStartAlone() async throws {
        let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        let signer = RemoteLayerHelperSigner(identifier: "stand-in", teamID: nil, cdhash: String(repeating: "a", count: 40), path: "/x")
        let opened = panes.opening(once: signer) { () -> String in
            panes.prepare("first", source: RemoteLayerPaneSessionTests.source)
            return "first"
        }
        panes.prepare("second", source: RemoteLayerPaneSessionTests.source)
        #expect(opened == "first")
        #expect(panes.firstStartOnce(of: "first") == signer)
        #expect(panes.firstStartOnce(of: "second") == nil)

        let launcher = RemoteLayerPaneSessionTests.StandInLauncher()
        let session = RemoteLayerPaneSession(source: RemoteLayerPaneSessionTests.source, launcher: launcher, once: signer)
        try await RemoteLayerPaneSessionTests.until { launcher.onces.count == 1 }
        session.start()
        try await RemoteLayerPaneSessionTests.until { launcher.onces.count == 2 }
        #expect(launcher.onces == [signer, nil])
        session.close()
    }

    /// A pane blocked on an added helper whose code is not sealed asks on the card when the person presses Show Once,
    /// and on their click starts it with their word for that start; the list is unchanged.
    @Test func showOnceOnABlockedPaneStartsItWithThePersonsWord() async throws {
        let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        let card = Card(panes, answer: .added)
        let signer = RemoteLayerHelperSigner(identifier: "stand-in", teamID: nil, cdhash: String(repeating: "a", count: 40), path: "/x")
        let launcher = RemoteLayerPaneSessionTests.StandInLauncher()
        launcher.refuse(with: RemoteLayerHelperLauncher.Failure.notSealed(signer))
        let session = RemoteLayerPaneSession(source: RemoteLayerPaneSessionTests.source, launcher: launcher)
        try await RemoteLayerPaneSessionTests.until { session.phase == .blocked(.notSealed(signer)) }
        #expect(session.report["phase"] as? String == "blocked: not_sealed")
        launcher.accept()
        panes.blocked(.notSealed(signer), key: "tab", session: session)
        try await RemoteLayerPaneSessionTests.until { launcher.onces.count == 2 }
        #expect(launcher.onces == [nil, signer])
        #expect(card.shown.map(\.once) == [true])
        #expect(await panes.approvals.all().isEmpty)
        session.close()
    }

    /// A refused start shows the blocked pane and asks nothing by itself; only the person's press on the pane raises
    /// the card (review of #79207: any program's restart raised it, as asked by the person, after each decline).
    @Test func aRefusedStartAsksOnlyWhenThePersonPresses() async throws {
        let signer = RemoteLayerHelperSigner(identifier: "stand-in", teamID: nil, cdhash: String(repeating: "a", count: 40), path: "/x")
        let launcher = RemoteLayerPaneSessionTests.StandInLauncher()
        launcher.refuse(with: RemoteLayerHelperLauncher.Failure.notSealed(signer))
        let session = RemoteLayerPaneSession(source: RemoteLayerPaneSessionTests.source, launcher: launcher)
        var asked: [RemoteLayerHelperBlock] = []
        session.onBlocked = { asked.append($0) }
        try await RemoteLayerPaneSessionTests.until { session.phase == .blocked(.notSealed(signer)) }
        // A restart, as `remoteLayer.restart` from any program makes one.
        session.start()
        try await RemoteLayerPaneSessionTests.until { launcher.onces.count == 2 && session.phase == .blocked(.notSealed(signer)) }
        #expect(asked.isEmpty)
        session.askAboutBlockedHelper()
        #expect(asked == [.notSealed(signer)])
        session.close()
    }

    /// One answer starts only what its card asked for: a question for one start never shares a card, and one asker's
    /// question never joins another's (review of #79207: a program's opens joined the person's Show Once card, and
    /// its one click opened them all).
    @Test func oneAnswerStartsOnlyWhatItsCardAskedFor() async throws {
        let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        let card = Card(panes, answer: nil)
        func request(_ cdhash: Character, once: Bool, _ requester: RemoteLayerApprovalRequester) -> RemoteLayerApprovalRequest {
            let signer = RemoteLayerHelperSigner(identifier: "stand-in", teamID: nil, cdhash: String(repeating: cdhash, count: 40), path: "/x")
            return RemoteLayerApprovalRequest(signer: signer, name: "x", changed: false, once: once, requester: requester, icon: nil)
        }
        // Two starts asked for once: a card each, an answer each.
        let first = Task { await panes.prompt.ask(request("a", once: true, .person)) }
        let second = Task { await panes.prompt.ask(request("a", once: true, .person)) }
        try await RemoteLayerPaneSessionTests.until { card.shown.count == 1 }
        try await Task.sleep(for: .milliseconds(100))
        panes.prompt.answer(.added)
        try await RemoteLayerPaneSessionTests.until { card.shown.count == 2 }
        panes.prompt.answer(.declined)
        let firstAnswer = await first.value
        let secondAnswer = await second.value
        #expect(Set([firstAnswer, secondAnswer]) == [.added, .declined])

        // A program's question waits for a card of its own; the same asker's joins.
        let person = Task { await panes.prompt.ask(request("b", once: false, .person)) }
        let program = Task { await panes.prompt.ask(request("b", once: false, .outsideCmux("node"))) }
        let personAgain = Task { await panes.prompt.ask(request("b", once: false, .person)) }
        try await RemoteLayerPaneSessionTests.until { card.shown.count == 3 }
        try await Task.sleep(for: .milliseconds(100))
        panes.prompt.answer(.added)
        #expect(await person.value == .added)
        #expect(await personAgain.value == .added)
        try await RemoteLayerPaneSessionTests.until { card.shown.count == 4 }
        #expect(card.shown.last?.requester == .outsideCmux("node"))
        panes.prompt.answer(.declined)
        #expect(await program.value == .declined)
    }

    /// `remoteLayer.helpers.check` hashes a whole signed bundle: it has its own deadline, not the control plane's
    /// 2 seconds (`cmux helper check --json` failed with "did not finish within 1904 ms"), and it ends before the 45
    /// seconds the CLI waits, so the caller hears cmux's answer.
    @Test func aHelperCheckOutlastsTheControlPlaneDeadline() throws {
        let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        let methods = RemoteLayerControlMethods.make(panes, appBundle: URL(filePath: "/nonexistent.app"), caller: { _ in nil },
                                                     open: { _, _ in [:] })
        let check = try #require(methods.first { $0.name == "remoteLayer.helpers.check" })
        guard case .fixed(let limit) = check.deadline else {
            Issue.record("remoteLayer.helpers.check runs under the control plane's 2 s deadline")
            return
        }
        #expect(limit == RemoteLayerControlMethods.checkWait)
        #expect(limit >= .seconds(30))
        #expect(limit < .seconds(45))
    }

    /// The card gives up before the request's deadline, so the caller always hears the answer.
    @Test func theCardEndsBeforeTheCallersDeadline() {
        #expect(RemoteLayerApprovalPrompt().lifetime < RemoteLayerControlMethods.personWait)
    }
}
