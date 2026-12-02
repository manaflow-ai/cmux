import AppKit
public import Foundation

/// The page's `host` calls, `{type:"host", id, method, params?}`, answered
/// `{type:"host", id, ok, value?, message?}` by this app itself and never forwarded to the engine.
/// Only network access (``EngineNetworkAccess``) answers them today; with none, every call is refused.
extension EngineBridge {
    /// A page message that is not a socket or HTTP message: a `host` call, else an error.
    func otherMessage(type: String, id: String, body: [String: Any]) {
        guard type == "host" else { return deliver(["type": "error", "id": id, "message": "unknown message type"]) }
        hostCall(id: id, body: body)
    }

    private func hostCall(id: String, body: [String: Any]) {
        guard !hostCalls.running.keys.contains(id), hostCalls.running.count < 8 else {
            return deliver(["type": "host", "id": id, "ok": false, "message": EngineNetworkStrings.tooManyRequests])
        }
        guard let method = body["method"] as? String, method.hasPrefix("networkAccess."),
              let networkAccess = hostCalls.networkAccess else {
            return deliver(["type": "host", "id": id, "ok": false, "message": EngineNetworkStrings.unsupported])
        }
        // The params cross to the actor as JSON (a dictionary of Any is not Sendable).
        let params = body["params"] as? [String: Any]
        let encoded = params.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        // Turning network access on asks the person here, natively: a script in the page alone never opens the engine to the network.
        let confirm = method == "networkAccess.setMode" && params?["mode"] as? String == "network-accessible"
        // task-owner: kept in `hostCalls` and cancelled by uninstall()
        hostCalls.running[id] = Task { [weak self] in
            let answer: [String: Any]
            do {
                // Cancelled: answer the unchanged state, so the switch stays off without an error.
                var confirmed = true
                if confirm {
                    guard let self else { throw EngineNetworkAccessError.notConfirmed }
                    confirmed = try await self.confirmNetworkAccess()
                }
                let data = confirmed
                    ? try await networkAccess.call(method: method, params: encoded)
                    : try await networkAccess.call(method: "networkAccess.getState", params: nil)
                let value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
                answer = ["type": "host", "id": id, "ok": true, "value": value]
            } catch {
                answer = ["type": "host", "id": id, "ok": false, "message": error.localizedDescription]
            }
            guard let self, self.hostCalls.running.removeValue(forKey: id) != nil else { return }
            self.deliver(answer)
        }
    }
}

extension EngineBridge {
    /// Asks the person, in a sheet on the page's window, to turn network access on. False when
    /// they cancel or the page has no window; busy while another such sheet is open.
    fileprivate func confirmNetworkAccess() async throws -> Bool {
        guard !hostCalls.confirming else { throw EngineNetworkAccessError.busy }
        guard let window = webView?.window else { return false }
        hostCalls.confirming = true
        defer { hostCalls.confirming = false }
        // dialog-keys-exempt: CmuxNextEngine reaches no CmuxDialogCenter (it depends on CmuxNextCompat only); move the confirmation behind a host seam the agent pane fills
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = EngineNetworkStrings.confirmTitle
        alert.informativeText = EngineNetworkStrings.confirmBody
        alert.addButton(withTitle: EngineNetworkStrings.confirmTurnOn)
        alert.addButton(withTitle: EngineNetworkStrings.confirmCancel)
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { continuation.resume(returning: $0 == .alertFirstButtonReturn) }
        }
    }
}

/// The bridge's `host` calls in flight, and what answers them.
@MainActor
final class EngineHostCalls {
    let networkAccess: EngineNetworkAccess?
    var running: [String: Task<Void, Never>] = [:]
    /// A network access confirmation sheet is open.
    var confirming = false

    init(networkAccess: EngineNetworkAccess?) {
        self.networkAccess = networkAccess
    }

    func cancelAll() {
        for call in running.values { call.cancel() }
        running.removeAll()
    }
}
