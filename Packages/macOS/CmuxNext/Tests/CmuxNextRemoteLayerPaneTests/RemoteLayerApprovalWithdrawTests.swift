import CmuxNextControl
@testable import CmuxNextRemoteLayerPane
import Foundation
import Testing

/// A question on the approval card lives as long as what asked it (PROTOCOL.md, "Which helpers cmux shows"): a closed
/// tab's card goes with the tab, a request that ended takes its question back, and neither is remembered as a decline.
/// And a decline answers a program's repeats, never the person's own open from a cmux terminal's prompt.
@MainActor @Suite(.serialized)
struct RemoteLayerApprovalWithdrawTests {
    typealias Session = RemoteLayerPaneSessionTests

    /// What the card was told to show, in order: a question, or nil when it was taken away.
    final class Shows {
        var all: [RemoteLayerApprovalRequest?] = []

        init(_ prompt: RemoteLayerApprovalPrompt) {
            prompt.present = { [weak self] in self?.all.append($0) }
        }

        var questions: [RemoteLayerApprovalRequest] { all.compactMap { $0 } }
    }

    static func request(_ build: Character, once: Bool = false, _ requester: RemoteLayerApprovalRequester) -> RemoteLayerApprovalRequest {
        let signer = RemoteLayerHelperSigner(identifier: "stand-in", teamID: nil, cdhash: String(repeating: build, count: 40), path: "/x")
        return RemoteLayerApprovalRequest(signer: signer, name: "x", changed: false, once: once, requester: requester, icon: nil)
    }

    /// The card a pane's Add raised stayed on screen after its tab closed, asking about a tab that was gone. Closing
    /// the tab takes the card away; the person declined nothing, so a program's open of the same code still asks.
    @Test func closingTheTabTakesItsCardAway() async throws {
        let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        let shows = Shows(panes.prompt)
        panes.prepare("tab", source: .launch(path: RemoteLayerHelperApprovalTests.signed, arguments: ["30"]))
        let session = panes.session(for: "tab")
        try await Session.until { if case .blocked(.notAdded) = session.phase { true } else { false } }
        session.askAboutBlockedHelper()
        try await Session.until { panes.prompt.shown != nil }
        #expect(panes.prompt.shown?.requester == .person)

        panes.close("tab")
        #expect(panes.prompt.shown == nil)
        #expect(shows.all.count == 2 && shows.all.last == .some(nil), "the card was taken away: \(shows.all)")
        #expect(await panes.approvals.all().isEmpty)

        // No decline was recorded: a program's question about the same code gets its card.
        let program = Task { () -> String? in
            await RemoteLayerControlMethods.admit(.launch(path: RemoteLayerHelperApprovalTests.signed, arguments: []), panes: panes,
                                                  asker: ControlCallerProcess(pid: 9, insideCmux: true, name: "claude"))?["code"] as? String
        }
        try await Session.until { shows.questions.count == 2 }
        #expect(panes.prompt.shown?.requester == .insideCmux("claude"))
        panes.prompt.answer(.declined)
        #expect(await program.value == "declined")
    }

    /// Two tabs of the same helper wait on one card. One closing leaves the card for the other, and only the closed
    /// tab's question is answered `withdrawn`; the next question in line shows once a card has no one waiting.
    @Test func aCardStaysWhileAnotherTabWaitsOnIt() async throws {
        let prompt = RemoteLayerApprovalPrompt()
        let shows = Shows(prompt)
        let first = Task { await prompt.ask(Self.request("a", .person), owner: "first") }
        try await Session.until { shows.questions.count == 1 }
        let second = Task { await prompt.ask(Self.request("a", .person), owner: "second") }
        let other = Task { await prompt.ask(Self.request("b", .outsideCmux("node"))) }
        try await Task.sleep(for: .milliseconds(100)) // test: lets both join the line
        prompt.withdraw(owner: "first")
        #expect(await first.value == .withdrawn)
        #expect(prompt.shown == Self.request("a", .person))
        #expect(shows.all.count == 1, "the card another tab waits on was not redrawn: \(shows.all)")

        prompt.withdraw(owner: "second")
        #expect(await second.value == .withdrawn)
        #expect(prompt.shown == Self.request("b", .outsideCmux("node")), "the next question shows")
        prompt.answer(.added)
        #expect(await other.value == .added)
        #expect(prompt.shown == nil)
        #expect(shows.all.last == .some(nil))
        // A tab with no question takes nothing away.
        prompt.withdraw(owner: "first")
        #expect(shows.all.count == 3)
    }

    /// A request that ends before the person answers (its task is cancelled) takes its question off the card, and
    /// the code is not remembered as declined.
    @Test func aRequestThatEndedTakesItsQuestionBack() async throws {
        let prompt = RemoteLayerApprovalPrompt()
        let shows = Shows(prompt)
        let asked = Task { await prompt.ask(Self.request("c", .insideCmux("claude"))) }
        try await Session.until { prompt.shown != nil }
        asked.cancel()
        #expect(await asked.value == .withdrawn)
        try await Session.until { prompt.shown == nil }
        #expect(shows.all.last == .some(nil))
        #expect(!prompt.remembersDecline(Self.request("c", .insideCmux("claude"))))
        #expect(RemoteLayerControlMethods.refusal(.withdrawn, path: "/x")["code"] as? String == "withdrawn")
    }

    /// After the person declines a program's question, that program's repeats get no card, but the person's own open,
    /// typed at a cmux terminal's prompt, is asked about. A decline of that card then answers a repeat from a prompt
    /// too, so a loop there cannot keep the card up. The person's press in a pane always asks.
    @Test func aDeclineStopsProgramsNotThePersonsOwnOpen() async throws {
        let prompt = RemoteLayerApprovalPrompt()
        let shows = Shows(prompt)
        let agent = Task { await prompt.ask(Self.request("d", .insideCmux("claude"))) }
        try await Session.until { shows.questions.count == 1 }
        prompt.answer(.declined)
        #expect(await agent.value == .declined)

        #expect(await prompt.ask(Self.request("d", .insideCmux("claude"))) == .declinedRecently)
        #expect(await prompt.ask(Self.request("d", .outsideCmux("node"))) == .declinedRecently)
        #expect(await prompt.ask(Self.request("d", once: true, .insideCmux("claude"))) == .declinedRecently)
        #expect(shows.questions.count == 1, "no card for a program's repeat")

        let typed = Task { await prompt.ask(Self.request("d", .cmuxTerminal)) }
        try await Session.until { shows.questions.count == 2 }
        #expect(prompt.shown?.requester == .cmuxTerminal)
        prompt.answer(.declined)
        #expect(await typed.value == .declined)
        #expect(await prompt.ask(Self.request("d", .cmuxTerminal)) == .declinedRecently)
        #expect(shows.questions.count == 2, "a prompt's repeat of its own declined question gets no card")

        let pressed = Task { await prompt.ask(Self.request("d", .person)) }
        try await Session.until { shows.questions.count == 3 }
        prompt.answer(.added)
        #expect(await pressed.value == .added)

        // Other code was never declined; and the memory ends.
        #expect(!prompt.remembersDecline(Self.request("e", .insideCmux("claude"))))
        prompt.declineMemory = .zero
        #expect(!prompt.remembersDecline(Self.request("d", .insideCmux("claude"))))
    }

    /// The refusal of a repeat says why no card showed and how the person is asked again, to a program and at a prompt.
    @Test func aRepeatsRefusalSaysWhyAndHowToAskAgain() throws {
        let program = try #require(RemoteLayerControlMethods.refusal(.declinedRecently, path: "/x", asker: .insideCmux("claude"))["error"] as? String)
        #expect(program.contains("did not ask again"))
        #expect(program.contains("after those 2 minutes"))
        #expect(program.contains("at a cmux terminal's prompt"))
        let typed = try #require(RemoteLayerControlMethods.refusal(.declinedRecently, path: "/x", asker: .cmuxTerminal)["error"] as? String)
        #expect(typed.contains("did not ask again"))
        #expect(typed.contains("run this again after that"))
        #expect(RemoteLayerControlMethods.refusal(.declinedRecently, path: "/x", asker: .cmuxTerminal)["code"] as? String == "declined")
    }
}
