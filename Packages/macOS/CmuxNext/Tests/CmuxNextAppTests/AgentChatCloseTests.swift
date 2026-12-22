import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDesign
import CmuxNextWindowRules
import Foundation
import Testing

/// Closing an agent chat (`app.closeAgentChat`, design-propose dp-c1de3b0fe3): Keep (the default)
/// never asks and ends nothing; End Session stops the closed chats' agents on this Mac's acpmux
/// (kill without purge, so the chat resumes), asking first only for a working agent; Ask Each Time
/// asks a person for every chat close, idle included, with Keep Running on Return. Scripts never ask.
@MainActor
@Suite(.serialized)
struct AgentChatCloseTests {
    static let idle = WindowRules.ClosingChat(session: true, atWork: false, agent: "claude")
    static let working = WindowRules.ClosingChat(session: true, atWork: true, agent: "claude")
    static let newChat = WindowRules.ClosingChat(session: false, atWork: false, agent: nil)

    private func decide(_ chats: [WindowRules.ClosingChat], _ setting: WindowRules.ChatSessionClose, warn: Bool = true, user: Bool = true) -> WindowRules.ChatClose {
        WindowRules().closeChatFailingClosed(chats, setting: setting, warnAgent: warn, user: user)
    }

    @Test func keepNeverAsksAndEndsNothing() {
        for user in [true, false] {
            #expect(decide([Self.idle, Self.working], .keep, user: user) == .keep)
        }
    }

    @Test func askAsksAPersonForAnIdleChatAndNeverAScript() {
        #expect(decide([Self.idle], .ask) == .choose(count: 1, working: false, agent: nil))
        #expect(decide([Self.idle, Self.working], .ask) == .choose(count: 2, working: true, agent: "Claude"))
        #expect(decide([Self.working], .ask, user: false) == .keep, "cmux tab close never asks")
    }

    @Test func endEndsAndConfirmsOnlyAWorkingAgentWhileItsWarningIsOn() {
        #expect(decide([Self.idle], .end) == .end)
        #expect(decide([Self.working], .end) == .confirmEnd("Claude"))
        #expect(decide([Self.working], .end, warn: false) == .end)
        #expect(decide([Self.working], .end, user: false) == .end, "a script's close ends without asking")
    }

    @Test func aNewChatHasNoSessionToEndOrAskAbout() {
        for setting in [WindowRules.ChatSessionClose.keep, .end, .ask] {
            #expect(decide([Self.newChat], setting) == .keep)
        }
    }

    @Test func theAskQuestionPutsKeepRunningOnReturnAndRemembers() throws {
        let spec = try #require(AgentChatClose.spec(.choose(count: 1, working: false, agent: nil), closing: [], titles: TabTitleResolver()))
        #expect(spec.identifier == "cmux.dialog.closeAgentChat")
        #expect(spec.buttons.map(\.id) == ["cancel", AgentChatClose.endID, AgentChatClose.keepID])
        #expect(spec.defaultButton?.id == AgentChatClose.keepID, "a reflexive Return never stops an agent")
        #expect(spec.buttons.first { $0.id == AgentChatClose.endID }?.role == .normal)
        #expect(spec.fields.count == 1, "Remember my choice")
        #expect(spec.lines == [AgentChatCloseStrings.chooseBody(1)])
        let working = try #require(AgentChatClose.spec(.choose(count: 2, working: true, agent: "Claude"), closing: [], titles: TabTitleResolver()))
        #expect(working.lines == [ConfirmationStrings.agentStillWorking("Claude"), AgentChatCloseStrings.chooseBody(2)])
    }

    @Test func theWorkingAgentQuestionMarksEndSessionDestructive() throws {
        let spec = try #require(AgentChatClose.spec(.confirmEnd(nil), closing: [], titles: TabTitleResolver()))
        #expect(spec.buttons.first { $0.id == AgentChatClose.endID }?.role == .destructive)
        #expect(spec.lines.first == ConfirmationStrings.agentStillWorking(ConfirmationStrings.theAgent))
        #expect(spec.defaultButton?.id != AgentChatClose.endID)
        #expect(AgentChatClose.spec(.keep, closing: [], titles: TabTitleResolver()) == nil)
        #expect(AgentChatClose.spec(.end, closing: [], titles: TabTitleResolver()) == nil)
    }

    @Test func eachPressReadsAsItsChoice() {
        let ask = WindowRules.ChatClose.choose(count: 1, working: false, agent: nil)
        #expect(AgentChatClose.answer(.init(button: AgentChatClose.keepID, role: .default), to: ask) == .keep(remember: false))
        #expect(AgentChatClose.answer(.init(button: AgentChatClose.endID, role: .normal, values: [AgentChatClose.rememberID: .bool(true)]), to: ask)
                == .end(remember: true))
        #expect(AgentChatClose.answer(.init(button: "cancel", role: .cancel), to: ask) == .cancel)
        #expect(AgentChatClose.answer(.init(button: "cancel", role: .cancel, isDismissal: true), to: ask) == .cancel)
    }

    /// End Session's stop at the acpmux wire: `_acpmux/kill` without purge for each closed chat, so its record stays to
    /// resume; a session acpmux does not know is reported, not retried, and does not stop the others.
    @Test func endingStopsEachClosedChatsAgentAndKeepsItsRecord() async throws {
        let acpmux = try TaggingAcpmux(sessions: ["chat-a": [:], "chat-b": [:]])
        let environment = try AgentChatMuteTests.environment(acpmux)
        let ended = await AgentChatClose.end(["chat-a", "gone", "chat-b"], on: environment)
        #expect(ended == ["chat-a", "chat-b"])
        #expect(acpmux.kills == [["sessionId": "chat-a", "purge": "false"], ["sessionId": "gone", "purge": "false"],
                                 ["sessionId": "chat-b", "purge": "false"]])
        withExtendedLifetime(acpmux) {}
    }
}
