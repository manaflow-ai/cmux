import Foundation
import Testing
@testable import CmuxNextAgentPane

/// cmux#73985: a New Tab's agent pick (Antigravity's Gemini at Low, say) takes its gesture ticket at
/// the pick, and its chat applies the pick only when the Send opens it. The person typed their prompt
/// for more than a minute, the ticket had run out (``AgentPaneUserGestures/ticketLifetime``), and the
/// new chat started on the agent's default level under "Click the choice again to apply it."
@Suite
@MainActor
struct AgentPaneHeldPickTicketTests {
    final class Clock { var now: TimeInterval = 100 }

    static func intent(_ method: String, _ params: [String: Any]) throws -> AgentPaneGestureIntent {
        try #require(AgentPaneGestureIntent(gestureParams: ["intent": ["method": method, "params": params]]))
    }

    /// The effort pick, then four minutes of typing, then the Send applies it under Antigravity's id.
    @Test func anEffortPickStillAppliesWhenTheSendComesMinutesLater() throws {
        let clock = Clock()
        let gestures = AgentPaneUserGestures(now: { clock.now })
        gestures.record()
        let ticket = try #require(gestures.reserve(
            connection: 1, intent: Self.intent("session/set_config_option", ["configId": "effort", "value": "low"])))
        clock.now += 4 * 60
        #expect(4 * 60 > AgentPaneUserGestures.ticketLifetime, "the test needs the old lifetime passed")
        let pick = AgentPaneGesturePick(method: "session/set_config_option", params: ["configId": "thought_level", "value": "low"])
        #expect(gestures.redeem(ticket, connection: 1, pick: pick))
    }

    /// Antigravity names its effort option `thinking_level` (category `thought_level`); a held
    /// `effort` ticket (including a cross-harness fork onto Gemini 4 Neon Extra High, cmux#77313)
    /// must redeem against `thinking_level`, and a Fast ticket against `priority`.
    @Test func anEffortTicketRedeemsAgainstAntigravityThinkingLevelAndFastAgainstPriority() throws {
        let clock = Clock()
        let gestures = AgentPaneUserGestures(now: { clock.now })
        gestures.record()
        let effortTicket = try #require(gestures.reserve(
            connection: 1, intent: Self.intent("session/set_config_option", ["configId": "effort", "value": "xhigh"])))
        let fastTicket = try #require(gestures.reserve(
            connection: 1, intent: Self.intent("session/set_config_option", ["configId": "fast-mode", "value": "on"])))
        #expect(gestures.redeem(
            effortTicket,
            connection: 1,
            pick: AgentPaneGesturePick(method: "session/set_config_option", params: ["configId": "thinking_level", "value": "xhigh"])))
        #expect(gestures.redeem(
            fastTicket,
            connection: 1,
            pick: AgentPaneGesturePick(method: "session/set_config_option", params: ["configId": "fast_mode", "value": "priority"])))
    }

    /// A permission mode picked on the New Tab page goes the same way.
    @Test func aModePickStillAppliesWhenTheSendComesMinutesLater() throws {
        let clock = Clock()
        let gestures = AgentPaneUserGestures(now: { clock.now })
        gestures.record()
        let ticket = try #require(gestures.reserve(connection: 1, intent: Self.intent("session/set_mode", ["modeId": "default"])))
        clock.now += 4 * 60
        #expect(gestures.redeem(ticket, connection: 1, pick: AgentPaneGesturePick(method: "session/set_mode", params: ["modeId": "default"])))
    }

    /// The ticket still ends: past a held prompt's lifetime, and for any other value.
    @Test func aHeldPickTicketStillExpiresAndStillBindsItsValue() throws {
        let clock = Clock()
        let gestures = AgentPaneUserGestures(now: { clock.now })
        let intent = try Self.intent("session/set_config_option", ["configId": "effort", "value": "low"])
        #expect(intent.lifetime == AgentPaneUserGestures.heldPromptLifetime)
        gestures.record()
        let late = try #require(gestures.reserve(connection: 1, intent: intent))
        clock.now += AgentPaneGestureIntent.heldPickLifetime + 1
        #expect(!gestures.redeem(late, connection: 1, pick: AgentPaneGesturePick(
            method: "session/set_config_option", params: ["configId": "effort", "value": "low"])))
        gestures.record()
        let other = try #require(gestures.reserve(connection: 1, intent: intent))
        #expect(!gestures.redeem(other, connection: 1, pick: AgentPaneGesturePick(
            method: "session/set_config_option", params: ["configId": "effort", "value": "xhigh"])))
    }
}
