import CmuxNextCloud
import CmuxNextSettings
import Foundation

/// Only this Mac can answer the platform's install-bound challenge. Neither the page nor a Cloud guest
/// supplies a challenge, device token, origin or team. A proof never opts anyone into shared data.
nonisolated struct MacInferenceProof: Sendable {
    typealias Request = @Sendable (String, Data) async throws -> (status: Int, body: Data)
    let request: Request
    let deviceToken: @Sendable () async throws -> Data
    let current: @Sendable () async -> Bool

    enum Result: Equatable, Sendable { case unavailable, ready, verified }

    /// A live install read also records this Mac login for the control plane's account reads.
    /// A status-only read stops there, even if the server says a proof will be needed.
    func run(verify: Bool) async -> Result {
        do {
            let (status, retention) = try await send("retention")
            guard status == 200, retention["active"]?.boolValue != nil else { return .unavailable }
            if retention["hardware_verified"]?.boolValue == true { return .verified }
            guard verify, retention["hardware_attestation_required"]?.boolValue == true,
                  retention["active"]?.boolValue == true || (retention["zdr_trial"]?["remaining"]?.intValue ?? 0) > 0 else { return .ready }
            for attempt in 0...1 {
                let (issued, reply) = try await send("device/challenge", Data("{}".utf8))
                guard issued == 200, let challenge = reply["challenge"]?.stringValue, (16...200).contains(challenge.utf8.count),
                      let expiry = reply["expires_at"]?.intValue, Double(expiry) > Date().timeIntervalSince1970 * 1_000 else { return .unavailable }
                try await checkCurrent()
                let token = try await deviceToken().base64EncodedString()
                guard (16...8192).contains(token.utf8.count) else { return .unavailable }
                let proof = try JSONEncoder().encode(["challenge": challenge, "device_token": token])
                let (code, answer) = try await send("device/attest", proof)
                if code == 403, attempt == 0, answer["error"]?["code"]?.stringValue == "inference.device.challenge" { continue }
                guard code == 200, answer["verified"]?.boolValue == true, answer["hardware_blocked"]?.boolValue == false,
                      answer["method"]?.stringValue == "devicecheck" else { return .unavailable }
                return .verified
            }
        } catch {
            // DeviceCheck and transport errors must not expose the challenge, the credential or the device token.
        }
        return .unavailable
    }

    private func checkCurrent() async throws {
        guard await current(), !Task.isCancelled else { throw CancellationError() }
    }

    private func send(_ path: String, _ body: Data = Data()) async throws -> (Int, JSONValue) {
        try await checkCurrent()
        let reply = try await request("v1/inference/" + path, body)
        try await checkCurrent()
        return (reply.status, try JSONValue.parse(reply.body))
    }
}

/// One in-flight enrollment per signed-in account. An account change cancels the old work. The only
/// cached result is that the install has introduced itself, never eligibility, consent or a device token.
@MainActor
final class MacInferenceVerification {
    typealias Account = [String?]
    private var prepared: (account: Account, until: ContinuousClock.Instant)?
    private var pending: (id: UUID, account: Account, verify: Bool, task: Task<MacInferenceProof.Result, Never>)?

    func cancel() {
        pending?.task.cancel()
        pending = nil
        prepared = nil
    }

    func run(account: Account, verify: Bool, work: @escaping @Sendable () async -> MacInferenceProof.Result) async -> Bool {
        if !verify, let prepared, prepared.account == account, prepared.until > .now { return false }
        if let flight = pending {
            if flight.account != account {
                cancel()
            } else if flight.verify || !verify {
                let result = await flight.task.value
                return !flight.task.isCancelled && result == .verified
            } else {
                // A status-only read cannot satisfy a simultaneous request to verify.
                flight.task.cancel()
            }
        }
        let id = UUID()
        // task-owner: cancel() on account changes, sign-out, policy disablement and shutdown.
        let task = Task {
            // timeout: leave room inside the auth.token deadline for its install mint and reply.
            await CloudFirstAnswer.value(within: .seconds(verify ? 14 : 5), otherwise: .unavailable, work)
        }
        pending = (id, account, verify, task)
        let result = await task.value
        guard pending?.id == id else { return false }
        pending = nil
        if result != .unavailable { prepared = (account, .now + .seconds(86_400)) }
        return result == .verified
    }
}
