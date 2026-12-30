// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CmuxNextCompat
public import CmuxNextDaemon
package import CmuxNextSettings
public import Foundation
public import Observation
import CmuxNextWakeups
import os

private let computerUseLogger = Logger(subsystem: "com.cmuxterm.app.next", category: "cmux-remote")

/// What the app knows of cmux Remote's Computer Use worker, from the host status it last read
/// (Computer Use Setup follows it).
@MainActor @Observable
public final class CmuxRemoteComputerUseState {
    /// This build embeds cmux Remote (``CmuxRemoteService/start``).
    public internal(set) var embedded = false
    /// The host's pid while one answers.
    public internal(set) var hostPID: pid_t?
    /// The Computer Use worker reported it could not start (`workers["computer-use"].state` "unavailable").
    public internal(set) var computerUseFailed = false
    /// Why, when it says.
    public internal(set) var failure: String?
    /// The worker's state as cmux Remote reports it (`off`, `starting`, `ready`, `unavailable`), and its pid.
    public internal(set) var workerState: String?
    public internal(set) var workerPID: pid_t?
    /// The saved approvals (`computer-use-approvals list`): app id to "always" or "never", sorted by id.
    public internal(set) var approvals: [(appID: String, decision: String)] = []
    /// The worker's agent sessions that acted, newest action first (`computer-use-activity`, the
    /// daemon's event, or `workers["computer-use"].activity` of a status read).
    public internal(set) var sessions: [CmuxRemoteComputerUseSession] = []
    /// An agent acted through Computer Use within the last 2 s (the menu bar badge).
    public internal(set) var acting = false
    /// The end of ``acting``: one deadline, replaced by the next activity.
    let actingClear: DemandTimer
    /// Now (wall clock, as the worker stamps its actions; a test passes its own).
    @ObservationIgnored var now: @Sendable () -> Date = { Date() }
    /// Cached display names for approved bundle IDs so settings renders avoid repeated
    /// synchronous LaunchServices and FileManager lookups on the main actor.
    @ObservationIgnored private var appNameCache: [String: String] = [:]
    @ObservationIgnored var appNameResolver: @Sendable (String) -> String? = CmuxRemoteComputerUseState.liveAppName

    nonisolated init(clock: any Clock<Duration> = ContinuousClock()) {
        actingClear = DemandTimer(owner: "computer-use.acting", clock: clock)
    }

    /// Takes the host's own status object (`remote-host-status`'s `host`, or a host call's answer):
    /// Rust reads the worker's fields (service.hostStatus).
    func take(host: [String: Any]?) {
        let status = RdUI.call("service.hostStatus", ["host": host ?? NSNull()]) as? [String: Any] ?? [:]
        let pid = (status["hostPid"] as? Int).map { pid_t($0) }
        if hostPID != pid { hostPID = pid }
        let failed = status["failed"] as? Bool ?? false
        if computerUseFailed != failed { computerUseFailed = failed }
        let reason = status["failure"] as? String
        if failure != reason { failure = reason }
        let state = status["workerState"] as? String
        if workerState != state { workerState = state }
        let workerPID = (status["workerPid"] as? Int).map { pid_t($0) }
        if self.workerPID != workerPID { self.workerPID = workerPID }
        // No host: no session acts. An answer without the worker's fields (a config reply) changes nothing.
        if status["takeActivity"] as? Bool ?? true {
            take(activity: CmuxRemoteComputerUseSession.sessions(from: status["activity"] as? [Any]))
        }
    }

    /// Takes a `list` answer: `{"saved":{"always":[...],"never":[...]}}`, sorted by id in Rust (service.approvals).
    func take(approvals answer: [String: Any]?) {
        let rows = RdUI.call("service.approvals", ["answer": answer ?? NSNull()]) as? [[String: Any]] ?? []
        let next = rows.compactMap { row in (row["appId"] as? String).map { (appID: $0, decision: row["decision"] as? String ?? "") } }
        if next.map(\.appID) != approvals.map(\.appID) || next.map(\.decision) != approvals.map(\.decision) { approvals = next }
    }
}

extension CmuxRemoteComputerUseState {
    /// Adds the embedded Remote worker and its approvals to the Settings card.
    package func addSettingsFields(to fields: inout [String: CmuxNextSettings.JSONValue]) {
        guard embedded else { return }
        fields["engine"] = .string("cmux Computer Use")
        let state = RdUI.call("service.workerLabel", ["state": workerState ?? NSNull()]) as? String ?? "stopped"
        let pid: CmuxNextSettings.JSONValue = workerPID.map { CmuxNextSettings.JSONValue.number(Double($0)) } ?? .null
        fields["worker"] = .object(["state": .string(state), "pid": pid])
        fields["approvals"] = .array(approvals.map { approval -> CmuxNextSettings.JSONValue in
            .object(["app_id": .string(approval.appID), "name": .string(appName(approval.appID)),
                     "decision": .string(approval.decision)])
        })
    }

    private nonisolated static let maxCachedAppNames = 128

    private nonisolated static func liveAppName(_ appID: String) -> String? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: appID) else { return nil }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    /// An app id's display name from Launch Services (cached once resolved), else the id.
    func appName(_ appID: String) -> String {
        if let cached = appNameCache[appID] { return cached }
        guard let resolved = appNameResolver(appID) else { return appID }
        if appNameCache.count >= Self.maxCachedAppNames { appNameCache.removeAll(keepingCapacity: true) }
        appNameCache[appID] = resolved
        return resolved
    }
}

/// Whether the policy goes to the daemon again: unless this same connection already took this
/// same policy. A new connection (a daemon that was not ready, restarted or reconnected) or a
/// refused send sends it again, since cmux Remote's worker waits for it before it starts. The
/// connection is held weakly and compared by identity: a freed connection never matches a new
/// one, even when the new one is allocated at the same address.
struct ComputerUsePolicyResend {
    private var policy: CmuxRemoteComputerUsePolicy?
    private weak var connection: AnyObject?

    func shouldSend(_ next: CmuxRemoteComputerUsePolicy, connection current: AnyObject) -> Bool {
        guard let policy, let connection else { return true }
        return policy != next || connection !== current
    }

    mutating func record(_ next: CmuxRemoteComputerUsePolicy, connection current: AnyObject, taken: Bool) {
        policy = taken ? next : nil
        connection = taken ? current : nil
    }
}

/// One re-evaluation of the policy for ``CmuxRemoteService/followComputerUse(_:)``: deliberately
/// not `Equatable`, so an unchanged policy still wakes the loop (a new daemon connection needs it).
struct ComputerUsePolicyWake: Sendable {
    let policy: CmuxRemoteComputerUsePolicy?
}

/// The policy the app sends cmux Remote's Computer Use worker: the person's `computerUse.*`
/// (`ComputerUseSettings.policyConfigJSON()`) and the agent cursor's animation switches.
public struct CmuxRemoteComputerUsePolicy: Equatable, Sendable {
    public var policy: Data
    /// `ui.animations.enabled`, `ui.animations.cursor` and `ui.animationSpeed` not "off".
    public var cursorAnimates: Bool
    /// `ui.animationSpeed`'s pace (2: twice as fast).
    public var cursorSpeed: Double

    public init(policy: Data, cursorAnimates: Bool, cursorSpeed: Double) {
        self.policy = policy
        self.cursorAnimates = cursorAnimates
        self.cursorSpeed = cursorSpeed
    }

    /// The person's settings: the policy, and the cursor animates while animations and the cursor's are on at a speed
    /// other than off, at that speed's pace.
    package init(settings snapshot: CmuxConfigSnapshot) {
        let speed = snapshot.animationSpeed
        let animates = snapshot.motionCategories.enabled && !snapshot.motionCategories.disabled.contains(.cursor) && speed != .off
        self.init(policy: snapshot.computerUse.policyConfigJSON(), cursorAnimates: animates, cursorSpeed: speed.timeScale > 0 ? 1 / speed.timeScale : 1)
    }

    /// The `computer-use-config` object: the PolicyConfig plus `cursorMotion` (the engine ignores
    /// keys it does not know; cmux Remote's worker reads it for the cursor).
    /// Decoded off the main actor.
    @concurrent nonisolated static func config(policy: Data, cursorAnimates: Bool, cursorSpeed: Double) async -> CmuxNextDaemon.JSONValue? {
        guard let object = try? JSONCoders.decode(CmuxNextDaemon.JSONValue.self, from: policy),
              case .object(var fields) = object else { return nil }
        fields["cursorMotion"] = .object(["enabled": .bool(cursorAnimates), "speed": .number(cursorSpeed)])
        return .object(fields)
    }
}

extension CmuxRemoteService {
    /// Sends the policy to cmux Remote (it starts, restarts or stops its Computer Use worker from it).
    /// Returns whether the daemon took it.
    @discardableResult
    public func applyComputerUse(_ policy: CmuxRemoteComputerUsePolicy) async -> Bool {
        guard let config = await CmuxRemoteComputerUsePolicy.config(policy: policy.policy, cursorAnimates: policy.cursorAnimates,
                                                                    cursorSpeed: policy.cursorSpeed) else { return false }
        do {
            // The daemon checks the policy and hands it to cmux Remote (the verified app's only).
            let answer = try await daemonRequest(ComputerUseConfigRequest(config: config))
            computerUse.take(host: await Self.object(answer))
            return true
        } catch {
            computerUseLogger.notice("cmux Remote Computer Use config refused: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// Follows the policy (read inside an observation) for the app's life, from the first settings load on.
    ///
    /// The worker waits for this policy before it starts, so the policy is sent again whenever the
    /// daemon connection changes (a daemon not ready at launch, a restart, a reconnect), not only
    /// when the settings change: the stream's element is not `Equatable` (every re-evaluation wakes
    /// this loop, `policy` reads the daemon's identity), and a send is skipped only when this same
    /// connection already took this same policy.
    public func followComputerUse(_ policy: @escaping @MainActor () -> CmuxRemoteComputerUsePolicy?) {
        // task-owner: lives with the app; follows the settings and the daemon.
        Task { [weak self] in
            // The settings load first (`follow` sets the switches then): no policy is sent before it.
            _ = await self?.waitAvailable()
            var resend = ComputerUsePolicyResend()
            for await wake in ObservationStream({ ComputerUsePolicyWake(policy: policy()) }) {
                guard let self, let next = wake.policy else { continue }
                let connection = await waitAvailable() ? currentConnectionObject : nil
                guard let connection, resend.shouldSend(next, connection: connection) else { continue }
                resend.record(next, connection: connection, taken: await applyComputerUse(next))
            }
        }
    }

    /// cmux Remote's fresh host status (`refresh`: a new probe of its grants), or nil.
    public func computerUseStatus() async -> [String: Any]? {
        guard started, let answer = try? await call("refresh") else { return nil }
        let host = await Self.object(answer)
        computerUse.take(host: host)
        if computerUse.workerState == "ready" { await refreshComputerUseApprovals() }
        return host
    }

    /// Restarts the Computer Use worker (a new process reads new grants; grants and sessions stay):
    /// cmux Remote's where the build embeds it, else the daemon's own (the Screen Sharing helper's
    /// `__computer-use-worker`), which the daemon answers for the same `restart` call.
    public func restartComputerUse() async {
        _ = try? await call("restart", .object(["worker": .string("computer-use")]))
        guard computerUse.embedded else { return }
        _ = await computerUseStatus()
    }

    /// Reads the saved approvals into ``computerUse`` (nothing when the worker does not run).
    public func refreshComputerUseApprovals() async {
        guard started, let answer = try? await daemonRequest(ComputerUseApprovalsRequest(action: "list")) else { return }
        computerUse.take(approvals: await Self.object(answer))
    }

    /// Forgets `appID`'s saved answer, or saves `decision` ("always" or "never") for it, then reads the list again.
    public func editComputerUseApproval(appID: String, decision: String?) async throws {
        _ = try await daemonRequest(ComputerUseApprovalsRequest(action: decision ?? "forget", appID: appID))
        await refreshComputerUseApprovals()
    }

    /// Ends every agent session of the Computer Use worker (`revoke_sessions`): their grants end.
    public func stopComputerUseSessions() async throws {
        _ = try await daemonRequest(ComputerUseApprovalsRequest(action: "revoke_sessions"))
    }

    /// The person's per-agent rows of the menu bar's Computer Use row, for cmux Remote's worker.
    public enum ComputerUseSessionAction: String, Sendable {
        /// Stop: the agent's Computer Use calls end and are refused with `stopped_by_person`.
        case stop
        /// Resume: a stopped agent may act again.
        case resume
        /// Show Cursor: ring the agent's cursor where it is.
        case spotlight
        /// Show Window: raise the window the agent works in (within its app; the caller activates the app).
        case raiseWindow = "raise_window"
    }

    /// Sends `action` for agent session `session` to cmux Remote's Computer Use worker through the
    /// daemon (`remote-host-call computer_use.session`); returns the worker's answer.
    @discardableResult
    public func computerUseSession(_ action: ComputerUseSessionAction, session: String, label: String? = nil) async throws -> [String: Any] {
        var params: [String: CmuxNextDaemon.JSONValue] = ["action": .string(action.rawValue), "session": .string(session)]
        if let label { params["label"] = .string(label) }
        let answer = await Self.object(try await call("computer_use.session", .object(params))) ?? [:]
        switch action {
        case .stop: computerUse.mark(session, stopped: true)
        case .resume: computerUse.mark(session, stopped: false)
        case .spotlight, .raiseWindow: break
        }
        return answer
    }

    /// Stops `session` as one of all: a refusal is logged, and the revocation that follows ends its calls.
    func stopComputerUseSession(_ session: String, label: String?) async {
        do { try await computerUseSession(.stop, session: session, label: label) } catch {
            computerUseLogger.error("cmux Remote Computer Use stop of one session failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// ``computerUseSession(_:session:label:)`` for a menu row, which returns at once: a refusal is
    /// logged, not thrown.
    public func sendComputerUseSession(_ action: ComputerUseSessionAction, session: String) {
        // task-owner: one request to cmux Remote's worker through the daemon; the menu has closed.
        Task { [weak self] in
            do { try await self?.computerUseSession(action, session: session) } catch {
                computerUseLogger.notice("cmux Remote Computer Use \(action.rawValue, privacy: .public) refused: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// The person moved, resized, hid or showed `session`'s live preview card: the daemon keeps it
    /// (`remote-host-call computer_use.preview`, computer_use_preview_place.rs) and sends the card
    /// back with its place. Returns at once; a refusal is logged.
    public func sendComputerUsePreview(session: String, update: [String: CmuxNextDaemon.JSONValue]) {
        var params = update
        params["session"] = .string(session)
        // task-owner: one request to the local daemon; a newer move sends its own.
        Task { [weak self] in
            do { _ = try await self?.call("computer_use.preview", .object(params), timeout: .seconds(5)) } catch {
                computerUseLogger.notice("computer_use.preview refused: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Asks for a grant in the signed host that macOS lists in System Settings.
    public func requestGrant(_ permission: String) async {
        guard computerUse.embedded else {
            await MacScreenHelper.requestBundledGrant(permission)
            return
        }
        _ = try? await call("request", .object(["permission": .string(permission)]))
    }

    /// A daemon answer as Foundation objects, converted off the main actor.
    @concurrent nonisolated static func object(_ value: CmuxNextDaemon.JSONValue) async -> sending [String: Any]? {
        guard let data = try? JSONCoders.encode(value) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
