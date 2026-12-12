import Foundation
import Testing
@testable import CmuxNextAgentPane

/// P0, 2026-10-29: on a Mac at load ~200, Leo's own typed messages came back "Not sent: it needs
/// your own key press or click." The person's Enter was recorded when AppKit dispatched it, but the
/// page's prompt reached the relay more than ``AgentPaneUserGestures/lifetime`` later (a starved main
/// thread and web process), so the expired gesture refused a send the person made. A send then spent
/// the person's unspent gesture however old it was; now it needs no gesture at all (Leo, 2026-11-17,
/// on "Not sent: it needs your own key press or click.": "go remove this").
@Suite(.serialized)
@MainActor
struct AgentPaneDelayedSendGestureTests {
    typealias Slow = AgentPaneSlowStartPromptTests

    /// A pane whose chat `s-new` already runs, started with no gesture, so no start credit is left.
    static func paneWithChat() async throws -> Slow.Pane {
        let pane = try await Slow.pane()
        #expect(await Slow.start(pane, id: 1) == nil)
        return pane
    }

    @Test func aRealEnterSendsWhenTheMainThreadDelaysThePromptPastTheGestureLifetime() async throws {
        let pane = try await Self.paneWithChat()
        defer { pane.server.stop(); try? FileManager.default.removeItem(atPath: pane.folder) }

        // The person's Enter; the loaded main thread hands the page's prompt over two minutes later.
        pane.transport.gestures.record()
        pane.clock.now += AgentPaneUserGestures.lifetime * 4
        #expect(!pane.transport.gestures.isAvailable, "the test needs the gesture past its lifetime")

        let sent = await pane.transport.send(connection: pane.id, frames: [Slow.prompt(id: 2, promptId: "p-1")])
        #expect(sent == nil, "the person's own Enter was refused for its age")
        guard sent == nil else { return }
        _ = await pane.inbox.frame(containing: #""id":2"#)
        #expect(pane.server.peers.first?.frames.contains { $0.contains("session/prompt") } == true)

        // A prompt with no new key press or click goes too: a send needs none.
        #expect(await pane.transport.send(connection: pane.id, frames: [Slow.prompt(id: 3, promptId: "p-2")]) == nil)
    }

    /// Leo, 2026-11-17: his own typed "hi" came back "Not sent: it needs your own key press or
    /// click." ("go remove this"). A typed send with no live gesture of the person's is sent.
    @Test func aPromptWithNoGestureOfThePersonsIsSent() async throws {
        let pane = try await Self.paneWithChat()
        defer { pane.server.stop(); try? FileManager.default.removeItem(atPath: pane.folder) }

        pane.clock.now += AgentPaneUserGestures.lifetime * 4
        #expect(!pane.transport.gestures.isAvailable)
        #expect(await pane.transport.send(connection: pane.id, frames: [Slow.prompt(id: 2, promptId: "p-1")]) == nil,
                "a typed send with no live gesture came back Not sent")
        _ = await pane.inbox.frame(containing: #""id":2"#)
        #expect(pane.server.peers.first?.frames.contains { $0.contains("session/prompt") } == true)
    }

    /// A send that takes a ticket first (a prompt with attachments, `nativePromptUpload.ts`) gets it
    /// from a delayed Enter too, once.
    @Test func aSendTicketComesFromADelayedEnter() async throws {
        let pane = try await Self.paneWithChat()
        defer { pane.server.stop(); try? FileManager.default.removeItem(atPath: pane.folder) }

        pane.transport.gestures.record()
        pane.clock.now += AgentPaneUserGestures.lifetime * 4
        let request: [String: Any] = ["method": "session/prompt", "params": ["promptId": "p-1"] as [String: Any]]
        let intent = try #require(AgentPaneGestureIntent(gestureParams: ["intent": request]))
        #expect(pane.transport.reserveGesture(intent) != nil, "the delayed Enter gave its send no ticket")
        // A Send needs no gesture (Leo, 2026-11-17): a second send still gets a ticket for its uploads.
        #expect(pane.transport.reserveGesture(intent) != nil, "a send with no gesture got no ticket")
    }

    @Test func aCloudStartTicketSurvivesAReserveSlowerThanTheLiveGesture() throws {
        let clock = Slow.Clock()
        let gestures = AgentPaneUserGestures(now: { clock.now })
        gestures.record()
        let key = UUID().uuidString
        let intent = try #require(AgentPaneGestureIntent(gestureParams: [
            "intent": ["method": "cloud.startChat", "params": ["key": key]],
        ]))
        let ticket = try #require(gestures.reserve(connection: 1, intent: intent))
        clock.now += 31
        #expect(!gestures.isAvailable, "the ordinary live gesture should have expired")
        #expect(gestures.redeem(ticket, connection: 1, method: "cloud.startChat", params: ["key": key]))
        #expect(!gestures.redeem(ticket, connection: 1, method: "cloud.startChat", params: ["key": key]))
    }

    /// One Send reserves a new chat's mode and each of its options together (a Cloud chat's machine size
    /// beside its mode): the one gesture pays for those tickets, each still for its exact pick. In the cloud-v2
    /// dev build the second of them came back "Click the choice again to apply it.", 2026-12-04.
    @Test func oneGesturePaysForTheSendsSeveralPicksAndNoLaterOne() throws {
        let clock = Slow.Clock()
        let gestures = AgentPaneUserGestures(now: { clock.now })
        func option(_ id: String, _ value: String) throws -> AgentPaneGestureIntent {
            try #require(AgentPaneGestureIntent(gestureParams: [
                "intent": ["method": "session/set_config_option", "params": ["configId": id, "value": value]],
            ]))
        }
        let mode = try #require(AgentPaneGestureIntent(gestureParams: [
            "intent": ["method": "session/set_mode", "params": ["modeId": "auto"]],
        ]))
        #expect(gestures.reserve(connection: 1, intent: mode) == nil, "no gesture, no ticket")
        gestures.record()
        let size = try #require(gestures.reserve(connection: 1, intent: try option("cloud_machine_size", "md")))
        let picked = try #require(gestures.reserve(connection: 1, intent: mode))
        #expect(gestures.reserve(connection: 2, intent: try option("effort", "high")) == nil, "another connection's pick")
        #expect(gestures.redeem(size, connection: 1, method: "session/set_config_option", params: ["configId": "cloud_machine_size", "value": "md"]))
        #expect(!gestures.redeem(picked, connection: 1, method: "session/set_mode", params: ["modeId": "bypassPermissions"]), "another mode")
        // The page's one handler is long over: the gesture pays for nothing more.
        clock.now += AgentPaneUserGestures.startPicksWindow + 0.1
        #expect(gestures.reserve(connection: 1, intent: try option("effort", "high")) == nil)
        // And never for more than a Send's picks.
        gestures.record()
        for index in 0..<AgentPaneUserGestures.startPicksMax {
            #expect(gestures.reserve(connection: 1, intent: try option("o\(index)", "v")) != nil)
        }
        #expect(gestures.reserve(connection: 1, intent: try option("one-more", "v")) == nil)
    }

    /// A start that reserved its mode ticket first still has the Send's gesture for its folder; nothing later does.
    @Test func theSendThatPaidForAPickAlsoGrantsTheStartsFolder() throws {
        let clock = Slow.Clock()
        let gestures = AgentPaneUserGestures(now: { clock.now })
        let mode = try #require(AgentPaneGestureIntent(gestureParams: [
            "intent": ["method": "session/set_mode", "params": ["modeId": "auto"]],
        ]))
        #expect(!gestures.consumeForStart(connection: 1), "no gesture, no folder")
        gestures.record()
        _ = try #require(gestures.reserve(connection: 1, intent: mode))
        #expect(!gestures.consume(), "the ticket spent the gesture")
        #expect(!gestures.consumeForStart(connection: 2), "another connection's start")
        #expect(gestures.consumeForStart(connection: 1))
        clock.now += AgentPaneUserGestures.startPicksWindow + 0.1
        #expect(!gestures.consumeForStart(connection: 1), "the Send's handler is long over")
    }

    /// One Send's parts reach the app as separate calls, in no fixed order and, on a loaded Mac, seconds apart
    /// (cloud-v2 dev build, 2026-12-04, load 140: the mode went, the effort came back "Click the choice again to
    /// apply it.", and a start in a folder not clicked in the pane "This folder is outside the folders this pane
    /// may use."). The one gesture pays for all of them whichever comes first; the person's next key press, the
    /// start's prompt going out, or the gesture's own lifetime ends it.
    @Test func oneSendPaysForItsPromptPicksAndFolderInAnyOrderHoweverSlow() throws {
        let clock = Slow.Clock()
        let gestures = AgentPaneUserGestures(now: { clock.now })
        func option(_ id: String, _ value: String) throws -> AgentPaneGestureIntent {
            try #require(AgentPaneGestureIntent(gestureParams: [
                "intent": ["method": "session/set_config_option", "params": ["configId": id, "value": value]],
            ]))
        }
        let mode = try #require(AgentPaneGestureIntent(gestureParams: [
            "intent": ["method": "session/set_mode", "params": ["modeId": "bypassPermissions"]],
        ]))
        let prompt = try #require(AgentPaneGestureIntent(gestureParams: [
            "intent": ["method": "session/prompt", "params": ["promptId": "p-1"]],
        ]))
        // The prompt's ticket first, then the picks and the folder, each seconds after the other.
        gestures.record()
        #expect(gestures.reserve(connection: 1, intent: prompt) != nil)
        clock.now += 4
        #expect(gestures.reserve(connection: 1, intent: mode) != nil, "the Send's mode got no ticket after its prompt's")
        clock.now += 4
        #expect(gestures.reserve(connection: 1, intent: try option("effort", "medium")) != nil, "a slow second pick got no ticket")
        clock.now += 4
        #expect(gestures.consumeForStart(connection: 1), "the Send's folder was refused after its picks")
        // The folder first leaves the picks paid for.
        gestures.record()
        #expect(gestures.consumeForStart(connection: 1))
        clock.now += 4
        #expect(gestures.reserve(connection: 1, intent: mode) != nil, "the Send's mode got no ticket after its folder")
        #expect(gestures.reserve(connection: 2, intent: try option("effort", "medium")) == nil, "another connection's pick")
        // The start's prompt went out: nothing more rides on that Send.
        gestures.clearTicketsKeepingPrompts()
        #expect(gestures.reserve(connection: 1, intent: try option("effort", "high")) == nil)
        #expect(!gestures.consumeForStart(connection: 1))
        // Nor past the gesture's own lifetime.
        gestures.record()
        #expect(gestures.reserve(connection: 1, intent: mode) != nil)
        clock.now += AgentPaneUserGestures.startPicksWindow + 0.1
        #expect(gestures.reserve(connection: 1, intent: try option("effort", "high")) == nil)
        // A prompt's ticket taken on a gesture too old to grant anything opens nothing.
        gestures.record()
        clock.now += AgentPaneUserGestures.lifetime + 1
        #expect(gestures.reserve(connection: 1, intent: prompt) != nil, "a send ignores its gesture's age")
        #expect(gestures.reserve(connection: 1, intent: mode) == nil, "an old gesture paid for a pick")
        // A pick with no ticket still needs the person's own gesture: the Send's pays only for reserved picks.
        gestures.record()
        #expect(gestures.reserve(connection: 1, intent: prompt) != nil)
        #expect(!gestures.consume())
    }

    /// Other grants keep their lifetime: only a send ignores the gesture's age.
    @Test func otherGrantsStillNeedAFreshGesture() {
        let clock = Slow.Clock()
        let gestures = AgentPaneUserGestures(now: { clock.now })
        #expect(!gestures.consumeForSend(), "no gesture was recorded")
        gestures.record()
        clock.now += AgentPaneUserGestures.lifetime * 4
        #expect(!gestures.consume())
    }

    /// Each rapid Enter reserves a prompt-specific ticket before the relay drains. Sending the
    /// first prompt must not clear the ticket for the second one.
    @Test func rapidPromptsKeepEachSendsGesture() throws {
        let clock = Slow.Clock()
        let gestures = AgentPaneUserGestures(now: { clock.now })
        func intent(_ promptId: String) throws -> AgentPaneGestureIntent {
            try #require(AgentPaneGestureIntent(gestureParams: [
                "intent": ["method": "session/prompt", "params": ["promptId": promptId]],
            ]))
        }

        gestures.record()
        let first = try #require(gestures.reserve(connection: 1, intent: intent("p-first")))
        gestures.record()
        let second = try #require(gestures.reserve(connection: 1, intent: intent("p-second")))

        func pick(_ promptId: String) -> AgentPaneGesturePick {
            AgentPaneGesturePick(method: "session/prompt", params: [
                "_meta": ["acpmux": ["promptId": promptId]],
            ])
        }

        #expect(gestures.redeem(first, connection: 1, pick: pick("p-first")))
        gestures.clearTicketsKeepingPrompts()
        #expect(gestures.redeem(second, connection: 1, pick: pick("p-second")))
    }

    @Test func anEffortTicketRedeemsWhenTheOpenedHarnessUsesItsReasoningEffortAlias() throws {
        let gestures = AgentPaneUserGestures()
        gestures.record()
        let intent = try #require(AgentPaneGestureIntent(gestureParams: [
            "intent": [
                "method": "session/set_config_option",
                "params": ["configId": "effort", "value": "high"],
            ],
        ]))
        let ticket = try #require(gestures.reserve(connection: 1, intent: intent))
        let pick = AgentPaneGesturePick(method: "session/set_config_option", params: [
            "configId": "reasoning_effort",
            "value": "high",
        ])
        #expect(gestures.redeem(ticket, connection: 1, pick: pick))
    }

    /// Antigravity names its effort `thought_level`: a new chat's held effort pick went under that
    /// id with the ticket taken for `effort`, the relay refused it, and the pane said "Click the
    /// choice again to apply it." over the chat's first turn.
    @Test func anEffortTicketRedeemsWhenTheOpenedHarnessUsesItsThoughtLevelAlias() throws {
        let gestures = AgentPaneUserGestures()
        gestures.record()
        let intent = try #require(AgentPaneGestureIntent(gestureParams: [
            "intent": [
                "method": "session/set_config_option",
                "params": ["configId": "effort", "value": "medium"],
            ],
        ]))
        let ticket = try #require(gestures.reserve(connection: 1, intent: intent))
        let pick = AgentPaneGesturePick(method: "session/set_config_option", params: [
            "configId": "thought_level",
            "value": "medium",
        ])
        #expect(gestures.redeem(ticket, connection: 1, pick: pick))
    }

    /// The alias covers the option's id, never its value: another level is another pick.
    @Test func anEffortTicketNeverRedeemsForAnotherLevelUnderTheThoughtLevelAlias() throws {
        let gestures = AgentPaneUserGestures()
        gestures.record()
        let intent = try #require(AgentPaneGestureIntent(gestureParams: [
            "intent": [
                "method": "session/set_config_option",
                "params": ["configId": "effort", "value": "medium"],
            ],
        ]))
        let ticket = try #require(gestures.reserve(connection: 1, intent: intent))
        let pick = AgentPaneGesturePick(method: "session/set_config_option", params: [
            "configId": "thought_level",
            "value": "xhigh",
        ])
        #expect(!gestures.redeem(ticket, connection: 1, pick: pick))
    }

    @Test func aFastTicketRedeemsWhenTheOpenedHarnessUsesItsFastModeValueAlias() throws {
        let gestures = AgentPaneUserGestures()
        gestures.record()
        let intent = try #require(AgentPaneGestureIntent(gestureParams: [
            "intent": [
                "method": "session/set_config_option",
                "params": ["configId": "fast-mode", "value": "on"],
            ],
        ]))
        let ticket = try #require(gestures.reserve(connection: 1, intent: intent))
        let pick = AgentPaneGesturePick(method: "session/set_config_option", params: [
            "configId": "fast_mode",
            "value": "true",
        ])
        #expect(gestures.redeem(ticket, connection: 1, pick: pick))
    }
}
