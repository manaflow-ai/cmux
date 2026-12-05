public import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextPages
import CmuxNextSettings
import CmuxNextWakeups
public import Foundation
import os

nonisolated private let googleLoginLogger = Logger(subsystem: "com.cmuxterm.app.next", category: "settings.models.googleLogin")

extension SettingsModels {
    func googleLoginState(_ agent: String) -> ClaudeLoginState {
        let state = cloudClaudeStateAccount == cloudClaudeAccount?() ? cloudGoogleLogins[agent] : nil
        if let state, ["preparing", "approving", "code", "cancelling"].contains(state.phase) {
            return state
        }
        switch cloudClaudeLogin?(state?.machine, state?.environment, nil) ?? .connectable {
        case .sharedMachine: return .init(phase: "disabled", error: "shared_machine")
        case .connectable:
            guard let state, state.machine == nil || state.phase == "failed" || state.phase == "disabled" else { return .init() }
            return state
        case .ready(let machine):
            guard let state, !state.waitsForGuestUpdate,
                  state.machine == machine.id || (state.machine == nil && state.phase == "failed") else {
                return .init(machine: machine.id, machineName: machine.name, environment: machine.environment)
            }
            return state
        }
    }

    func checkGoogleLogin(agent: String, machine preferred: String?, environment: String? = nil, name: String? = nil) async {
        guard cloudGoogleLoginTasks[agent] == nil, cloudGoogleLoginAttempts[agent] == nil else { return }
        let account = cloudClaudeAccount?()
        guard case .ready(let machine) = cloudClaudeLogin?(preferred, environment, name) else { return }
        do {
            let data = try await machine.request("status", ["agent": agent])
            guard cloudClaudeAccount?() == account, cloudGoogleLoginTasks[agent] == nil, cloudGoogleLoginAttempts[agent] == nil else { return }
            let reply = try JSONValue.parse(data)
            if let reason = reply["refused"]?["reason"]?.stringValue {
                setGoogleLogin(agent, machine, reason == "shared_machine" ? "disabled" : "idle", error: reason == "shared_machine" ? reason : nil)
                return
            }
            let signedIn = reply["signedIn"]?.boolValue == true
            let apiKey = reply["apiKey"]?.boolValue == true
            setGoogleLogin(agent, machine, signedIn ? "connected" : "idle", apiKey: apiKey, signedIn: signedIn)
            if signedIn { onCloudClaudeSignIn?(machine.id) }
        } catch is CancellationError {
            return
        } catch {
            googleLoginLogger.debug("google login status check failed for \(agent, privacy: .public): \(Self.daemonRefusal(error) ?? String(describing: type(of: error)), privacy: .public)")
        }
    }

    func beginGoogleLogin(agent: String, machine requestedMachine: String?, environment: String? = nil, name: String? = nil) throws {
        guard cloudGoogleLoginTasks[agent] == nil, cloudGoogleLoginAttempts[agent] == nil,
              !cloudGoogleLoginCancellations.contains(agent) else { return }
        let account = cloudClaudeAccount?()
        guard cloudClaudeAccount == nil || account != nil else { return }
        let prepare = prepareCloudClaudeLogin
        let initial: CloudClaudeMachine?
        if prepare == nil, case .ready(let m) = cloudClaudeLogin?(requestedMachine, environment, name) { initial = m } else { initial = nil }
        setGoogleLogin(agent, initial, prepare == nil ? "approving" : "preparing",
                       requestedMachine: requestedMachine, requestedEnvironment: environment, requestedName: name)
        cloudGoogleLoginTasks[agent] = Task { [weak self] in
            guard let self else { return }
            defer { cloudGoogleLoginTasks[agent] = nil }
            var machine = initial
            do {
                if let prepare {
                    guard cloudClaudeAccount?() == account else { throw CancellationError() }
                    machine = try await prepare(requestedMachine, environment, name)
                    guard cloudClaudeAccount?() == account else { throw CancellationError() }
                    guard let machine else { return setGoogleLogin(agent, nil, "idle") }
                    setGoogleLogin(agent, machine, "approving")
                }
                guard let machine else { throw SettingsCloudClaudeLogin.startFailure }
                let data = try await machine.request("start", ["agent": agent])
                guard cloudClaudeAccount?() == account else { throw CancellationError() }
                let started = try JSONValue.parse(data)
                if let reason = started["refused"]?["reason"]?.stringValue {
                    throw PageError(code: "cmux.models.\(reason)", message: reason)
                }
                guard let id = started["loginId"]?.stringValue else {
                    throw PageError.unavailable("Google sign-in could not start")
                }
                cloudGoogleLoginAttempts[agent] = .init(id: id, machine: machine, recoverySession: nil)
                if cloudGoogleLogins[agent]?.phase == "cancelling" {
                    return await settleGoogleCancellation(agent)
                }
                let browserOwner = "\(agent):\(id)"
                if let automatic = started["autoUrl"]?.stringValue.flatMap(URL.init(string:)),
                   let port = AgentPaneSignInPage.callbackPort(automatic),
                   started["callbackPort"]?.intValue == Int(port) {
                    let current: CloudClaudeMachine.CallbackScope = { [weak self] in
                        self?.cloudGoogleLoginAttempts[agent]?.id == id && self?.cloudGoogleLogins[agent]?.phase == "approving"
                    }
                    let opened = await machine.openCallback(automatic, browserOwner, current)
                    guard cloudClaudeAccount?() == account else { throw CancellationError() }
                    guard cloudGoogleLoginAttempts[agent]?.id == id, cloudGoogleLogins[agent]?.phase == "approving" else { return }
                    if opened { return try await finishGoogleAttempt(agent: agent, code: nil) }
                }
                guard let manual = started["url"]?.stringValue.flatMap(URL.init(string:)),
                      AgentPaneSignInPage().allowed(manual) else {
                    throw PageError.unavailable("Google sign-in link is unavailable")
                }
                try await openSignIn(manual, owner: browserOwner)
                guard cloudClaudeAccount?() == account else { throw CancellationError() }
                guard cloudGoogleLoginAttempts[agent]?.id == id, cloudGoogleLogins[agent]?.phase == "approving" else { return }
                setGoogleLogin(agent, machine, "code")
                let remaining = started["expiresAtMs"]?.intValue.map { Double($0) / 1000 - Date.now.timeIntervalSince1970 }
                let timer = DemandTimer(owner: "settings.models.googleLogin")
                cloudGoogleLoginTimers[agent] = timer
                timer.schedule(after: .seconds(max(0, min(900, remaining ?? 900)))) { @MainActor [weak self] in
                    guard let self, cloudGoogleLoginAttempts[agent]?.id == id, cloudClaudeAccount?() == account else { return }
                    dismissSignInPage?(browserOwner)
                    cloudGoogleLoginAttempts[agent] = nil
                    cloudGoogleLoginTimers[agent] = nil
                    setGoogleLogin(agent, machine, "failed", error: "expired")
                }
            } catch {
                guard cloudClaudeAccount?() == account, let state = cloudGoogleLogins[agent], state.phase != "idle" else { return }
                let cancelling = state.phase == "cancelling" || error is CancellationError
                await settleGoogleCancellation(agent)
                if !cancelling, cloudClaudeAccount?() == account {
                    let code = Self.daemonRefusal(error) ?? "failed"
                    setGoogleLogin(agent, machine, "failed", error: code)
                }
            }
        }
    }

    func finishGoogleLogin(agent: String, code: String, machine: String?) {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cloudGoogleLoginTasks[agent] == nil, let attempt = cloudGoogleLoginAttempts[agent],
              machine == nil || attempt.machine?.id == machine,
              googleLoginState(agent).phase == "code", Self.isOneWord(code), code.utf8.count <= 4096 else { return }
        let account = cloudClaudeAccount?()
        guard cloudClaudeStateAccount == account else { return }
        cloudGoogleLoginTimers.removeValue(forKey: agent)?.cancel()
        setGoogleLogin(agent, attempt.machine, "approving")
        cloudGoogleLoginTasks[agent] = Task { [weak self] in
            guard let self else { return }
            defer { cloudGoogleLoginTasks[agent] = nil }
            do {
                try await finishGoogleAttempt(agent: agent, code: code)
            } catch {
                guard cloudClaudeAccount?() == account else { return }
                let cancelling = cloudGoogleLogins[agent]?.phase == "cancelling"
                await settleGoogleCancellation(agent)
                if !cancelling, !(error is CancellationError), cloudClaudeAccount?() == account {
                    setGoogleLogin(agent, attempt.machine, "failed", error: Self.daemonRefusal(error) ?? "failed")
                }
            }
        }
    }

    func cancelGoogleLogin(agent: String, machine: String?) async {
        guard let state = cloudGoogleLogins[agent], ["preparing", "approving", "code"].contains(state.phase),
              machine == nil || state.machine == machine else { return }
        cloudGoogleLogins[agent]?.phase = "cancelling"
        if state.phase == "preparing" { cloudGoogleLoginTasks[agent]?.cancel() }
        if cloudGoogleLoginAttempts[agent] != nil { await settleGoogleCancellation(agent) }
    }

    func signOutGoogleLogin(agent: String, machine requested: String?) async throws {
        guard cloudGoogleLoginTasks[agent] == nil, cloudGoogleLoginAttempts[agent] == nil else { return }
        let id = requested ?? cloudGoogleLogins[agent]?.machine
        guard let id, case .ready(let machine) = cloudClaudeLogin?(id, nil, nil) else {
            throw PageError.invalidParams("Cloud Google sign-out needs a machine")
        }
        let account = cloudClaudeAccount?()
        _ = try await machine.request("logout", ["agent": agent])
        guard cloudClaudeAccount?() == account else { return }
        setGoogleLogin(agent, machine, "idle", signedIn: false)
        onConnections?()
    }

    private func finishGoogleAttempt(agent: String, code: String?) async throws {
        guard let attempt = cloudGoogleLoginAttempts[agent], let machine = attempt.machine else { return }
        let account = cloudClaudeAccount?()
        var fields = ["loginId": attempt.id]
        if let code { fields["code"] = code }
        let data = try await machine.request("finish", fields)
        guard cloudClaudeAccount?() == account else { throw CancellationError() }
        guard cloudGoogleLoginAttempts[agent]?.id == attempt.id else { return }
        let reply = try JSONValue.parse(data)
        if let reason = reply["refused"]?["reason"]?.stringValue {
            throw PageError(code: "cmux.models.\(reason)", message: reason)
        }
        guard reply["signedIn"]?.boolValue == true else {
            throw PageError(code: "cmux.models.failed", message: "Google sign-in did not complete")
        }
        cloudGoogleLoginAttempts[agent] = nil
        dismissSignInPage?("\(agent):\(attempt.id)")
        cloudGoogleLoginTimers.removeValue(forKey: agent)?.cancel()
        setGoogleLogin(agent, machine, "connected", signedIn: true, completion: UUID().uuidString)
        onCloudClaudeSignIn?(machine.id)
        onConnections?()
    }

    private func settleGoogleCancellation(_ agent: String) async {
        cloudGoogleLoginTimers.removeValue(forKey: agent)?.cancel()
        guard let attempt = cloudGoogleLoginAttempts.removeValue(forKey: agent) else {
            if cloudGoogleLogins[agent]?.phase == "cancelling" { setGoogleLogin(agent, nil, "idle") }
            return
        }
        dismissSignInPage?("\(agent):\(attempt.id)")
        cloudGoogleLoginCancellations.insert(agent)
        defer { cloudGoogleLoginCancellations.remove(agent) }
        if let machine = attempt.machine {
            _ = try? await machine.request("cancel", ["loginId": attempt.id])
        }
        if cloudGoogleLogins[agent]?.phase == "cancelling" {
            setGoogleLogin(agent, attempt.machine, "idle")
        }
    }

    private func setGoogleLogin(_ agent: String, _ machine: CloudClaudeMachine?, _ phase: String, error: String? = nil,
                                apiKey: Bool? = nil, signedIn: Bool? = nil, completion: String? = nil,
                                requestedMachine: String? = nil, requestedEnvironment: String? = nil, requestedName: String? = nil) {
        cloudClaudeStateAccount = cloudClaudeAccount?()
        let previous = cloudGoogleLogins[agent]
        cloudGoogleLogins[agent] = ClaudeLoginState(
            phase: phase,
            error: error,
            apiKey: apiKey ?? previous?.apiKey ?? false,
            signedIn: signedIn ?? previous?.signedIn,
            machine: machine?.id ?? requestedMachine ?? previous?.machine,
            machineName: machine?.name ?? requestedName ?? previous?.machineName,
            environment: machine?.environment ?? requestedEnvironment ?? previous?.environment,
            recoverySession: nil,
            completion: completion ?? previous?.completion
        )
    }
}
