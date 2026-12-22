import CmuxNextAgentLanes
import Testing

/// `cmux agent open-tab` with an id this Mac's acpmux never held answered `ran: true` and made a chat tab bound to it,
/// with `harness: null`; a tab opened with a good id kept `harness: null` and `agent_link: null`; and a dead tab could not
/// be rebound in place (feedback restored-chats-dead). The open now reads the session first (`AgentSessionLookup`).
struct AgentSessionLookupTests {
    @Test func onlyAnAnsweredUnknownSessionIsRefused() {
        #expect(AgentSessionLookup.unknown.refuses)
        #expect(!AgentSessionLookup.known(harness: "claude").refuses)
        // No daemon yet, a timeout, another Mac's chat: nothing is refused on a missing answer.
        #expect(!AgentSessionLookup.unanswered.refuses)
    }

    @Test func aKnownSessionNamesItsHarnessForTheTabRecord() {
        #expect(AgentSessionLookup.known(harness: "codex").harness == "codex")
        #expect(AgentSessionLookup.known(harness: "").harness == nil)
        #expect(AgentSessionLookup.known(harness: nil).harness == nil)
        #expect(AgentSessionLookup.unknown.harness == nil)
        #expect(AgentSessionLookup.unanswered.harness == nil)
    }

    @Test func aChatTabIsDeadOnlyWhenAcpmuxSaysItHoldsNoSuchSession() {
        #expect(AgentSessionLookup.isDead(boundTo: "019a-dead", lookup: .unknown))
        #expect(!AgentSessionLookup.isDead(boundTo: "019a-live", lookup: .known(harness: "claude")))
        #expect(!AgentSessionLookup.isDead(boundTo: "019a-maybe", lookup: .unanswered))
        // A New Tab chat with no session yet is no dead chat: it is never replaced.
        #expect(!AgentSessionLookup.isDead(boundTo: nil, lookup: .unknown))
    }

    @Test func theRefusalNamesTheSessionAndTheAdoptCommand() {
        let text = AgentSessionOpenRefusal.noSuchSession("4f1c2e9a-native").description
        #expect(text.contains("4f1c2e9a-native"))
        #expect(text.contains("cmux agent chats open <harness>:4f1c2e9a-native"))
    }
}

/// `agent.openSessionTab`'s plan over what acpmux says (a stub reader stands for this Mac's acpmux).
struct AgentSessionTabPlanTests {
    static func reader(_ known: [String: String]) -> @Sendable (String?) async -> AgentSessionLookup {
        { id in id.map { known[$0].map { .known(harness: $0) } ?? .unknown } ?? .unanswered }
    }

    @Test func anUnknownIdIsRefusedAndNoTabIsMade() async {
        let plan = await AgentSessionTabPlan.make(session: "4f1c-native", target: nil, read: Self.reader([:]))
        #expect(plan.refusal?.contains("4f1c-native") == true)
        #expect(!plan.replacesTarget)
    }

    @Test func aKnownIdRecordsItsHarness() async {
        let plan = await AgentSessionTabPlan.make(session: "019a-good", target: nil, read: Self.reader(["019a-good": "codex"]))
        #expect(plan.refusal == nil)
        #expect(plan.harness == "codex")
    }

    @Test func aDeadTargetChatTabIsReplacedInPlace() async {
        let read = Self.reader(["019a-good": "claude"])
        let dead = await AgentSessionTabPlan.make(session: "019a-good", target: (session: "019a-dead", isChat: true, isLocal: true), read: read)
        #expect(dead.replacesTarget)
        let live = await AgentSessionTabPlan.make(session: "019a-good", target: (session: "019a-good", isChat: true, isLocal: true), read: read)
        #expect(!live.replacesTarget, "the tab already shows it")
        let terminal = await AgentSessionTabPlan.make(session: "019a-good", target: (session: "019a-dead", isChat: false, isLocal: true), read: read)
        #expect(!terminal.replacesTarget, "only a chat tab is rebound")
        let newChat = await AgentSessionTabPlan.make(session: "019a-good", target: (session: nil, isChat: true, isLocal: true), read: read)
        #expect(!newChat.replacesTarget, "a New Tab chat is no dead chat")
    }

    @Test func aTargetThatIsNotThisMacsChatIsNeverReplaced() async {
        // A live Chief (or peer) chat: this Mac's acpmux does not hold its session, its own acpmux does.
        let chief = await AgentSessionTabPlan.make(session: "019a-good", target: (session: "019a-chief", isChat: true, isLocal: false),
                                                   read: Self.reader(["019a-good": "claude"]))
        #expect(chief.refusal == nil)
        #expect(!chief.replacesTarget, "only this Mac's acpmux is read, so only this Mac's chat can be judged dead")
    }
}
