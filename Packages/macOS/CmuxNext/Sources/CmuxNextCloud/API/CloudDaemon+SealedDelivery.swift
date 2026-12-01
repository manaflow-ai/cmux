public import CmuxNextDaemon
public import Foundation
public import Observation
import os

private let gitHubCarryLogger = Logger(subsystem: "com.cmuxterm.app.next", category: "cloud.github")

/// Secrets sealed end to end to a Cloud machine (design/cloud-carrier.md, item 5):
/// the bundled cmux (`cmux carrier secrets`, cmux-tui `carrier/secrets.rs`) dials the machine's
/// carrier, seals each value with HPKE (with the time it was sealed) to the daemon key the session
/// pinned, and sends it as a
/// `secrets-v1` request the machine's daemon opens and writes 0600. This only forwards: one JSON request
/// on the child's stdin (values and the credential never go in argv or the environment), one JSON line back.
extension CloudDaemon {
    /// The machine's answer: how many secrets it wrote, or why it refused.
    public enum SealedDelivery: Sendable, Equatable {
        case wrote(Int)
        /// `code` is a dial step (`ticket`, `relay`, `parked_timeout`, `handshake`), `timeout` (the deadline passed after the dial), `unsupported` (a machine
        /// without `secrets-v1`), `refused` (with the machine's fixed `refusal`: `bad-name`, `replay`,
        /// `stale`, the retryable `busy`, ...), `bad_request` or `transport`. Never a value or a machine's own text.
        case failed(code: String, refusal: String?, retryable: Bool)
    }

    /// Replaces the machine's `~/.config/cmux/machine-secrets.env` with exactly `values`.
    public func deliverSealedSecrets(_ id: String, values: [(name: String, value: String)]) async throws -> SealedDelivery {
        try await sealed(id, [
            "op": "replace-machine-secrets",
            "values": values.map { ["name": $0.name, "value": $0.value] },
        ])
    }

    /// What carrying the person's GitHub login to a machine did (`git-host-tokens-v1`, `cmux carrier secrets`
    /// `use-github-login`): the bundled cmux reads this Mac's own `gh` login itself, so its token never passes
    /// through the app.
    public enum GitHubLoginCarry: Sendable, Equatable {
        /// The machine has it; `login` is its GitHub login when gh said.
        case carried(login: String?)
        /// This Mac has no gh login for github.com.
        case noLogin
        /// The machine was not reached or refused (an older machine says `unsupported`).
        case failed(code: String)
        /// Removed from the machine (`forget`).
        case forgotten
    }

    /// Carries this Mac's own gh login to machine `id` (Leo, 2026-11-25: "Convienient beats all. Just make good
    /// ui for it so people flow."). Bounded by `deadline`: a start never waits on it longer.
    /// nil, with nothing sent, when `on` is false (`cloud.useMyGitHubLogin` off).
    /// `CMUX_GITHUB_LOGIN_SYNC=1` (RFD 0241): the bundled cmux decides (`sync-github-login`), `on` false too;
    /// `policyOff` (an administrator's policy, not the person, turned it off) goes as `policy_off`.
    public func carryGitHubLogin(_ id: String, if on: Bool, policyOff: Bool = false, deadline: Duration = .seconds(25)) async -> GitHubLoginCarry? {
        let sync = ProcessInfo.processInfo.environment["CMUX_GITHUB_LOGIN_SYNC"] == "1"
        return on || sync ? await carryGitHubLogin(id, fields: sync ? ["op": "sync-github-login", "setting": Self.gitHubLoginSetting(on: on, policyOff: policyOff)] : ["op": "use-github-login"], deadline: deadline) : nil
    }

    /// The `setting` field of `sync-github-login`: `on`, `off` (the person's), or `policy_off`.
    static func gitHubLoginSetting(on: Bool, policyOff: Bool) -> String {
        on ? "on" : policyOff ? "policy_off" : "off"
    }

    private func carryGitHubLogin(_ id: String, fields: [String: any Sendable], deadline: Duration) async -> GitHubLoginCarry? {
        let answer: [String: Any]
        do { answer = try await sealedLine(id, fields, deadline: deadline) } catch {
            gitHubCarryLogger.warning("carryGitHubLogin(\(id, privacy: .public)): failed (transport: \(String(describing: error), privacy: .public))")
            return .failed(code: "transport")
        }
        if let entry = GitHubLoginStates.Entry(answer: answer) {
            await gitHubLogins.record(id, entry)
        }
        if let carry = answer["carry"] as? String { return carry == "forgotten" ? .forgotten : nil }
        if answer["ok"] as? Bool == true {
            let login = answer["login"] as? String
            gitHubCarryLogger.info("carryGitHubLogin(\(id, privacy: .public)): carried (login: \(login ?? "unknown", privacy: .public))")
            return .carried(login: login)
        }
        let code = answer["error_code"] as? String ?? "transport"
        if code == "no_gh_login" {
            gitHubCarryLogger.info("carryGitHubLogin(\(id, privacy: .public)): no local gh login")
            return .noLogin
        }
        gitHubCarryLogger.warning("carryGitHubLogin(\(id, privacy: .public)): failed (\(code, privacy: .public))")
        return .failed(code: code)
    }

    /// Removes the person's carried GitHub login from machine `id`.
    public func forgetGitHubLogin(_ id: String) async -> GitHubLoginCarry {
        let answer: [String: Any]
        do { answer = try await sealedLine(id, ["op": "replace-git-host-token", "host": "github.com"], deadline: .seconds(60)) } catch {
            return .failed(code: "transport")
        }
        return answer["ok"] as? Bool == true ? .forgotten : .failed(code: answer["error_code"] as? String ?? "transport")
    }

    /// One `carrier secrets` request with its own deadline; its answer line as an object.
    private func sealedLine(_ id: String, _ fields: [String: any Sendable], deadline: Duration) async throws -> [String: Any] {
        guard let machineIO else { throw CloudAPIError.transport("this build has no bundled cmux") }
        let access: String
        do { access = try await tokens().access } catch { throw CloudAPIError.notSignedIn }
        var request = fields
        request["api"] = baseURL.absoluteString
        request["credential"] = access
        if let team = await teamID(), Self.isPlatformTeam(team) { request["team"] = team }
        let input = try JSONSerialization.data(withJSONObject: request)
        let millis = max(1_000, Int(deadline.components.seconds) * 1_000)
        let output = try await CloudMachineIO.run(machineIO.binary, arguments: ["carrier", "secrets", "--machine", id, "--deadline-ms", String(millis)],
                                                  stdin: input, timeout: deadline + .seconds(10), work: machineIO.work)
        guard let line = output.split(separator: UInt8(ascii: "\n")).last(where: { !$0.isEmpty }),
              let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { return [:] }
        return object
    }

    /// The carrier's one deadline (180 s) and the child's own exit after it.
    static let sealedDeliveryTimeout: Duration = .seconds(200)

    private func sealed(_ id: String, _ fields: [String: any Sendable]) async throws -> SealedDelivery {
        guard let machineIO else { throw CloudAPIError.transport("this build has no bundled cmux") }
        let access: String
        do { access = try await tokens().access } catch { throw CloudAPIError.notSignedIn }
        var request = fields
        request["api"] = baseURL.absoluteString
        request["credential"] = access
        // The machine's team, as `cmux carrier dial --team` sends it: a shared team's machine needs it.
        // Only a platform team id (`team_` and 20 lowercase hex digits); the child refuses anything else.
        if let team = await teamID(), Self.isPlatformTeam(team) { request["team"] = team }
        let input = try JSONSerialization.data(withJSONObject: request)
        let output: Data
        do {
            output = try await CloudMachineIO.run(machineIO.binary, arguments: ["carrier", "secrets", "--machine", id],
                                                  stdin: input, timeout: Self.sealedDeliveryTimeout, work: machineIO.work)
        } catch is CloudMachineIO.NoAnswer {
            return .failed(code: "transport", refusal: nil, retryable: true)
        }
        return Self.sealedAnswer(output)
    }

    /// `team_` and 20 lowercase hex digits (cmux-platform's team id).
    static func isPlatformTeam(_ id: String) -> Bool {
        guard id.hasPrefix("team_") else { return false }
        let tail = id.utf8.dropFirst(5)
        return tail.count == 20 && tail.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    /// The child's last stdout line as an answer; anything else is `transport`.
    static func sealedAnswer(_ output: Data) -> SealedDelivery {
        guard let line = output.split(separator: UInt8(ascii: "\n")).last(where: { !$0.isEmpty }),
              let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else {
            return .failed(code: "transport", refusal: nil, retryable: true)
        }
        if object["ok"] as? Bool == true {
            if let count = object["count"] as? Int { return .wrote(count) }
        }
        return .failed(code: object["error_code"] as? String ?? "transport", refusal: object["refusal"] as? String,
                       retryable: object["retryable"] as? Bool ?? false)
    }
}

/// Each machine's GitHub login state as the last `sync-github-login` answered (RFD 0241, Settings states):
/// the bundled cmux's reconciler decides `state`, `label` and `next_step` (cmux-tui
/// `carrier/github_login_sync.rs`); this only keeps the latest answer for Settings > Cloud >
/// Use my GitHub login. Only the flagged op (`CMUX_GITHUB_LOGIN_SYNC=1`) answers with a state,
/// so without the flag nothing is recorded and Settings shows nothing new.
@MainActor @Observable
public final class GitHubLoginStates {
    public struct Entry: Equatable, Sendable {
        /// The reconciler's state (`synced`, `shared_machine`, ...).
        public let state: String
        /// The state as Settings shows it.
        public let label: String
        /// The one next step, when there is one.
        public let nextStep: String?

        public init(state: String, label: String, nextStep: String?) {
            self.state = state
            self.label = label
            self.nextStep = nextStep
        }

        /// The entry a `sync-github-login` answer line carries, or nil (an older cmux, or the unflagged op).
        public init?(answer: [String: Any]) {
            guard let state = answer["state"] as? String, !state.isEmpty else { return nil }
            self.init(state: state, label: answer["label"] as? String ?? state,
                      nextStep: (answer["next_step"] as? String).flatMap { $0.isEmpty ? nil : $0 })
        }
    }

    public private(set) var byMachine: [String: Entry] = [:]

    /// Nonisolated so a ``CloudDaemon`` (each copy shares it) makes one wherever it is built.
    public nonisolated init() {}

    public func record(_ id: String, _ entry: Entry) {
        if byMachine[id] != entry { byMachine[id] = entry }
    }

    /// The machine row with its `github_login` member (`state`, `label`, `next_step`), which Settings > Cloud >
    /// Use my GitHub login lists; a machine with no answer yet keeps its row as is.
    public func row(_ row: JSONValue, id: String) -> JSONValue {
        guard let entry = byMachine[id], case .object(var members) = row else { return row }
        members["github_login"] = .object(["state": .string(entry.state), "label": .string(entry.label),
                                           "next_step": entry.nextStep.map(JSONValue.string) ?? .null])
        return .object(members)
    }
}
