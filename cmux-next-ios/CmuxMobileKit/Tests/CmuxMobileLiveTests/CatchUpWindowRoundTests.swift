#if canImport(CmuxMobileLinkFFI)
import CmuxMobileLinkFFI
import Foundation
import Testing
@testable import CmuxMobileLive

/// A catch-up round with window keys (paging design 3.6): Swift sends what Rust builds and does
/// what `PhoneCatchUp.decide` says. A hostd from before `catch-up-window-v1` refuses the keys
/// with `bad_request`; the round asks again at once without them, the chat pages come in that
/// reply, and the Mac gets no keys until its capabilities are read again.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct CatchUpWindowRoundTests {
    static let s1 = "00000000-0000-7000-8000-000000000001"
    static let windowCapability = "catch-up-window-v1"
    static let window = #"{"limit":40,"count":0,"prefix":[],"rows":[]}"#
    /// The close a hostd from before `catch-up-window-v1` sends for `workspaces.window`, and its
    /// reply to the same request without the keys, as recorded in
    /// `cmux-mobile-core/src/catch_up/fixtures/old-hostd-catch-up-window.json`.
    static let oldRefusal = CatchUpOutcome.closed(code: "bad_request", reason: "workspaces.window is not understood")
    static let oldRetryFrame = #"{"chatList":{"follow":false,"listEpoch":"E","listSeq":91,"sessions":[{"sessionId":"00000000-0000-7000-8000-000000000001","title":"one"}]},"chats":[{"events":[{"kind":"transcript","msg":{"text":"hi"},"seq":11,"sessionId":"00000000-0000-7000-8000-000000000001"},{"kind":"transcript","msg":{"text":"hi"},"seq":12,"sessionId":"00000000-0000-7000-8000-000000000001"}],"hasMore":true,"lastSeq":12,"olderBefore":11,"pageThrough":12,"session":{"sessionId":"00000000-0000-7000-8000-000000000001"},"sessionId":"00000000-0000-7000-8000-000000000001"}],"cut":[],"cutWhy":{},"v":1,"workspaces":{"tree_revision":"r2","workspaces":[{"id":"w1","screens":[{"panes":[{"tabs":[{"id":7,"title":"shell"}]}]}]}]}}"#

    static func ask(window: String?, host: [String]) -> CatchUpAsk {
        CatchUpAsk(
            onScreenChat: nil, knownJson: nil, capabilities: [],
            chats: [CatchUpChatAsk(sessionId: s1, lastSeq: 0)], budgetBytes: 0,
            windowJson: window, hostCapabilities: host)
    }

    static func workspaces(_ args: String) -> [String: Any] {
        let object = try? JSONSerialization.jsonObject(with: Data(args.utf8)) as? [String: Any]
        return object?["workspaces"] as? [String: Any] ?? [:]
    }

    static func chats(_ args: String) -> String {
        let object = try? JSONSerialization.jsonObject(with: Data(args.utf8)) as? [String: Any]
        let data = try? JSONSerialization.data(withJSONObject: object?["chats"] ?? [], options: .sortedKeys)
        return data.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// Answers each attempt from `outcomes` in order and keeps the args it was sent.
    final class Mac {
        var outcomes: [CatchUpOutcome]
        var sent: [String] = []
        init(_ outcomes: [CatchUpOutcome]) { self.outcomes = outcomes }
        func attempt(_ args: String) -> CatchUpOutcome {
            sent.append(args)
            return outcomes.isEmpty ? .closed(code: "eof", reason: "") : outcomes.removeFirst()
        }
    }

    static func round(_ phone: PhoneCatchUp, _ mac: Mac, ask: CatchUpAsk) async -> MacCatchUps.Round {
        await MacCatchUps.round(phone, macID: "mac-1", ask: ask, wake: .foreground) { args in mac.attempt(args) }
    }

    @Test func aBaseHostdsRefusalIsAskedAgainOnceWithoutTheKeysAndItsChatPagesApply() async throws {
        let phone = PhoneCatchUp.open(kept: nil)
        let host = ["api-describe-v1", Self.windowCapability]
        let frame = Data(Self.oldRetryFrame.utf8)
        let mac = Mac([Self.oldRefusal, .reply(bytes: frame)])
        let round = await Self.round(phone, mac, ask: Self.ask(window: Self.window, host: host))
        #expect(round == .reply(frame))
        try #require(mac.sent.count == 2)
        let first = Self.workspaces(mac.sent[0])
        #expect(first["window"] != nil)
        #expect((first["limit"] as? NSNumber)?.intValue == 40)
        let retry = Self.workspaces(mac.sent[1])
        #expect(retry["window"] == nil && retry["limit"] == nil, "the retry is today's request")
        #expect(Self.chats(mac.sent[0]) == Self.chats(mac.sent[1]), "the chat pages ride the retry")
        #expect(phone.windowRefusals() == 1)
        // The chat page arrives from the retry's reply.
        let answer = try phone.apply(reply: frame, now: 1)
        #expect(answer.chats.map(\.sessionId) == [Self.s1])
        #expect(answer.chats.first?.throughSeq == 12)
        #expect(answer.workspaceKeys == nil, "the base hostd does not name its keys")
        // Refused: the next round carries no keys, and its refusal fails as today (one attempt).
        #expect(!phone.windowKeysAllowed(hostCapabilities: host))
        let next = Mac([Self.oldRefusal])
        #expect(await Self.round(phone, next, ask: Self.ask(window: Self.window, host: host)) == .failed)
        #expect(next.sent.count == 1)
        #expect(Self.workspaces(next.sent[0])["window"] == nil)
        // `version` read again: the keys go again.
        phone.hostCapabilitiesRead()
        #expect(phone.windowKeysAllowed(hostCapabilities: host))
        #expect(phone.windowRefusals() == 1)
    }

    @Test func aRetryThatIsRefusedAgainFailsAsTodayWithoutAThirdAsk() async {
        let phone = PhoneCatchUp.open(kept: nil)
        let mac = Mac([Self.oldRefusal, Self.oldRefusal, .reply(bytes: Data(Self.oldRetryFrame.utf8))])
        let round = await Self.round(phone, mac, ask: Self.ask(window: Self.window, host: [Self.windowCapability]))
        #expect(round == .failed)
        #expect(mac.sent.count == 2)
    }

    @Test func noWindowKeysGoToAHostdWithoutTheCapabilityOrWithoutAWindow() async {
        let frame = Data(Self.oldRetryFrame.utf8)
        // Without the capability: no keys, and a bad_request is not retried.
        let phone = PhoneCatchUp.open(kept: nil)
        let old = Mac([.closed(code: "bad_request", reason: "chats is not understood")])
        #expect(await Self.round(phone, old, ask: Self.ask(window: Self.window, host: ["api-describe-v1"])) == .failed)
        #expect(old.sent.count == 1)
        #expect(Self.workspaces(old.sent[0])["window"] == nil)
        #expect(phone.windowRefusals() == 0)
        // The app today: no window to send, so none goes even to a hostd that takes one.
        let today = Mac([.reply(bytes: frame)])
        #expect(await Self.round(phone, today, ask: Self.ask(window: nil, host: [Self.windowCapability])) == .reply(frame))
        #expect(Self.workspaces(today.sent[0])["window"] == nil)
    }

    @Test func aMacWithoutCatchUpListsAsToday() async {
        let phone = PhoneCatchUp.open(kept: nil)
        let mac = Mac([.closed(code: "unknown_service", reason: "no service catch-up")])
        let round = await Self.round(phone, mac, ask: Self.ask(window: Self.window, host: [Self.windowCapability]))
        #expect(round == .listAsToday)
        #expect(mac.sent.count == 1)
        #expect(phone.windowRefusals() == 0)
    }
}
#endif
