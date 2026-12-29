public import CmuxNextDaemon
import CmuxNextCompat
import Foundation

public typealias AgentPaneRemoteControl = CmuxNextDaemon.AgentPaneRemoteControl

extension AgentPaneRemoteControl {
    private func registerView(_ view: AgentPaneView) {
        register(view) { [weak view] control in
            guard let view else { return }
            view.shownPushes.push("remoteControl", to: view) { [weak control] shown in
                guard let control else { return }
                let state = control.state()
                shown.deliver([Self.event(state)], scripts: [Self.script(state)])
            }
        }
    }

    /// The switch, read now, as a page host event; `view` then also gets every change.
    func event(for view: AgentPaneView) -> AgentPageEvent {
        registerView(view)
        return Self.event(state())
    }

    static func event(_ state: State?) -> AgentPageEvent {
        AgentPageEvent(kind: "remoteControl", value: state.map { ["on": .bool($0.on)] } ?? .null)
    }

    /// Pushes the switch, read now, to `view`'s page (the legacy host's handshake); `view` then also
    /// gets every change.
    func push(to view: AgentPaneView) {
        registerView(view)
        let current = state()
        view.deliver([Self.event(current)], scripts: [Self.script(current)])
    }

    /// The script that gives a legacy-host page the switch (`applyRemoteControl`, App.tsx).
    static func script(_ state: State?) -> String {
        "window.cmuxAcpmuxBridge?.applyRemoteControl?.(\(event(state).value.compactText));"
    }

    /// `pane.setRemoteControl {on}`: only the person's own click on the switch, for a chat on this
    /// Mac while the switch is shown. It writes the app-wide switch, whichever chat it came from.
    @MainActor
    static func reply(on: Bool, in model: AgentPaneModel, userGesture: Bool) async -> [String: Any] {
        guard !model.remoteChat, let control = model.remoteControl, control.state() != nil,
              let set = control.set else {
            return AgentPaneModel.unsupported("pane.setRemoteControl")
        }
        // Which phones reach this Mac is the person's call: a page script cannot make a gesture.
        guard userGesture || model.transport.gestures.consume() else {
            return AgentPaneModel.transportFailure(.gestureRequired)
        }
        do {
            try await set(on)
            return AgentPaneReply.success()
        } catch {
            return AgentPaneReply.failure(code: "settings_write_failed", message: error.localizedDescription)
        }
    }
}
