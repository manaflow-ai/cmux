import CmuxMobileAgentChat
import CmuxAgentQuestion
import CmuxMobileFeed
import Foundation
import Testing
@testable import CmuxMobileLive

/// Parity round 3: a phone offers the Mac pane's answers in its words, and an ask answered on the
/// Mac first closes instead of reopening. T45 (Aziz: "Everything should be allowed by default."):
/// every answer the Mac offers, the lasting ones too; the Mac decides.
@MainActor
@Suite struct PermissionRound3Tests {
    static let call = try! JSONDecoder().decode(ACPToolCall.self, from: Data(#"{"toolCallId":"c","title":"rm","kind":"execute"}"#.utf8))

    @Test func phoneOffersEveryAnswerTheMacOffers() {
        let options = [ACPPermissionOption(id: "allow_once", name: "Allow", kind: .allowOnce),
                       ACPPermissionOption(id: "allow_always", name: "Allow for this session", kind: .allowAlways),
                       ACPPermissionOption(id: "reject_once", name: "Reject", kind: .rejectOnce),
                       ACPPermissionOption(id: "reject_always", name: "Always deny", kind: .rejectAlways)]
        let request = ACPPermissionRequest(id: "p", toolCall: Self.call, options: options)
        #expect(request.options.map(\.id) == ["allow_once", "allow_always", "reject_once", "reject_always"])
        #expect(request.options.map(\.phoneLabel) == ["Allow once", "Allow for this session", "Deny", "Always deny"])
        // An option with its own words keeps them (AskUserQuestion's "Answer").
        #expect(ACPPermissionOption(id: "a", name: "Answer", kind: .allowOnce).phoneLabel == "Answer")
    }

    @MainActor final class GoneActions: FeedActions {
        let live = LiveFeed(store: FeedStore(items: []), hub: nil, place: { _ in nil })
        func refresh() async throws {}
        func answer(_ item: FeedItem, question: AgentQuestion, with answer: AgentQuestionAnswer) async throws {}
        func decline(_ item: FeedItem, question: AgentQuestion) async throws {}
        func respond(_ item: FeedItem, request: ACPPermissionRequest, option: ACPPermissionOption) async throws {
            throw AcpmuxConnection.RPCError(code: -32004, message: "no pending permission perm", reason: nil)
        }
        func message(for error: any Error) -> String { live.message(for: error) }
        func isAlreadyAnswered(_ error: any Error) -> Bool { live.isAlreadyAnswered(error) }
    }

    @Test func anAskAnsweredOnTheMacCloses() async throws {
        let allow = ACPPermissionOption(id: "allow", name: "Allow", kind: .allowOnce)
        let item = FeedItem(id: "p1", kind: .permission(ACPPermissionRequest(id: "perm", toolCall: Self.call, options: [allow])),
                            workspaceID: "w", tabID: "t", agentName: "Claude", harness: "claude", workspaceTitle: "w",
                            markdown: "", quote: nil, createdAt: Date())
        let store = FeedStore(items: [item])
        let actions = GoneActions()
        store.actions = actions
        store.respond("p1", option: allow)
        for _ in 0..<500 where store.item(id: "p1")?.pending != nil { await Task.yield() }
        #expect(store.item(id: "p1")?.resolution == FeedStore.answeredElsewhere)
        #expect(store.item(id: "p1")?.error == nil)
        #expect(AcpmuxSessionSource.message(AcpmuxConnection.RPCError(code: -32004, message: "no pending permission x", reason: nil))
            == "Already answered on your Mac.")
        // An older Mac that still refuses a lasting grant: its own words, never the phone's (T45).
        #expect(AcpmuxSessionSource.message(AcpmuxConnection.RPCError(code: -32000, message: "a paired device can allow once or deny only",
                                                                       reason: "remote.lasting_grant_refused"))
            == "A paired device can allow once or deny only")
        // A refusal whose JSON says nothing readable is not "the agent stopped": the Mac couldn't do it.
        #expect(AcpmuxConnection.RPCError(code: -32000, message: #"{"error":{"code":"x.y"}}"#, reason: nil).errorDescription
            == "Your Mac couldn't do that. Try again.")
    }
}
