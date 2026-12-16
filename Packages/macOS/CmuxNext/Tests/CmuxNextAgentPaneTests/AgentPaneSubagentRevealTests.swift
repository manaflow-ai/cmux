import AppKit
import CmuxNextDesign
import CmuxNextPages
import Foundation
import Testing
@testable import CmuxNextAgentPane

@Suite(.serialized)
@MainActor
struct AgentPaneSubagentRevealTests {
    private actor MockHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake {
            AgentPaneHandshake(transport: .mock, sessionId: sessionId)
        }
    }

    /// A `revealTurn` arriving while `ready` is suspended (e.g. awaiting `wakeSource` before setting
    /// `hasHandshake = true`) must be picked up by that handshake rather than stranded in `pendingRevealTurn`
    /// while the page opens on the parent chat.
    @Test func revealTurnArrivingWhileHandshakeAwaitsWakeIsStillDelivered() async throws {
        let session = "s-inflight-\(UUID().uuidString.prefix(8))"
        let model = AgentPaneModel(host: MockHost(), sessionId: session)
        let file = try #require(AgentPageTestRoot.page)
        let view = try #require(AgentPaneView(model: model, source: .bundled(file), pageHost: false, chromium: nil))
        defer { view.close() }
        var scripts: [String] = []
        view.evaluateScript = { scripts.append($0) }

        SubagentTabTitles.shared.name("agent-inflight", of: session, title: "CI Watcher", tone: 3)

        var releaseWake: CheckedContinuation<AgentPaneWakeState?, Never>?
        var wakeStarted: CheckedContinuation<Void, Never>?
        let started = Task {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                wakeStarted = cont
            }
        }
        model.wakeSource = {
            wakeStarted?.resume()
            wakeStarted = nil
            return await withCheckedContinuation { (cont: CheckedContinuation<AgentPaneWakeState?, Never>) in
                releaseWake = cont
            }
        }

        var reply: [String: Any] = [:]
        let readyTask = Task {
            reply = await model.respond(to: AgentPaneRequest(body: ["method": "ready", "params": [:]]))
        }
        await started.value

        // Handshake is now mid-flight: `hasHandshake` is still false while `wakeSource` suspends.
        #expect(!model.hasHandshake)
        view.revealTurn("subagent:agent-inflight")
        releaseWake?.resume(returning: nil)

        await readyTask.value
        let value = try #require(reply["value"] as? [String: Any], "\(reply)")
        #expect(model.hasHandshake)
        #expect(value["revealTurn"] as? String == "subagent:agent-inflight")
        #expect(value["subagentPane"] as? String == "agent-inflight")
        #expect(value["subagentTone"] as? Int == 3)
        #expect(model.pendingRevealTurn == nil)
        #expect(model.shownSubagent == AgentPaneShownSubagent(subagent: "agent-inflight", session: session))
        #expect(scripts.isEmpty, "delivered in the handshake reply, not dropped via pre-bridge script")
    }

    /// When `earlyOpen` completes `ready` before `pane.js` installs `window.cmuxAcpmuxBridge`,
    /// a live script `revealTurn` must queue onto `window.__cmuxPendingRevealTurn` instead of
    /// silently no-oping on `window.cmuxAcpmuxBridge?.revealTurn?.(...)`.
    @Test func legacyScriptRevealTurnQueuesPendingRevealBeforeBridgeMounts() async throws {
        let session = "s-early-\(UUID().uuidString.prefix(8))"
        let model = AgentPaneModel(host: MockHost(), sessionId: session)
        let file = try #require(AgentPageTestRoot.page)
        let view = try #require(AgentPaneView(model: model, source: .bundled(file), pageHost: false, chromium: nil))
        defer { view.close() }
        var scripts: [String] = []
        view.evaluateScript = { scripts.append($0) }
        SubagentTabTitles.shared.name("agent-early", of: session, title: "Early Subagent", tone: 2)

        _ = await model.respond(to: AgentPaneRequest(body: ["method": "ready", "params": [:]]))
        #expect(model.hasHandshake)

        view.revealTurn("subagent:agent-early")
        let script = try #require(scripts.last)
        #expect(script.contains("cmuxAcpmuxBridge?.revealTurn"))
        #expect(script.contains("__cmuxPendingRevealTurn"))
        #expect(script.contains("subagent:agent-early"))
        #expect(script.contains(session))
        #expect(script.contains(", 2)"))
    }

    /// On the shared page host, `AgentPageEvent.revealTurn` carries tone and session for subagent
    /// reveals (preserving `.string` for plain turns), and `currentEvents` replays the active
    /// `shownSubagent` so a late subscriber or buffer overflow never falls back to the parent chat.
    @Test func pageHostRevealEventCarriesToneAndSessionAndReplaysShownSubagent() async throws {
        let session = "s-pagehost-\(UUID().uuidString.prefix(8))"
        let plain = AgentPageEvent.revealTurn("turn-42")
        #expect(plain.value == .string("turn-42"))

        // Plain turns keep `.string` encoding for backward compatibility; subagent reveals carry tone and session.
        #expect(plain.kind == "revealTurn")
        let subagentEvent = AgentPageEvent.revealTurn("subagent:agent-1", tone: 4, session: session)
        #expect(subagentEvent.value["turn"] == .string("subagent:agent-1"))
        #expect(subagentEvent.value["tone"] == .number(4))
        #expect(subagentEvent.value["session"] == .string(session))

        let model = AgentPaneModel(host: MockHost(), sessionId: session)
        let file = try #require(AgentPageTestRoot.page)
        let view = try #require(AgentPaneView(model: model, source: .bundled(file), pageHost: true, chromium: nil))
        defer { view.close() }
        SubagentTabTitles.shared.name("agent-1", of: session, title: "Reviewer", tone: 4)

        model.shownSubagent = AgentPaneShownSubagent(subagent: "agent-1", session: session)
        let replayed = try #require(AgentPanePageHost.currentEvents(view).first { $0.kind == "revealTurn" })
        #expect(replayed.value["turn"] == .string("subagent:agent-1"))
        #expect(replayed.value["tone"] == .number(4))
        #expect(replayed.value["session"] == .string(session))

        model.shownSubagent = nil
        #expect(!AgentPanePageHost.currentEvents(view).contains { $0.kind == "revealTurn" })
    }
}
