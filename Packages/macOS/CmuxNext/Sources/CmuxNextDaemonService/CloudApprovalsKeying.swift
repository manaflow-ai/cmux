public import CmuxNextAgentPane
public import CmuxNextCloud
public import Foundation
import os

/// The one verifier for a Cloud machine's remote approvals (cx-0q7o slices 2d/2e): new person key, keyed start, the
/// person_holds proof checked against the key, bind only while the start's scope is current. The key goes only into
/// the keyed start's body stream (never argv, env, a file, a log or a retry). Domain code, out of CmuxNextApp, which
/// only builds the route and the scope fence.
public struct CloudApprovalsKeying {
    public init() {}
    /// The keyed start and the person_holds check of one route.
    public struct Route {
        public let keyedStart: (_ machine: String, _ keyLineLength: Int, _ writeKey: (OutputStream) -> Bool) async throws -> String
        public let personHolds: (_ machine: String, _ nonce: String) async throws -> (instance: String, proof: String)
        public let failure: (CloudAPIError) -> AgentPaneRemoteApprovals.Failure
        /// The keyed start that asks the person_holds check in its own exec and may refuse a restart (cmux#73990); nil: none.
        public let enroll: ((_ machine: String, _ keyLineLength: Int, _ nonce: String, _ writeKey: (OutputStream) -> Bool) async throws -> CloudOwnerAPIClient.KeyedStart)?

        public init(keyedStart: @escaping (_ machine: String, _ keyLineLength: Int, _ writeKey: (OutputStream) -> Bool) async throws -> String,
                    personHolds: @escaping (_ machine: String, _ nonce: String) async throws -> (instance: String, proof: String),
                    failure: @escaping (CloudAPIError) -> AgentPaneRemoteApprovals.Failure,
                    enroll: ((_ machine: String, _ keyLineLength: Int, _ nonce: String, _ writeKey: (OutputStream) -> Bool) async throws -> CloudOwnerAPIClient.KeyedStart)? = nil) {
            self.keyedStart = keyedStart
            self.personHolds = personHolds
            self.failure = failure
            self.enroll = enroll
        }

        /// The cmux-next API Worker's acpmux routes through `owner` (enroll asks no restart).
        public static func worker(_ owner: CloudOwnerAPIClient, errorText: @escaping (CloudAPIError) -> String) -> Route {
            Route(
                keyedStart: { machine, length, write in try await owner.acpmuxKeyedStart(machine, keyLineLength: length, writeKey: write) },
                personHolds: { machine, nonce in try await owner.acpmuxPersonHolds(machine, nonce: nonce) },
                failure: { CloudStrings.approvalsFailure($0, text: errorText) },
                enroll: { machine, length, nonce, write in try await owner.acpmuxKeyedStart(machine, keyLineLength: length, nonce: nonce, mayRestart: false, writeKey: write) }
            )
        }
    }

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.cloud")

    /// Restarts `machine`'s acpmux with a new key: new key, keyed start, a fresh nonce, the proof checked against the
    /// key, bind (only while `stillCurrent`). Nil on success, else what failed.
    public static func restart(machine: String, route: Route, stillCurrent: @escaping () -> Bool) async -> AgentPaneRemoteApprovals.Failure? {
        AcpmuxRemotePersonKeys.shared.drop(machine: machine)
        guard let key = AcpmuxSecretKey() else { return .noRandomness }
        do {
            let instance = try await route.keyedStart(machine, AcpmuxSecretKey.lineLength) { key.writeLine(to: $0) }
            guard let nonce = AcpmuxSecretKey.newNonce() else { return .noRandomness }
            // The answer only a run that holds this key can give; the service relays it and cannot make it.
            let held = try await route.personHolds(machine, nonce)
            guard held.instance == instance, key.holds(proof: held.proof, instance: instance, nonce: nonce) else { return .keyNotHeld }
            guard AcpmuxRemotePersonKeys.shared.bind(machine: machine, instance: instance, key: key, if: stillCurrent) else { return .notSingleOwner }
            logger.info("remote approvals on for Cloud machine \(machine, privacy: .public)")
            return nil
        } catch let error as CloudAPIError {
            return route.failure(error)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// cmux#73990: `machine`'s running daemon takes a new key in one call that restarts nothing and carries the
    /// person_holds proof (no status read first: nothing can stop an agent). True when bound; false when it failed; nil
    /// when the route has no enroll, the machine takes a key only by a restart, or the service is older than this call
    /// (the caller goes on as before).
    public static func enroll(machine: String, route: Route, stillCurrent: @escaping () -> Bool) async -> Bool? {
        guard let enroll = route.enroll else { return nil }
        AcpmuxRemotePersonKeys.shared.drop(machine: machine)
        guard let key = AcpmuxSecretKey(), let nonce = AcpmuxSecretKey.newNonce() else { return false }
        do {
            let started = try await enroll(machine, AcpmuxSecretKey.lineLength, nonce) { key.writeLine(to: $0) }
            let instance = started.instance
            if let holds = started.holds {
                // The answer only a run that holds this key can give, from the keyed start's own exec: a wrong one is never asked again.
                guard holds.instance == instance, key.holds(proof: holds.proof, instance: instance, nonce: nonce) else { return false }
            } else {
                guard let again = AcpmuxSecretKey.newNonce() else { return false }
                let held = try await route.personHolds(machine, again)
                guard held.instance == instance, key.holds(proof: held.proof, instance: instance, nonce: again) else { return false }
            }
            guard AcpmuxRemotePersonKeys.shared.bind(machine: machine, instance: instance, key: key, if: stillCurrent) else { return false }
            logger.info("remote approvals on for Cloud machine \(machine, privacy: .public) (enroll)")
            return true
        } catch let error as CloudAPIError {
            return fallsBack(error) ? nil : false
        } catch {
            return false
        }
    }

    /// The keyed start's refusals after which a start keys the machine as before: a daemon that takes the key only by a
    /// restart, and a service older than the enroll ask (its route refuses a body past the key line).
    nonisolated public static func fallsBack(_ error: CloudAPIError) -> Bool {
        guard case let .http(status, code, _, _, _) = error else { return false }
        return code == "cloud.acpmux.needs_restart" || (status == 400 && code == "validation.invalid")
    }
}
