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

    /// The card gives up before the request's deadline, so the caller always hears the answer.
    @Test func theCardEndsBeforeTheCallersDeadline() {
        #expect(RemoteLayerApprovalPrompt().lifetime < RemoteLayerControlMethods.personWait)
    }
}
