import AppKit
import CmuxNextActions
import CmuxNextTestSupport
import Testing
@testable import CmuxNextAgentPane

@Suite(.serialized, .closesItsWindows)
@MainActor
struct AgentPaneSessionInfoMachineDropdownTests {
    @Test func menuOnlyMachineRowIsInteractiveDropdown() throws {
        let raw: [String: Any] = [
            "open": true, "width": 320.0, "top": 28.0, "side": 0.0, "label": "Session Info",
            "sections": [[
                "id": "environment", "group": "where", "title": "Environment",
                "bare": true, "open": true, "foldable": false,
                "rows": [[
                    "id": "machine", "symbol": "desktopcomputer", "title": "studio-mac", "trailing": "Local",
                    "menuLabel": "Place",
                    "menu": [
                        ["label": "Move to Cloud", "action": "environment.machine:move-cloud"],
                        ["label": "Move to workstation-1", "action": "environment.machine:move-remote:peer:workstation-1", "separatorBefore": true, "sectionTitle": "Remote"],
                    ],
                ]],
            ]],
        ]
        let model = try #require(AgentPaneSessionInfoModel.decode(raw))
        let store = AgentPaneSessionInfoStore()
        let panel = AgentPaneSessionInfoPanel(store: store)
        panel.frame = CGRect(x: 0, y: 0, width: 320, height: 240)
        store.update(model)
        panel.layoutSubtreeIfNeeded()
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let content = try #require(all(panel).compactMap { $0 as? AgentPaneSessionInfoContent }.first)
        let machine = try #require(content.lines.first { $0.line.title == "studio-mac" })
        #expect(machine.acceptsFirstResponder)
        #expect(machine.accessibilityRole() == .popUpButton)
        #expect(machine.line.menu.map(\.label) == ["Move to Cloud", "Move to workstation-1"])
        #expect(machine.line.menu[1].separatorBefore == true)
        #expect(machine.line.menu[1].sectionTitle == "Remote")
        // The trailing chevron indicator is owned by the row, so it must not create a duplicate Tab stop or VoiceOver button.
        let nestedButtons = all(machine).compactMap { $0 as? SessionInfoButtonView }
        #expect(nestedButtons.count == 1)
        #expect(!nestedButtons[0].acceptsFirstResponder)
        #expect(!nestedButtons[0].isAccessibilityElement())
    }

    @Test func moveToMachineAwaitsCompletionAndMapsRefusal() async throws {
        let model = AgentPaneModel(host: AgentPaneNoHost())
        var header = AgentPaneHeaderHooks(
            run: { _, _ in },
            tabState: { AgentPaneHeaderState() },
            moveTargets: { [AgentPaneMoveTarget(id: "peer:cloud-box", label: "cloud-box", status: "Connected", kind: "ssh")] },
            moveToMachine: { _, _ in true },
        )
        var finish: CheckedContinuation<AgentPaneMoveOutcome, Never>?
        header.moveToMachineCompleted = { _, _ in
            await withCheckedContinuation { finish = $0 }
        }
        model.header = header

        model.transport.gestures.record()
        var reply: [String: Any]?
        let inFlight = Task { @MainActor in
            reply = await model.respond(to: .moveToMachine("peer:cloud-box", session: "chat-1"))
        }
        await Task.yield()
        #expect(finish != nil)
        #expect(reply == nil)
        finish?.resume(returning: .completed)
        await inFlight.value
        let resolved = try #require(reply)
        #expect(resolved["ok"] as? Bool == true)
        let value = try #require(resolved["value"] as? [String: Any])
        #expect(value["ran"] as? Bool == true)
        #expect(value["completed"] as? Bool == true)

        header.moveToMachineCompleted = { _, _ in .refused("Peer rejected the move.") }
        model.header = header
        model.transport.gestures.record()
        let refused = await model.respond(to: .moveToMachine("peer:cloud-box", session: "chat-1"))
        #expect(refused["ok"] as? Bool != true)
        let error = try #require(refused["error"] as? [String: Any])
        let details = try #require(error["details"] as? [String: Any])
        #expect(details["reason"] as? String == "Peer rejected the move.")
    }

    @Test func synchronousRefusalReturnsRefusedNeverStarted() async throws {
        let registry = ActionRegistry(catalog: [
            ActionDescriptor(id: "agent.moveToMachine", title: "Move Chat to Machine", category: .other),
        ])
        registry.bindEffect("agent.moveToMachine") { _ in .refused("acpmux is unavailable.") }
        let outcome = await AgentPaneMoveOutcome.perform(
            on: registry,
            id: "agent.moveToMachine",
            invocation: ActionInvocation(origin: .user),
        )
        #expect(outcome == .refused("acpmux is unavailable."))

        // Through AgentPaneModel: synchronous refusal replies ok=false with details.reason (never { ran: true }).
        let model = AgentPaneModel(host: AgentPaneNoHost())
        var header = AgentPaneHeaderHooks(
            run: { _, _ in },
            tabState: { AgentPaneHeaderState() },
            moveTargets: { [AgentPaneMoveTarget(id: "peer:cloud-box", label: "cloud-box", status: "Connected", kind: "ssh")] },
            moveToMachine: { _, _ in true },
        )
        header.moveToMachineCompleted = { _, _ in
            await AgentPaneMoveOutcome.perform(on: registry, id: "agent.moveToMachine", invocation: ActionInvocation(origin: .user))
        }
        model.header = header
        model.transport.gestures.record()
        let reply = await model.respond(to: .moveToMachine("peer:cloud-box", session: "chat-1"))
        #expect(reply["ok"] as? Bool != true)
        let error = try #require(reply["error"] as? [String: Any])
        let details = try #require(error["details"] as? [String: Any])
        #expect(details["reason"] as? String == "acpmux is unavailable.")

        // Async waiting action stays interactive (!isCapturingRefusal) and resolves to .completed.
        var sawInteractive = false
        registry.bindEffect("agent.moveToMachine") { _ in
            sawInteractive = !registry.isCapturingRefusal
            return .waiting(.externalProcess) { nil }
        }
        let completed = await AgentPaneMoveOutcome.perform(
            on: registry,
            id: "agent.moveToMachine",
            invocation: ActionInvocation(origin: .user),
        )
        #expect(sawInteractive)
        #expect(completed == .completed)
    }
}

private actor AgentPaneNoHost: AgentPaneHostProviding {
    func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
}
