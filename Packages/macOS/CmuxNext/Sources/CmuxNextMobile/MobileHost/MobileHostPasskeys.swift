import Foundation

/// One browser tab's passkey request for an approved iPhone (hostd `passkey_request`,
/// cmux-mobile-host `passkey.rs`), after the person chose "Use iPhone" on this Mac.
public struct MobileHostPasskeyAsk: Sendable, Equatable, CustomStringConvertible {
    public enum Kind: String, Sendable { case get, create }

    public let kind: Kind
    /// The requesting frame's origin, from Chromium.
    public let origin: String
    public let rpID: String
    /// From Chromium: hostd refuses a cross-origin frame.
    public let crossOrigin: Bool
    /// `PublicKeyCredential{Request,Creation}OptionsJSON`, as the page gave it.
    public let optionsJSON: String

    public init(kind: Kind, origin: String, rpID: String, crossOrigin: Bool, optionsJSON: String) {
        self.kind = kind
        self.origin = origin
        self.rpID = rpID
        self.crossOrigin = crossOrigin
        self.optionsJSON = optionsJSON
    }

    public var description: String { "MobileHostPasskeyAsk(\(kind.rawValue) \(rpID))" }
}

/// How a passkey ask ended. hostd checked an answer against the request; Chromium checks it again.
public enum MobileHostPasskeyOutcome: Sendable, Equatable {
    /// `{Registration,Authentication}ResponseJSON`. Never logged.
    case answer(responseJSON: String)
    /// `passkey.rs` `Reason`: `declined`, `expired`, `phone_gone`, ...
    case failed(reason: String)
}

/// The supervisor's passkey state: the switch and the asks hostd has not ended yet.
struct MobileHostPasskeyAsks {
    /// Off until the app says, replayed to each hostd launch.
    var enabled = false
    /// Never reused, across hostd launches too: a late line of an old hostd names no newer ask.
    var last: UInt64 = 0
    var waiting: [UInt64: CheckedContinuation<MobileHostPasskeyOutcome, Never>] = [:]
}

extension MobileHostSupervisor {
    /// Whether an approved iPhone may answer this Mac's passkey requests: kept for each new hostd and
    /// sent to the running one now. Off, hostd ends a live request and every phone's channel.
    public func setPasskeyApproval(enabled: Bool) {
        passkeys.enabled = enabled
        process?.send(MobileHostLaunch.passkeyApprovalLine(enabled: enabled))
    }

    func sendPasskeyApproval(to child: MobileHostProcess) {
        child.send(MobileHostLaunch.passkeyApprovalLine(enabled: passkeys.enabled))
    }

    /// Shows `ask` on the approved iPhones that listen, and returns how it ended. Cancelling the task
    /// withdraws it: the phone's sheet closes.
    public func askPasskey(_ ask: MobileHostPasskeyAsk) async -> MobileHostPasskeyOutcome {
        guard passkeys.enabled, let process else { return .failed(reason: "no_phone") }
        passkeys.last &+= 1
        let request = passkeys.last
        guard let line = MobileHostLaunch.passkeyRequestLine(request: request, ask: ask) else { return .failed(reason: "bad_request") }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiting in
                guard !Task.isCancelled else { return waiting.resume(returning: .failed(reason: "cancelled")) }
                passkeys.waiting[request] = waiting
                process.send(line)
            }
        } onCancel: {
            // task-owner: one hop to the actor that holds the ask; nothing to do when it already ended.
            Task { await self.withdrawPasskey(request) }
        }
    }

    private func withdrawPasskey(_ request: UInt64) {
        guard let waiting = passkeys.waiting.removeValue(forKey: request) else { return }
        process?.send(MobileHostLaunch.passkeyCancelLine(request: request))
        waiting.resume(returning: .failed(reason: "cancelled"))
    }

    /// hostd's `passkey_answer` or `passkey_failed`.
    func passkeyEnded(_ request: UInt64, _ outcome: MobileHostPasskeyOutcome) {
        passkeys.waiting.removeValue(forKey: request)?.resume(returning: outcome)
    }

    /// hostd is gone: no ask it held ends any more.
    func endPasskeys() {
        let waiting = passkeys.waiting.values
        passkeys.waiting = [:]
        waiting.forEach { $0.resume(returning: .failed(reason: "phone_gone")) }
    }
}

extension MobileHostLaunch {
    static func passkeyApprovalLine(enabled: Bool) -> Data {
        anyLine(["type": "passkey_approval", "enabled": enabled])
    }

    /// Nil when the options are not a JSON object.
    static func passkeyRequestLine(request: UInt64, ask: MobileHostPasskeyAsk) -> Data? {
        guard let options = try? JSONSerialization.jsonObject(with: Data(ask.optionsJSON.utf8)) as? [String: Any] else { return nil }
        var line: [String: Any] = ["type": "passkey_request", "request": request, "kind": ask.kind.rawValue,
                                   "origin": ask.origin, "rp_id": ask.rpID, "cross_origin": ask.crossOrigin, "options": options]
        if let timeout = options["timeout"] as? Double, timeout > 0, timeout < 1e9 { line["timeout_ms"] = UInt64(timeout) }
        return anyLine(line)
    }

    static func passkeyCancelLine(request: UInt64) -> Data {
        anyLine(["type": "passkey_cancel", "request": request])
    }
}

extension MobileHostEvent {
    /// The `response` object of a `passkey_answer` line, as JSON with its own key names.
    static func passkeyResponse(line: some StringProtocol) -> String? {
        let object = try? JSONSerialization.jsonObject(with: Data(String(line).utf8)) as? [String: Any]
        guard let response = object?["response"] as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: response, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
