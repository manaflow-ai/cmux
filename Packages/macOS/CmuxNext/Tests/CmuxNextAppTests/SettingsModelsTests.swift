@testable import CmuxNextAccounts
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextCloud
import CmuxNextPages
import CmuxNextSettings
import Foundation
import Observation
import os
import Testing

/// Settings > Models (cmux-tui/docs/model-connections.md): the page's state composed from acpmux's
/// `_acpmux/connections`, each run's daemon call, a pasted API key reaching acpmux only as a Keychain
/// reference, Claude Code login on the intended machine, and ChatGPT device approval.
@MainActor struct SettingsModelsTests {
    struct Call: Sendable, Equatable {
        let method: String
        let params: [String: String]
    }

    /// The daemon's scripted answers and every call it got.
    final class Daemon: Sendable {
        let calls = OSAllocatedUnfairLock<[Call]>(initialState: [])
        /// `chatgpt.wait` answers in order; the last repeats.
        let waits = OSAllocatedUnfairLock<[String]>(initialState: [])
        let claudeSignedIn = OSAllocatedUnfairLock(initialState: false)
        let claudeFinishFails = OSAllocatedUnfairLock(initialState: false)
        let committedClaudeToken = OSAllocatedUnfairLock(initialState: false)
        let modelReplies = OSAllocatedUnfairLock<[String: Result<Data, AcpmuxRPCError>]>(initialState: [:])
        let keyCheckFailure = OSAllocatedUnfairLock<String?>(initialState: nil)
        let refuseKeyAdd = OSAllocatedUnfairLock(initialState: false)
        /// `key.check`'s answer (nil: a daemon without the method, which answers `{}`).
        let keyCheck = OSAllocatedUnfairLock<String?>(initialState: nil)
        let beginURL = OSAllocatedUnfairLock(initialState: "https://auth.openai.com/oauth/authorize?client_id=app_EMoamEEZ73f0CkXaXp7hrann")
        let nativeProvider = OSAllocatedUnfairLock<String?>(initialState: nil)
        let signedInPlan = OSAllocatedUnfairLock(initialState: false)
        let savedPlanEnabled = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        /// `chatgpt.wait` fails: acpmux's error name, or "" for a daemon that does not answer.
        let waitFailure = OSAllocatedUnfairLock<String?>(initialState: nil)
        /// Whether acpmux has the one-click `claude_token.*` run; false answers method not found, as an older daemon.
        let claudeOneClick = OSAllocatedUnfairLock(initialState: false)
        let claudeURL = OSAllocatedUnfairLock<String?>(initialState: "https://claude.ai/oauth/authorize?abc123")
        /// `claude_token.wait` answers in order; the last repeats.
        let claudeWaits = OSAllocatedUnfairLock<[String]>(initialState: [])
    }

    struct NoAnswer: Error {}

    /// The Keychain stand-in: what was stored and removed, by reference.
    final class Keys: ModelKeyStoring {
        let stored = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
        let deleted = OSAllocatedUnfairLock<[String]>(initialState: [])
        func store(_ key: String, provider: String) async throws -> String {
            let reference = "keychain:cmux-model-key/\(provider)-test"
            stored.withLock { $0[reference] = key }
            return reference
        }
        func delete(_ reference: String) async { deleted.withLock { $0.append(reference) } }
    }

    @MainActor final class Opened { var urls: [URL] = [] }
    @MainActor final class Typed { var lines: [String] = [] }

    /// `models.spreadUsage` as the settings writer holds it.
    @MainActor final class Setting {
        var on = false
        var written: [Bool] = []
    }

    nonisolated static func connections(plan: Bool, spread: Bool = true, savedPlanEnabled: Bool? = nil) -> Data {
        let chatgpt = plan || savedPlanEnabled != nil ? """
          ,{"id":"chatgpt-1","kind":"chatgpt-plan","provider":"openai","families":["codex"],"label":"ChatGPT","email":"a@b.c",
            "plan":"pro","signed_in":\(plan),"enabled":\(savedPlanEnabled ?? true),"default_for":[],"serves_cloud":true,
            "credential_instance":"fixture-plan"}
        """ : ""
        return Data("""
        {"connections":[
          {"id":"codex-login","kind":"codex-login","provider":"openai","families":["codex"],"label":"ChatGPT","email":null,
           "plan":"plus","signed_in":true,"enabled":true,"default_for":["codex"],"serves_cloud":false},
          {"id":"claude-login","kind":"claude-login","provider":"anthropic","families":["claude"],"label":"Claude","email":"c@d.e",
           "plan":null,"signed_in":false,"enabled":false,"default_for":["claude"],"serves_cloud":false},
          {"id":"weird","kind":"not-a-kind","families":[]}\(chatgpt)
        ],"spread":\(spread),"order_explicit":false}
        """.utf8)
    }

    nonisolated static let claudeToken = Data("""
    {"connections":[{"id":"claude-token-1","kind":"claude-token","families":["claude"],"label":"Claude Code",
      "signed_in":true,"enabled":true,"default_for":["claude"],"serves_cloud":true}],"spread":true}
    """.utf8)

    private func make(daemon: Daemon, keys: Keys = Keys(), opened: Opened = Opened(),
                      waitForReady: @escaping @MainActor () async -> Void = {},
                      waitForDevice: @escaping @Sendable () async -> Data = { Data(#"{"status":"cancelled"}"#.utf8) },
                      spread: (read: @MainActor () -> Bool, write: @MainActor (Bool) async throws -> Void)? = nil,
                      approval: SettingsModels.CloudClaudeApproval = .init(),
                      harnesses: SettingsHarnesses? = nil) -> SettingsModels {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-models-\(UUID().uuidString)")
        let environment = AcpmuxEnvironment(executable: directory.appending(path: "acpmux"), home: directory,
                                            socketPath: directory.appending(path: "a.sock").path, daemonArguments: [], childEnvironment: [:])
        let deviceExpiry = Int(Date.now.timeIntervalSince1970) + 900
        return SettingsModels(
            environment: { await waitForReady(); return environment },
            call: { _, method, params in
                let flat = params.compactMapValues { value -> String? in
                    if let text = value as? String { return text }
                    if let flag = value as? Bool { return flag ? "true" : "false" }
                    if let list = value as? [String] { return list.joined(separator: ",") }
                    return nil
                }
                daemon.calls.withLock { $0.append(Call(method: method.rawValue, params: flat)) }
                if let reply = daemon.modelReplies.withLock({ $0[method.rawValue] }) { return try reply.get() }
                switch method {
                case .connections where daemon.committedClaudeToken.withLock({ $0 }):
                    return Self.claudeToken
                case .connections where daemon.nativeProvider.withLock({ $0 != nil }):
                    let provider = daemon.nativeProvider.withLock { $0 ?? "cursor" }
                    return Data(#"{"connections":[{"id":"\#(provider)-native-login","kind":"native-login","provider":"\#(provider)","signed_in":true,"enabled":true,"serves_cloud":false}]}"#.utf8)
                case .connections, .connectionsSpreadSet, .connectionsOrderSet:
                    return Self.connections(plan: daemon.signedInPlan.withLock { $0 }, spread: flat["on"].map { $0 == "true" } ?? true,
                                            savedPlanEnabled: daemon.savedPlanEnabled.withLock { $0 })
                case .accountSet where flat["id"] == "chatgpt-1" && flat["enabled"] == "true":
                    daemon.savedPlanEnabled.withLock { $0 = true }
                    return Data("{}".utf8)
                case .claudeLoginStatus:
                    let signedIn = daemon.claudeSignedIn.withLock { $0 }
                    return Data(#"{"signedIn":\#(signedIn),"apiKey":false}"#.utf8)
                case .claudeLoginStart:
                    if daemon.claudeSignedIn.withLock({ $0 }) { return Data(#"{"signedIn":true,"apiKey":false}"#.utf8) }
                    return Data(#"{"loginId":"native-login","callbackPort":1234,"autoUrl":"https://claude.ai/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A1234%2Fcallback"}"#.utf8)
                case .claudeLoginFinish:
                    if daemon.claudeFinishFails.withLock({ $0 }) {
                        throw AcpmuxRPCError(code: -32000, name: "expired", message: "expired")
                    }
                    return Data(#"{"signedIn":true}"#.utf8)
                case .connectionsRemove:
                    daemon.committedClaudeToken.withLock { $0 = false }
                    return Data(#"{"connections":[],"replaced_secret":"keychain:cmux-model-key/claude-token-test"}"#.utf8)
                case .routeTest:
                    if let failure = daemon.keyCheckFailure.withLock({ $0 }) {
                        return try JSONSerialization.data(withJSONObject: ["failure": failure])
                    }
                    return Data(#"{"models":["fixture-model"]}"#.utf8)
                case .claudeTokenAdd:
                    if daemon.refuseKeyAdd.withLock({ $0 }) { throw AcpmuxRPCError(code: -32602, name: "connections.bad_secret", message: "refused") }
                    return Self.claudeToken
                case .connectionsKeyCheck:
                    return Data((daemon.keyCheck.withLock { $0 } ?? "{}").utf8)
                case .connectionsKeyAdd:
                    if daemon.refuseKeyAdd.withLock({ $0 }) { throw AcpmuxRPCError(code: -32602, name: "connections.bad_secret", message: "refused") }
                    return Self.connections(plan: false)
                case .chatgptBegin:
                    return Data(#"{"attempt":"att-1","url":"\#(daemon.beginURL.withLock { $0 })"}"#.utf8)
                case .chatgptDeviceBegin:
                    return Data(#"{"attempt":"device-attempt","user_code":"MOCK-1234","verification_url":"https://auth.openai.com/codex/device","expires_at":\#(deviceExpiry),"interval":5}"#.utf8)
                case .chatgptDeviceWait:
                    let reply = await waitForDevice()
                    if (try? JSONValue.parse(reply))?["status"] == "done" {
                        daemon.signedInPlan.withLock { $0 = true }
                    }
                    return reply
                case .chatgptDeviceCancel:
                    return Data(#"{"status":"cancelled"}"#.utf8)
                case .claudeTokenBegin, .claudeTokenWait, .claudeTokenCode, .claudeTokenCancel:
                    guard daemon.claudeOneClick.withLock({ $0 }) else { throw AcpmuxRPCError(code: -32601, name: nil, message: "method not found") }
                    if method == .claudeTokenBegin {
                        let url = daemon.claudeURL.withLock { $0 }.map { "\"\($0)\"" } ?? "null"
                        return Data(#"{"attempt":"ct-1","url":\#(url)}"#.utf8)
                    }
                    guard method == .claudeTokenWait else { return Data("{}".utf8) }
                    let status = daemon.claudeWaits.withLock { waits in waits.count > 1 ? waits.removeFirst() : waits.first ?? "pending" }
                    // A long poll holds a pending answer for a while (acpmux: up to 25 s).
                    if status == "pending" { try await Task.sleep(for: .milliseconds(200)) }
                    return Data(#"{"status":"\#(status)","connection":null,"error":\#(status == "failed" ? "\"claude_token.exited\"" : "null")}"#.utf8)
                case .chatgptWait:
                    if let failure = daemon.waitFailure.withLock({ $0 }) {
                        if failure.isEmpty { throw NoAnswer() }
                        throw AcpmuxRPCError(code: -32602, name: failure, message: "refused")
                    }
                    let status = daemon.waits.withLock { waits in waits.count > 1 ? waits.removeFirst() : waits.first ?? "pending" }
                    if status == "done" { daemon.signedInPlan.withLock { $0 = true } }
                    return Data(#"{"status":"\#(status)","connection":null,"error":\#(status == "failed" ? "\"no_plan_scope\"" : "null")}"#.utf8)
                default:
                    return Data("{}".utf8)
                }
            },
            keys: keys,
            openURL: { opened.urls.append($0) },
            spreadSetting: spread?.read,
            writeSpreadSetting: spread?.write,
            cloudClaudeApproval: approval, harnesses: harnesses)
    }

    private var click: PageCallContext {
        PageCallContext(page: "cmux.settings", origin: "page", confirmed: false, opid: "op", userGesture: true, gestureEvent: 1)
    }

    @Test(arguments: [false, true])
    func macClaudeApprovalLeavesTheCloudRouteAndKeyIntact(fails: Bool) async throws {
        let daemon = Daemon()
        let keys = Keys()
        let opened = Opened()
        let models = make(daemon: daemon, keys: keys, opened: opened)
        daemon.committedClaudeToken.withLock { $0 = true }
        daemon.claudeFinishFails.withLock { $0 = fails }
        models.presentClaudeCallback = { url, owner, current in
            #expect(owner == "claude:native-login")
            #expect(current())
            opened.urls.append(url)
            return true
        }
        var dismissed: [String] = []
        models.presentSignInPage = { _, _ in Issue.record("Automatic approval used the ordinary browser"); return false }
        models.dismissSignInPage = { dismissed.append($0) }
        _ = await models.loadedState()
        _ = try await models.run(["action": "connectClaude"], context: click)
        await models.claudeLoginTasks[.mac]?.value

        let calls = daemon.calls.withLock { $0 }
        #expect(opened.urls.first?.host == "claude.ai")
        #expect(calls.contains(Call(method: "_acpmux/agent_login/finish", params: ["loginId": "native-login"])))
        #expect(!calls.contains(where: { $0.method == "_acpmux/connections/remove" }))
        #expect(daemon.committedClaudeToken.withLock { $0 })
        #expect(keys.deleted.withLock { $0 }.isEmpty)
        #expect(dismissed == ["claude:native-login"])
        #expect(models.state["claudeLogin"]?["phase"]?.stringValue == (fails ? "failed" : "connected"))
        #expect(!models.state.compactText.contains("native-login"))
        #expect(!models.state.compactText.contains("redirect_uri"))
    }

    @Test func anExistingClaudeSignInOpensNoBrowserAndCanSignOut() async throws {
        let daemon = Daemon()
        daemon.claudeSignedIn.withLock { $0 = true }
        daemon.committedClaudeToken.withLock { $0 = true }
        let opened = Opened()
        let models = make(daemon: daemon, opened: opened)
        _ = try await models.run(["action": "connectClaude"], context: click)
        await models.claudeLoginTasks[.mac]?.value
        #expect(opened.urls.isEmpty)
        #expect(models.state["claudeLogin"]?["phase"] == "connected")
        #expect(daemon.committedClaudeToken.withLock { $0 })
        _ = try await models.run(["action": "signOutClaude"], context: click)
        #expect(daemon.calls.withLock { $0 }.contains(Call(method: "_acpmux/agent_login/logout", params: ["agent": "claude"])))
        #expect(models.state["claudeLogin"]?["phase"] == "idle")
    }

    /// The Local | Cloud table is acpmux's: the page gets its rows as sent, and a reply without them (a change's
    /// reply) keeps the last ones instead of emptying the table.
    @Test func theLocalCloudTablePassesThroughAndSurvivesAReplyWithoutIt() {
        let models = make(daemon: Daemon())
        let row: JSONValue = ["family": "codex", "local": ["chatgpt"], "cloud": ["chatgpt"],
                              "toCloud": ["ok": false, "reason": "plan_stays"], "toLocal": ["ok": true]]
        #expect(models.state["moves"] == .array([]))
        models.apply(["connections": [["id": "chatgpt", "kind": "chatgpt-plan"]], "moves": [row]])
        #expect(models.state["moves"] == [row])
        models.apply(["connections": [["id": "chatgpt", "kind": "chatgpt-plan"]]])
        #expect(models.state["moves"] == [row])
    }

    @Test func disconnectRequiresAndForwardsTheCapturedConnectionInstance() async throws {
        let daemon = Daemon()
        let models = make(daemon: daemon)
        models.apply(["connections": [["id": "openai-key", "kind": "api-key", "credential_instance": "replacement"]]])
        await #expect(throws: PageError.self) {
            try await models.run(["action": "remove", "id": "openai-key", "instance": "original"], context: click)
        }
        #expect(daemon.calls.withLock { $0 }.isEmpty)

        _ = try await models.run(["action": "remove", "id": "openai-key", "instance": "replacement"], context: click)
        #expect(daemon.calls.withLock { $0 } == [
            Call(method: "_acpmux/connections/remove", params: ["id": "openai-key", "instance": "replacement"]),
        ])
    }

    @Test func cloudUseRequiresAndForwardsTheCapturedKeyRevision() async throws {
        let daemon = Daemon()
        let models = make(daemon: daemon)
        models.apply(["connections": [[
            "id": "openai-key", "kind": "api-key", "credential_instance": "same-instance", "key_revision": "replacement",
        ]]])
        let run: JSONValue = ["action": "setCloud", "id": "openai-key", "instance": "same-instance", "on": true]
        await #expect(throws: PageError.self) {
            try await models.run(run, context: click)
        }
        await #expect(throws: PageError.self) {
            try await models.run([
                "action": "setCloud", "id": "openai-key", "instance": "same-instance", "keyRevision": "original", "on": true,
            ], context: click)
        }
        #expect(daemon.calls.withLock { $0 }.isEmpty)

        _ = try await models.run([
            "action": "setCloud", "id": "openai-key", "instance": "same-instance", "keyRevision": "replacement", "on": true,
        ], context: click)
        #expect(daemon.calls.withLock { $0 }.first == Call(method: "_acpmux/account/set", params: [
            "id": "openai-key", "instance": "same-instance", "keyRevision": "replacement", "cloudUse": "true",
        ]))
    }

    @Test func cloudClaudeLoginStaysOnItsSelectedMachine() async throws {
        let daemon = Daemon()
        let opened = Opened()
        let models = make(daemon: daemon, opened: opened)
        var presented: [String] = []
        var dismissed: [String] = []
        models.dismissSignInPage = { dismissed.append($0) }
        let machine = SettingsModels.CloudClaudeMachine(id: "owner", request: { op, fields in
            daemon.calls.withLock { $0.append(Call(method: op, params: fields)) }
            switch op {
            case "status": return Data(#"{"signedIn":false}"#.utf8)
            case "start": return Data(#"{"loginId":"cloud-id","callbackPort":1234,"autoUrl":"https://claude.ai/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A1234%2Fcallback"}"#.utf8)
            default: return Data(#"{"signedIn":true}"#.utf8)
            }
        }, openCallback: { url, owner, current in
            #expect(current())
            opened.urls.append(url)
            presented.append(owner)
            return true
        })
        let other = SettingsModels.CloudClaudeMachine(id: "other", request: { _, _ in throw NoAnswer() },
                                                      openCallback: { _, _, _ in false })
        var ready = false
        models.cloudClaudeLogin = { preferred, _, _ in
            guard ready else { return .connectable }
            return .ready(preferred == machine.id ? machine : other)
        }
        models.prepareCloudClaudeLogin = { preferred, _, _ in
            #expect(preferred == "owner")
            ready = true
            return machine
        }
        #expect(models.state["cloudClaudeLogin"]?["phase"] == "idle")
        _ = try await models.run(["action": "connectClaude", "cloud": true, "machine": "owner"], context: click)
        #expect(models.state["cloudClaudeLogin"]?["phase"] == "preparing")
        await models.claudeLoginTasks[.cloud]?.value
        #expect(opened.urls.first?.host == "claude.ai")
        #expect(daemon.calls.withLock { $0 }.contains(Call(method: "finish", params: ["loginId": "cloud-id"])))
        #expect(models.state["cloudClaudeLogin"]?["phase"] == "connected")
        #expect(models.state["cloudClaudeLogin"]?["completion"]?.stringValue != nil)
        #expect(presented.count == 1)
        #expect(dismissed == presented)
        #expect(!models.state.compactText.contains("cloud-id"))
    }

    @Test(.timeLimit(.minutes(1)))
    func aSecondSettingsWindowShowsBusyAndLeavesTheFirstClaudeApprovalOpen() async throws {
        let daemon = Daemon()
        let approval = SettingsModels.CloudClaudeApproval()
        let firstBrowser = Opened(), secondBrowser = Opened()
        let first = make(daemon: daemon, opened: firstBrowser, approval: approval)
        let second = make(daemon: daemon, opened: secondBrowser, approval: approval)
        var pending: Set<String> = []
        var started: [String] = []
        var finished: [String] = []
        let (cancellations, reportCancellation) = AsyncStream<String>.makeStream()
        defer { reportCancellation.finish() }
        func machine(_ id: String) -> SettingsModels.CloudClaudeMachine {
            .init(id: id, request: { op, fields in
                switch op {
                case "start":
                    started.append(id)
                    pending.insert(id)
                    return Data(#"{"loginId":"\#(id)-approval","url":"https://claude.ai/oauth/manual"}"#.utf8)
                case "finish":
                    guard fields["loginId"] == "\(id)-approval", pending.remove(id) != nil,
                          let chat = fields["recoverySession"] else { throw NoAnswer() }
                    finished.append(chat)
                    return Data(#"{"signedIn":true}"#.utf8)
                case "cancel":
                    pending.remove(id)
                    reportCancellation.yield(fields["loginId"] ?? "")
                    reportCancellation.finish()
                    return Data("{}".utf8)
                default:
                    throw NoAnswer()
                }
            }, openCallback: { _, _, _ in false })
        }
        first.cloudClaudeLogin = { _, _, _ in .ready(machine("vm_a")) }
        second.cloudClaudeLogin = { _, _, _ in .ready(machine("vm_b")) }
        let secondSubscription = try await second.subscribe("cmux.settings.models.changed", filter: .object([:]), context: click) { _ in }
        func connect(_ id: String, _ chat: String) -> JSONValue {
            ["action": "connectClaude", "cloud": true, "machine": .string(id), "recoverySession": .string(chat)]
        }
        let connectFirst = connect("vm_a", "chat-a")
        let connectSecond = connect("vm_b", "chat-b")
        _ = try await first.run(connectFirst, context: click)
        #expect(second.state["cloudClaudeApprovalBusy"] == true)
        await first.claudeLoginTasks[.cloud]?.value
        _ = try await second.run(connectSecond, context: click)
        await second.claudeLoginTasks[.cloud]?.value
        #expect(started == ["vm_a"])
        #expect(first.state["cloudClaudeLogin"]?["phase"] == "code")
        #expect(second.state["cloudClaudeLogin"]?["error"] == "busy")
        #expect(second.state["cloudClaudeLogin"]?["recoverySession"] == "chat-b")
        #expect(firstBrowser.urls.count == 1)
        #expect(secondBrowser.urls.isEmpty)

        _ = try await first.run(["action": "finishClaudeLogin", "cloud": true, "code": "fixture", "recoverySession": "chat-a"], context: click)
        await first.claudeLoginTasks[.cloud]?.value
        #expect(first.state["cloudClaudeLogin"]?["phase"] == "connected")
        #expect(finished == ["chat-a"])
        #expect(second.state["cloudClaudeApprovalBusy"] == false)
        _ = try await second.run(connectSecond, context: click)
        await second.claudeLoginTasks[.cloud]?.value
        #expect(second.state["cloudClaudeLogin"]?["phase"] == "code")
        #expect(started == ["vm_a", "vm_b"])
        #expect(secondBrowser.urls.count == 1)
        secondSubscription.cancel()
        for await id in cancellations { #expect(id == "vm_b-approval") }
        #expect(pending.isEmpty)
        #expect(first.state["cloudClaudeApprovalBusy"] == false)
    }

    @Test func cloudClaudePreparationFailureKeepsItsRequestedEnvironment() async throws {
        let models = make(daemon: Daemon())
        models.prepareCloudClaudeLogin = { _, _, _ in throw SettingsCloudClaudeLogin.startFailure }
        _ = try await models.run(["action": "connectClaude", "cloud": true, "machine": "vm_b", "environment": "env_b"], context: click)
        #expect(models.state["cloudClaudeLogin"]?["environment"] == "env_b")
        await models.claudeLoginTasks[.cloud]?.value
        let login = models.state["cloudClaudeLogin"]
        #expect(login?["phase"] == "failed")
        #expect(login?["error"] == "machine_start_failed")
        #expect(login?["machine"] == "vm_b")
        #expect(login?["environment"] == "env_b")
    }

    @Test func cloudClaudeShowsUnsupportedForTheRequestedGuest() async throws {
        let models = make(daemon: Daemon())
        models.cloudClaudeLogin = { _, _, _ in .connectable }
        models.prepareCloudClaudeLogin = { _, _, _ in
            throw PageError(code: "cmux.models.unsupported", message: "unsupported")
        }
        _ = try await models.run(["action": "connectClaude", "cloud": true, "machine": "vm_b", "environment": "env_b"], context: click)
        await models.claudeLoginTasks[.cloud]?.value
        let login = models.state["cloudClaudeLogin"]
        #expect(login?["phase"] == "disabled")
        #expect(login?["error"] == "unsupported")
        #expect(login?["machine"] == "vm_b")
        #expect(login?["environment"] == "env_b")
    }

    @Test func cloudClaudeCanConnectOnceTheSameGuestSupportsLogin() async throws {
        let models = make(daemon: Daemon())
        var updated = false
        var operations: [String] = []
        let machine = SettingsModels.CloudClaudeMachine(id: "vm_b", environment: "env_b", request: { op, _ in
            operations.append(op)
            return Data((op == "status" ? #"{"signedIn":false}"# : #"{"signedIn":true}"#).utf8)
        }, openCallback: { _, _, _ in false })
        models.cloudClaudeLogin = { preferred, _, _ in
            updated && preferred == machine.id ? .ready(machine) : .connectable
        }
        models.prepareCloudClaudeLogin = { preferred, _, _ in
            guard updated, preferred == machine.id else {
                throw PageError(code: "cmux.models.unsupported", message: "unsupported")
            }
            return machine
        }
        let request: JSONValue = ["action": "connectClaude", "cloud": true, "machine": "vm_b", "environment": "env_b"]
        _ = try await models.run(request, context: click)
        await models.claudeLoginTasks[.cloud]?.value
        #expect(models.state["cloudClaudeLogin"]?["error"] == "unsupported")

        updated = true
        #expect(models.state["cloudClaudeLogin"]?["phase"] == "idle")
        #expect(models.state["cloudClaudeLogin"]?["machine"] == "vm_b")
        _ = try await models.run(request, context: click)
        await models.claudeLoginTasks[.cloud]?.value
        #expect(operations == ["start"])
        #expect(models.state["cloudClaudeLogin"]?["phase"] == "connected")
    }

    @Test(arguments: [false, true], ["update_claude", "cli_missing"])
    func cloudClaudeCanRetryAfterInstallingOrUpdatingTheCLI(connect: Bool, refusal: String) async throws {
        let models = make(daemon: Daemon())
        var updated = false
        var operations: [String] = []
        let machine = SettingsModels.CloudClaudeMachine(id: "vm_b", environment: "env_b", request: { op, _ in
            operations.append(op)
            return Data((updated ? #"{"signedIn":true}"# : #"{"refused":{"reason":"\#(refusal)"}}"#).utf8)
        }, openCallback: { _, _, _ in false })
        models.cloudClaudeLogin = { _, _, _ in .ready(machine) }
        await models.checkClaudeLogin(.cloud, machine: "vm_b", environment: "env_b")
        #expect(models.state["cloudClaudeLogin"]?["phase"] == "disabled")
        #expect(models.state["cloudClaudeLogin"]?["error"] == .string(refusal))
        updated = true
        if connect {
            _ = try await models.run(["action": "connectClaude", "cloud": true, "machine": "vm_b", "environment": "env_b"], context: click)
            await models.claudeLoginTasks[.cloud]?.value
        } else {
            await models.checkClaudeLogin(.cloud, machine: "vm_b", environment: "env_b")
        }
        #expect(operations == ["status", connect ? "start" : "status"])
        #expect(models.state["cloudClaudeLogin"]?["phase"] == "connected")
    }

    @Test(arguments: [false, true])
    func namedClaudeStatusRefreshesBeforeCheckingTheMachine(refreshSucceeds: Bool) async {
        let models = make(daemon: Daemon())
        var refreshed = false
        var probed: [String] = []
        func machine(_ id: String) -> SettingsModels.CloudClaudeMachine {
            .init(id: id, name: "Named VM", request: { _, _ in
                probed.append(id)
                return Data(#"{"signedIn":true}"#.utf8)
            }, openCallback: { _, _, _ in false })
        }
        models.claudeLogins[.cloud] = .init(phase: "disabled", error: "unsupported", machine: "vm_a", machineName: "Named VM")
        models.cloudClaudeLogin = { _, _, _ in .ready(machine(refreshed ? "vm_b" : "vm_a")) }
        models.refreshCloudClaudeMachines = { refreshed = refreshSucceeds; return refreshSucceeds }
        await models.checkClaudeLogin(.cloud, machine: nil, name: "Named VM")
        #expect(probed == (refreshSucceeds ? ["vm_b"] : []))
        if refreshSucceeds {
            #expect(models.state["cloudClaudeLogin"]?["machine"] == "vm_b")
            #expect(models.state["cloudClaudeLogin"]?["phase"] == "connected")
        } else {
            #expect(models.state["cloudClaudeLogin"]?["phase"] == "idle")
        }
    }

    @Test func cloudClaudeSignOutKeepsTheRowsMachineWhenItsLinkDrops() async throws {
        let models = make(daemon: Daemon())
        var requests: [String] = []
        let first = SettingsModels.CloudClaudeMachine(id: "vm_a", request: { op, _ in
            requests.append("vm_a:\(op)")
            return Data(#"{"signedIn":true}"#.utf8)
        }, openCallback: { _, _, _ in false })
        let other = SettingsModels.CloudClaudeMachine(id: "vm_b", request: { op, _ in
            requests.append("vm_b:\(op)")
            return Data(#"{"signedIn":true}"#.utf8)
        }, openCallback: { _, _, _ in false })
        var dropped = false
        models.cloudClaudeLogin = { id, _, _ in .ready(id == first.id && !dropped ? first : other) }
        await models.checkClaudeLogin(.cloud, machine: first.id)
        dropped = true
        await #expect(throws: PageError.self) {
            try await models.run(["action": "signOutClaude", "cloud": true, "machine": "vm_a"], context: click)
        }
        #expect(requests == ["vm_a:status"])
        dropped = false
        _ = try await models.run(["action": "signOutClaude", "cloud": true, "machine": "vm_a"], context: click)
        #expect(requests == ["vm_a:status", "vm_a:logout"])
    }

    @Test func cloudClaudeSignOutPropagatesTheRefusalAndKeepsTheConnection() async throws {
        let models = make(daemon: Daemon())
        var refusesLogout = true
        let machine = SettingsModels.CloudClaudeMachine(id: "vm_b", request: { op, _ in
            if op == "logout", refusesLogout { return Data(#"{"refused":{"reason":"failed"}}"#.utf8) }
            return Data(#"{"signedIn":true}"#.utf8)
        }, openCallback: { _, _, _ in false })
        models.cloudClaudeLogin = { _, _, _ in .ready(machine) }
        await models.checkClaudeLogin(.cloud, machine: machine.id)
        let request: JSONValue = ["action": "signOutClaude", "cloud": true, "machine": "vm_b"]
        await #expect(throws: PageError(code: "cmux.models.failed", message: "Claude sign-out was refused")) {
            try await models.run(request, context: click)
        }
        #expect(models.state["cloudClaudeLogin"]?["phase"] == "connected")
        #expect(models.state["cloudClaudeLogin"]?["signedIn"] == true)
        refusesLogout = false
        _ = try await models.run(request, context: click)
        #expect(models.state["cloudClaudeLogin"]?["phase"] == "idle")
    }

    @Test func cloudClaudeReauthenticationTargetsTheConnectedMachineAndKeepsOtherTokens() async throws {
        let daemon = Daemon()
        daemon.committedClaudeToken.withLock { $0 = true }
        let models = make(daemon: daemon)
        let machine = SettingsModels.CloudClaudeMachine(id: "vm_b", request: { op, fields in
            daemon.calls.withLock { $0.append(Call(method: op, params: fields)) }
            if op == "start" {
                return Data(#"{"loginId":"reauth","callbackPort":1234,"autoUrl":"https://claude.ai/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A1234%2Fcallback"}"#.utf8)
            }
            return Data(#"{"signedIn":true}"#.utf8)
        }, openCallback: { _, _, _ in true })
        models.cloudClaudeLogin = { _, _, _ in .ready(machine) }
        models.prepareCloudClaudeLogin = { preferred, _, _ in preferred == machine.id ? machine : nil }
        await models.checkClaudeLogin(.cloud, machine: machine.id)
        _ = try await models.run(["action": "connectClaude", "cloud": true, "replace": "claude-cloud-login"], context: click)
        await models.claudeLoginTasks[.cloud]?.value
        #expect(daemon.calls.withLock { $0 }.contains(Call(method: "start", params: ["agent": "claude", "reauthenticate": "true"])))
        #expect(daemon.calls.withLock { $0 }.contains(Call(method: "finish", params: ["loginId": "reauth"])))
        #expect(models.state["cloudClaudeLogin"]?["completion"]?.stringValue != nil)
        #expect(daemon.committedClaudeToken.withLock { $0 })
    }

    @Test func cancellingCloudClaudeReauthenticationKeepsTheConnectedMachine() async throws {
        let models = make(daemon: Daemon())
        var operations: [String] = []
        let machine = SettingsModels.CloudClaudeMachine(id: "vm_b", name: "Named VM", environment: "env_b", request: { op, fields in
            operations.append(op)
            if op == "start" {
                #expect(fields["reauthenticate"] == "true")
                return Data(#"{"loginId":"reauth","url":"https://claude.ai/oauth/manual"}"#.utf8)
            }
            if op == "cancel" { #expect(fields["loginId"] == "reauth") }
            return Data(#"{"signedIn":true}"#.utf8)
        }, openCallback: { _, _, _ in false })
        models.cloudClaudeLogin = { preferred, _, _ in preferred == machine.id ? .ready(machine) : .connectable }
        models.prepareCloudClaudeLogin = { preferred, _, _ in preferred == machine.id ? machine : nil }
        await models.checkClaudeLogin(.cloud, machine: machine.id)
        _ = try await models.run(["action": "connectClaude", "cloud": true, "machine": "vm_b", "replace": "claude-cloud-login"], context: click)
        await models.claudeLoginTasks[.cloud]?.value
        #expect(models.state["cloudClaudeLogin"]?["phase"] == "code")

        _ = try await models.run(["action": "cancelClaudeLogin", "cloud": true, "machine": "vm_b"], context: click)
        let login = models.state["cloudClaudeLogin"]
        #expect(login?["phase"] == "connected")
        #expect(login?["signedIn"] == true)
        #expect(login?["machine"] == "vm_b")
        #expect(login?["machineName"] == "Named VM")
        #expect(login?["environment"] == "env_b")
        #expect(login?["completion"] == .null)
        #expect(operations == ["status", "start", "cancel"])
    }

    @Test(arguments: ["bad_code", "unknown_login"])
    func failedCloudClaudeReauthenticationCanRefreshTheExistingSignIn(refusal: String) async throws {
        let models = make(daemon: Daemon())
        var signedIn = true
        var operations: [String] = []
        let machine = SettingsModels.CloudClaudeMachine(id: "vm_b", name: "Cloud VM", environment: "env_b", request: { op, _ in
            operations.append(op)
            switch op {
            case "start":
                return Data(#"{"loginId":"reauth","url":"https://claude.ai/oauth/manual"}"#.utf8)
            case "finish":
                return Data(#"{"refused":{"reason":"\#(refusal)"}}"#.utf8)
            default:
                return Data(#"{"signedIn":\#(signedIn)}"#.utf8)
            }
        }, openCallback: { _, _, _ in false })
        models.cloudClaudeLogin = { preferred, _, _ in preferred == machine.id ? .ready(machine) : .connectable }
        models.prepareCloudClaudeLogin = { preferred, _, _ in preferred == machine.id ? machine : nil }
        await models.checkClaudeLogin(.cloud, machine: machine.id)
        _ = try await models.run(["action": "connectClaude", "cloud": true, "machine": "vm_b", "replace": "claude-cloud-login"], context: click)
        await models.claudeLoginTasks[.cloud]?.value
        _ = try await models.run(["action": "finishClaudeLogin", "cloud": true, "machine": "vm_b", "code": "fixture"], context: click)
        await models.claudeLoginTasks[.cloud]?.value

        let failed = models.state["cloudClaudeLogin"]
        #expect(failed?["phase"] == "failed")
        #expect(failed?["error"] == .string(refusal == "unknown_login" ? "expired" : refusal))
        #expect(failed?["signedIn"] == true)
        #expect(failed?["machine"] == "vm_b")
        await models.checkClaudeLogin(.cloud, machine: machine.id)
        #expect(models.state["cloudClaudeLogin"] == failed)

        signedIn = false
        await models.checkClaudeLogin(.cloud, machine: machine.id)
        #expect(models.state["cloudClaudeLogin"]?["signedIn"] == false)
        #expect(operations == ["status", "start", "finish", "cancel", "status", "status"])
    }

    @Test(arguments: [true, false])
    func unavailableAutomaticCloudCallbackUsesTheManualCodeOnTheSameMachine(signedIn: Bool) async throws {
        let daemon = Daemon()
        daemon.committedClaudeToken.withLock { $0 = true }
        let opened = Opened()
        let models = make(daemon: daemon, opened: opened)
        _ = await models.loadedState()
        let machine = SettingsModels.CloudClaudeMachine(id: "vm_b", request: { op, fields in
            daemon.calls.withLock { $0.append(Call(method: op, params: fields)) }
            if op == "start" {
                return Data(#"{"loginId":"manual-id","url":"https://claude.ai/oauth/manual","callbackPort":1234,"autoUrl":"https://claude.ai/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A1234%2Fcallback"}"#.utf8)
            }
            return Data(#"{"signedIn":\#(signedIn)}"#.utf8)
        }, openCallback: { _, _, _ in false })
        models.cloudClaudeLogin = { preferred, _, _ in preferred == machine.id ? .ready(machine) : .connectable }
        models.prepareCloudClaudeLogin = { preferred, _, _ in preferred == machine.id ? machine : nil }
        _ = try await models.run(["action": "connectClaude", "cloud": true, "machine": "vm_b", "replace": "claude-token-1"], context: click)
        await models.claudeLoginTasks[.cloud]?.value
        #expect(models.state["cloudClaudeLogin"]?["phase"] == "code")
        #expect(opened.urls.map(\.path) == ["/oauth/manual"])
        #expect(daemon.committedClaudeToken.withLock { $0 })
        #expect(daemon.calls.withLock { $0 }.filter { ["finish", "cancel"].contains($0.method) }.isEmpty)

        _ = try await models.run(["action": "finishClaudeLogin", "cloud": true, "code": "fixture"], context: click)
        await models.claudeLoginTasks[.cloud]?.value
        #expect(daemon.calls.withLock { $0 }.contains(Call(method: "finish", params: ["loginId": "manual-id", "code": "fixture"])))
        #expect(models.state["cloudClaudeLogin"]?["phase"]?.stringValue == (signedIn ? "connected" : "failed"))
        #expect(daemon.committedClaudeToken.withLock { $0 }, "saved-token chats can still restore their route")
    }

    @Test func cloudClaudeMachinePickPrefersReadyThenPausedOrOfflineThenCreate() {
        typealias Candidate = SettingsCloudClaudeLogin.Candidate
        let owner = "user_owner"
        func candidate(_ id: String, status: CloudMachine.Status = .running, creator: String = "user_owner",
                       linked: Bool, supportsLogin: Bool = false, environment: String? = nil) -> Candidate {
            var record = CloudMachine(id: id, status: status)
            record.createdBy = creator
            record.environmentId = environment
            record.team = "team-1"
            return Candidate(record: record, status: status, linked: linked, supportsLogin: supportsLogin)
        }
        let shared = candidate("a-shared", creator: "user_colleague", linked: true, supportsLogin: true)
        let paused = candidate("b-paused", status: .paused, linked: false)
        let offline = candidate("c-offline", linked: false)
        let outdated = candidate("d-outdated", linked: true)
        let ready = candidate("e-ready", linked: true, supportsLogin: true)
        let later = candidate("f-ready", linked: true, supportsLogin: true)

        #expect(SettingsCloudClaudeLogin.pickMachine([later, shared, paused, ready], owner: owner, personal: false) == .ready(ready.record.id))
        #expect(SettingsCloudClaudeLogin.pickMachine([later, ready], owner: owner, personal: false, preferred: later.record.id) == .ready(later.record.id))
        #expect(SettingsCloudClaudeLogin.pickMachine([ready, paused], owner: owner, personal: false, preferred: paused.record.id, requirePreferred: true) == .link(paused.record.id))
        #expect(SettingsCloudClaudeLogin.pickMachine([ready, shared], owner: owner, personal: false, preferred: shared.record.id, requirePreferred: true) == .unavailable)
        #expect(SettingsCloudClaudeLogin.pickMachine([offline, outdated, shared, paused], owner: owner, personal: false) == .link(paused.record.id))
        #expect(SettingsCloudClaudeLogin.pickMachine([offline], owner: owner, personal: true) == .link(offline.record.id))
        #expect(SettingsCloudClaudeLogin.pickMachine([outdated], owner: owner, personal: true) == .link(outdated.record.id))
        let unnamed = candidate("g-unnamed", creator: "", linked: true, supportsLogin: true)
        #expect(SettingsCloudClaudeLogin.pickMachine([shared, unnamed], owner: owner, personal: false) == .ready(unnamed.record.id))
        #expect(SettingsCloudClaudeLogin.pickMachine([], owner: owner, personal: true) == .create)
        #expect(SettingsCloudClaudeLogin.pickMachine([shared], owner: owner, personal: false) == .create)
        let inside = candidate("inside", linked: true, supportsLogin: true, environment: "env_b")
        #expect(SettingsCloudClaudeLogin.pickMachine([ready, inside], owner: owner, personal: false, environment: "env_b") == .ready(inside.record.id))
        #expect(SettingsCloudClaudeLogin.pickMachine([ready, inside], owner: owner, personal: false, preferred: ready.record.id, requirePreferred: true, environment: "env_b") == .unavailable)
        #expect(SettingsCloudClaudeLogin.pickMachine([ready], owner: owner, personal: false, name: "new Claude") == .create)
        #expect(SettingsCloudClaudeLogin.pickMachine([ready, inside], owner: owner, personal: false, name: "inside") == .ready(inside.record.id))
        #expect(SettingsCloudClaudeLogin.pickMachine([shared, inside], owner: owner, personal: false, name: shared.record.id) == .unavailable)
    }

    @Observable fileprivate final class CloudAccount {
        var scope: [String?]? = ["user", "first-team"]
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func cancellingCloudClaudePreparationStopsTheWait(teamChanged: Bool) async throws {
        let models = make(daemon: Daemon())
        let account = CloudAccount()
        let (started, reportStarted) = AsyncStream<Void>.makeStream()
        let (waiting, releaseWait) = AsyncStream<Void>.makeStream()
        models.observeCloudClaudeAccount { account.scope }
        models.cloudClaudeLogin = { _, _, _ in .connectable }
        models.prepareCloudClaudeLogin = { _, _, _ in
            reportStarted.finish()
            for await _ in waiting {}
            try Task.checkCancellation()
            return nil
        }
        defer { releaseWait.finish() }
        _ = try await models.run(["action": "connectClaude", "cloud": true], context: click)
        for await _ in started {}
        let task = try #require(models.claudeLoginTasks[.cloud])
        if teamChanged {
            account.scope = ["user", "second-team"]
        } else {
            _ = try await models.run(["action": "cancelClaudeLogin", "cloud": true], context: click)
        }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            releaseWait.finish()
        }
        #expect(task.isCancelled)
        #expect(models.state["cloudClaudeLogin"]?["phase"] == "idle")
    }

    @Test func firstSettingsReadWaitsForDaemonReadiness() async throws {
        let (started, reading) = AsyncStream<Void>.makeStream()
        let (ready, listening) = AsyncStream<Void>.makeStream()
        let daemon = Daemon()
        daemon.signedInPlan.withLock { $0 = true }
        let models = make(daemon: daemon, waitForReady: {
            reading.finish()
            for await _ in ready {}
        })
        async let firstState = models.loadedState()
        for await _ in started {}
        #expect(daemon.calls.withLock { $0.isEmpty })
        listening.finish()

        let state = await firstState
        let personal = try #require(state["personal"])
        #expect(personal["available"] == .bool(true))
        let plan = try #require(personal["connections"]?.arrayValue?.last)
        #expect(plan["id"] == .string("chatgpt-1"))
        #expect(plan["canCheckAccess"] == .bool(false))
        #expect(daemon.calls.withLock { $0.map(\.method) } == [AcpmuxHarnessMethod.connections.rawValue])
    }

    @Test func stateComposesAcpmuxConnectionsAsThePageDrawsThem() async throws {
        let daemon = Daemon()
        let models = make(daemon: daemon)
        let state = await models.loadedState()
        let personal = try #require(state["personal"])
        #expect(personal["available"] == .bool(true))
        #expect(personal["spread"] == .bool(true))
        let rows = try #require(personal["connections"]?.arrayValue)
        // An unknown kind is not drawn; the rest keep acpmux's order, in the page's camelCase.
        #expect(rows.map { $0["id"]?.stringValue } == ["codex-login", "claude-login"])
        #expect(rows[0] == [
            "id": "codex-login", "credentialInstance": .null, "kind": "codex-login", "provider": "openai", "families": ["codex"], "label": "ChatGPT",
            "email": .null, "plan": "plus", "signedIn": true, "enabled": true, "defaultFor": ["codex"], "servesCloud": false,
            "signInReason": .null, "canServeCloud": false, "cloudFamilies": ["codex"], "canCheckAccess": false,
            "canReplaceKey": false, "endpoint": .null, "launchHarness": .null, "expiresAt": .null, "keyRevision": .null,
        ])
        #expect(rows[1]["signedIn"] == .bool(false))
        #expect(rows[1]["serves_cloud"] == nil)
        // Revision 2: no team gateway on the page.
        #expect(state["organization"]?["gateway"] == nil)
        // No team: no organization connections and no members policy.
        #expect(state["organization"]?["team"] == .null)
        #expect(state["organization"]?["keys"] == .array([]))
        #expect(state["members"] == .null)
        #expect(state["chatgpt"] == ["attempt": .null, "error": .null])
    }

    @Test func theSettingIsTheSpreadWriterAndAcpmuxFollowsIt() async throws {
        let daemon = Daemon()
        let setting = Setting()
        let models = make(daemon: daemon, spread: (read: { setting.on }, write: { on in setting.written.append(on); setting.on = on }))
        // acpmux answers spread on; the setting says off: the read pushes the setting's value.
        let state = await models.loadedState()
        #expect(state["personal"]?["spread"] == .bool(false))
        #expect(daemon.calls.withLock { $0 }.contains(Call(method: "_acpmux/connections/spread.set", params: ["on": "false"])))
        _ = try await models.run(["action": "spread", "on": true], context: click)
        #expect(setting.written == [true])
        #expect(daemon.calls.withLock { $0 }.last == Call(method: "_acpmux/connections/spread.set", params: ["on": "true"]))
        #expect(models.state["personal"]?["spread"] == .bool(true))
    }

    @Test func addKeyPassesOnlyTheKeychainReference() async throws {
        let daemon = Daemon()
        let keys = Keys()
        let models = make(daemon: daemon, keys: keys)
        _ = await models.loadedState()
        let key = "sk-ant-api03-THE-RAW-KEY-0123456789"
        _ = try await models.run(["action": "addKey", "provider": "anthropic", "key": .string(key + "\n"), "label": "Work"], context: click)
        #expect(keys.stored.withLock { $0 } == ["keychain:cmux-model-key/anthropic-test": key])
        let add = try #require(daemon.calls.withLock { $0 }.first { $0.method == "_acpmux/connections/key.add" })
        #expect(add.params == ["provider": "anthropic", "secret": "keychain:cmux-model-key/anthropic-test", "label": "Work"])
        // The key reaches no daemon call and no page state.
        #expect(!daemon.calls.withLock { $0 }.contains { $0.params.values.contains { $0.contains("THE-RAW-KEY") } })
        #expect(!models.state.compactText.contains("THE-RAW-KEY"))
        #expect(keys.deleted.withLock { $0 }.isEmpty)
    }

    @Test(arguments: [false, true])
    func verifyAndAddKeyUsesOneGestureAndDoesNotStoreARefusedKey(refused: Bool) async throws {
        let daemon = Daemon()
        daemon.keyCheckFailure.withLock { $0 = refused ? "The provider refused the key (HTTP 401)." : nil }
        let keys = Keys()
        let models = make(daemon: daemon, keys: keys)
        let key = "sk-ant-api03-fixture"
        let result = try await models.run([
            "action": "addKey", "provider": "anthropic", "key": .string(key), "verifyAccess": true,
        ], context: click)
        let calls = daemon.calls.withLock { $0 }
        #expect(calls.first?.params == ["provider": "anthropic", "apiKey": key, "listModels": "true"])
        #expect(calls.first?.method == AcpmuxHarnessMethod.routeTest.rawValue)
        #expect(keys.stored.withLock { $0 }.isEmpty == refused)
        if refused {
            #expect(result["failure"] == "The provider refused the key (HTTP 401).")
            #expect(calls.count == 1)
        } else {
            #expect(result["failure"] == nil)
            let add = try #require(calls.first { $0.method == AcpmuxHarnessMethod.connectionsKeyAdd.rawValue })
            #expect(add.params == ["provider": "anthropic", "secret": "keychain:cmux-model-key/anthropic-test"])
        }
    }

    @Test(arguments: ["The provider refused the key (HTTP 401).", "the endpoint was not reached: check the base URL"])
    func aCloudKeyCanBeSavedAfterTheMacFailsToVerifyIt(failure: String) async throws {
        let daemon = Daemon()
        daemon.keyCheckFailure.withLock { $0 = failure }
        let keys = Keys()
        let models = make(daemon: daemon, keys: keys)
        let key = "sk-proj-fixture"
        let refused = try await models.run([
            "action": "addKey", "provider": "openai", "key": .string(key), "verifyAccess": true, "servesCloud": true,
        ], context: click)
        #expect(refused["failure"] == .string(failure))
        #expect(refused["verificationFailed"] == true)
        #expect(keys.stored.withLock { $0 }.isEmpty)

        _ = try await models.run([
            "action": "addKey", "provider": "openai", "key": .string(key), "verifyAccess": false, "servesCloud": true,
        ], context: click)
        let calls = daemon.calls.withLock { $0 }
        #expect(calls.filter { $0.method == AcpmuxHarnessMethod.routeTest.rawValue }.count == 1)
        #expect(calls.contains(Call(method: AcpmuxHarnessMethod.connectionsKeyAdd.rawValue, params: [
            "provider": "openai", "secret": "keychain:cmux-model-key/openai-test", "servesCloud": "true",
        ])))
        #expect(keys.stored.withLock { $0 } == ["keychain:cmux-model-key/openai-test": key])
    }

    @Test func aRefusedKeyAddTakesTheKeychainItemBackOut() async throws {
        let daemon = Daemon()
        daemon.refuseKeyAdd.withLock { $0 = true }
        let keys = Keys()
        let models = make(daemon: daemon, keys: keys)
        await #expect(throws: PageError.self) {
            _ = try await models.run(["action": "addKey", "provider": "openai", "key": "sk-proj-0123456789abcdef"], context: click)
        }
        #expect(keys.deleted.withLock { $0 } == ["keychain:cmux-model-key/openai-test"])
        // An empty paste or an unknown provider never reaches the Keychain.
        await #expect(throws: PageError.self) {
            _ = try await models.run(["action": "addKey", "provider": "openai", "key": " \n\u{200B} "], context: click)
        }
        await #expect(throws: PageError.self) {
            _ = try await models.run(["action": "addKey", "provider": "acme", "key": "sk-0123456789"], context: click)
        }
        #expect(keys.stored.withLock { $0 }.count == 1)
    }

    @Test func aWrappedKeySavesAsOneWordAfterTheProvidersCheck() async throws {
        let daemon = Daemon()
        daemon.keyCheck.withLock { $0 = #"{"result":"ok","save":true,"message":null}"# }
        let keys = Keys()
        let models = make(daemon: daemon, keys: keys)
        _ = try await models.run(["action": "addKey", "provider": "openai",
                                  "key": "  sk-proj-0123\n4567 89ab\u{200B}cdef\r\n"], context: click)
        #expect(keys.stored.withLock { $0 } == ["keychain:cmux-model-key/openai-test": "sk-proj-0123456789abcdef"])
        let methods = daemon.calls.withLock { $0 }.map(\.method)
        let check = try #require(methods.firstIndex(of: "_acpmux/connections/key.check"))
        let add = try #require(methods.firstIndex(of: "_acpmux/connections/key.add"))
        #expect(check < add)
        #expect(daemon.calls.withLock { $0 }[check].params == ["provider": "openai", "secret": "keychain:cmux-model-key/openai-test"])
        #expect(keys.deleted.withLock { $0 }.isEmpty)
    }

    @Test func aKeyTheProviderRefusesIsTakenBackOutAndSaid() async throws {
        let daemon = Daemon()
        daemon.keyCheck.withLock { $0 = #"{"result":"bad_key","save":false,"message":"Key rejected by OpenAI"}"# }
        let keys = Keys()
        let models = make(daemon: daemon, keys: keys)
        let refusal = await #expect(throws: PageError.self) {
            _ = try await models.run(["action": "addKey", "provider": "openai", "key": "sk-proj-WRONG0123456789"], context: click)
        }
        #expect(refusal?.code == "cmux.models.key_rejected")
        #expect(refusal?.message == "Key rejected by OpenAI")
        #expect(keys.deleted.withLock { $0 } == ["keychain:cmux-model-key/openai-test"])
        #expect(!daemon.calls.withLock { $0 }.contains { $0.method == "_acpmux/connections/key.add" })
        // A provider that does not answer saves anyway.
        daemon.keyCheck.withLock { $0 = #"{"result":"unreachable","save":true,"message":null}"# }
        _ = try await models.run(["action": "addKey", "provider": "openai", "key": "sk-proj-AWAY0123456789"], context: click)
        #expect(daemon.calls.withLock { $0 }.contains { $0.method == "_acpmux/connections/key.add" })
    }

    @Test func changesNeedThePersonsGesture() async throws {
        let daemon = Daemon()
        let keys = Keys()
        let models = make(daemon: daemon, keys: keys)
        let script = PageCallContext(page: "cmux.settings", origin: "page", confirmed: false, opid: "op", userGesture: false, gestureEvent: nil)
        for action: JSONValue in [["action": "addKey", "provider": "openai", "key": "sk-0123456789"], ["action": "spread", "on": false],
                                  ["action": "connectChatGPT"], ["action": "connectChatGPTDevice"],
                                  ["action": "openChatGPTDevice"], ["action": "cancelChatGPTDevice"],
                                  ["action": "order", "ids": ["codex-login"]]] {
            await #expect(throws: PageError.self) { _ = try await models.run(action, context: script) }
        }
        #expect(keys.stored.withLock { $0 }.isEmpty)
        #expect(daemon.calls.withLock { $0 }.isEmpty)
    }

    @Test(arguments: ["grok", "cursor"])
    func nativeSubscriptionReflectsAnExistingLogin(provider: String) async throws {
        let daemon = Daemon()
        daemon.nativeProvider.withLock { $0 = provider }
        let models = make(daemon: daemon)

        let state = await models.loadedState()
        let listed = try #require(state["personal"]?["connections"]?.arrayValue?.first)
        #expect(listed["id"]?.stringValue == "\(provider)-native-login")
        #expect(listed["kind"] == "native-login")
        #expect(listed["provider"]?.stringValue == provider)
        #expect(listed["signedIn"] == .bool(true))
        #expect(listed["servesCloud"] == .bool(false))
        #expect(daemon.calls.withLock { $0.map(\.method) } == [AcpmuxHarnessMethod.connections.rawValue])

        _ = try await models.run(["action": "order", "ids": ["codex-login"]], context: click)
        let afterOrder = try #require(models.state["personal"]?["connections"]?.arrayValue)
        #expect(afterOrder.contains(listed))
        #expect(daemon.calls.withLock { $0.map(\.method) } == [
            AcpmuxHarnessMethod.connections.rawValue, AcpmuxHarnessMethod.connectionsOrderSet.rawValue
        ])

        daemon.nativeProvider.withLock { $0 = nil }
        await models.refresh()
        let afterLogout = try #require(models.state["personal"]?["connections"]?.arrayValue)
        #expect(!afterLogout.contains { $0["id"]?.stringValue == "\(provider)-native-login" })
    }

    @Test func deviceReauthenticationReportsItsTargetWithTheChallenge() async throws {
        let daemon = Daemon()
        daemon.signedInPlan.withLock { $0 = true }
        let (entered, onWait) = AsyncStream<Void>.makeStream()
        let (outcomes, finish) = AsyncStream<Data>.makeStream()
        let models = make(daemon: daemon, waitForDevice: {
            onWait.finish()
            for await reply in outcomes { return reply }
            return Data()
        })
        _ = await models.loadedState()
        _ = try await models.run(["action": "connectChatGPTDevice", "id": "chatgpt-1"], context: click)
        let task = models.chatgptDeviceTask
        for await _ in entered {}
        #expect(models.state["deviceTarget"] == "chatgpt-1")
        #expect(models.state["chatgptDevice"]?["phase"] == "waiting")
        finish.yield(Data(#"{"status":"failed","error":"different_account","actual":"other@example.com","expected":"first@example.com"}"#.utf8))
        await task?.value
        #expect(models.state["deviceTarget"] == "chatgpt-1")
        #expect(models.state["chatgptDevice"]?["error"] == "different_account")
    }

    @Test(arguments: [false, true])
    func aDisabledPlanTurnsOnDuringCloudDeviceSignIn(cloud: Bool) async throws {
        let daemon = Daemon()
        daemon.savedPlanEnabled.withLock { $0 = false }
        let models = make(daemon: daemon, waitForDevice: {
            Data(#"{"status":"done","connection_id":"chatgpt-1"}"#.utf8)
        })
        _ = await models.loadedState()
        _ = try await models.run(["action": "connectChatGPTDevice", "id": "chatgpt-1", "servesCloud": .bool(cloud)], context: click)
        await models.chatgptDeviceTask?.value

        let methods = daemon.calls.withLock { $0.map(\.method) }
        if cloud {
            let enabled = try #require(methods.firstIndex(of: AcpmuxHarnessMethod.accountSet.rawValue))
            let began = try #require(methods.firstIndex(of: AcpmuxHarnessMethod.chatgptDeviceBegin.rawValue))
            #expect(enabled < began)
            #expect(daemon.calls.withLock { $0[enabled].params } == ["id": "chatgpt-1", "enabled": "true", "instance": "fixture-plan"])
        } else {
            #expect(!methods.contains(AcpmuxHarnessMethod.accountSet.rawValue))
        }
        let plan = models.state["personal"]?["connections"]?.arrayValue?.first { $0["id"] == "chatgpt-1" }
        #expect(plan?["enabled"] == .bool(cloud))
        #expect(models.state["chatgptDevice"]?["phase"] == "connected")
    }

    @Test(arguments: [false, true])
    func reauthenticatingADisabledPlanKeepsItDisabled(cancel: Bool) async throws {
        let daemon = Daemon()
        daemon.signedInPlan.withLock { $0 = true }
        daemon.savedPlanEnabled.withLock { $0 = false }
        let (entered, onWait) = AsyncStream<Void>.makeStream()
        let (outcomes, finish) = AsyncStream<Data>.makeStream()
        let models = make(daemon: daemon, waitForDevice: {
            onWait.finish()
            for await reply in outcomes { return reply }
            return Data()
        })
        _ = await models.loadedState()
        _ = try await models.run(["action": "connectChatGPTDevice", "id": "chatgpt-1", "servesCloud": true], context: click)
        let task = try #require(models.chatgptDeviceTask)
        for await _ in entered {}
        #expect(daemon.savedPlanEnabled.withLock { $0 } == false)
        if cancel {
            _ = try await models.run(["action": "cancelChatGPTDevice"], context: click)
        } else {
            finish.yield(Data(#"{"status":"done","connection_id":"chatgpt-1"}"#.utf8))
        }
        finish.finish()
        await task.value

        #expect(!daemon.calls.withLock { $0.contains { $0.method == AcpmuxHarnessMethod.accountSet.rawValue } })
        #expect(daemon.savedPlanEnabled.withLock { $0 } == false)
        #expect(models.state["chatgptDevice"]?["phase"] == (cancel ? "idle" : "connected"))
    }

    @Test(arguments: [false, true])
    func deviceSignInOpensOnlyOnClickAndClearsItsCode(cancel: Bool) async throws {
        let daemon = Daemon()
        let opened = Opened()
        let keys = Keys()
        let (entered, onWait) = AsyncStream<Void>.makeStream()
        let (outcomes, finish) = AsyncStream<Data>.makeStream()
        let models = make(daemon: daemon, keys: keys, opened: opened, waitForDevice: {
            onWait.yield(())
            var next = outcomes.makeAsyncIterator()
            return await next.next() ?? Data()
        })
        _ = try await models.run(["action": "connectChatGPTDevice"], context: click)
        let task = models.chatgptDeviceTask
        var wait = entered.makeAsyncIterator()
        _ = await wait.next()
        #expect(models.state["chatgptDevice"]?["phase"] == "waiting")
        #expect(models.state["chatgptDevice"]?["attempt"] == nil)
        #expect(opened.urls.isEmpty)
        _ = try await models.run(["action": "openChatGPTDevice"], context: click)
        #expect(opened.urls.map(\.absoluteString) == ["https://auth.openai.com/codex/device"])
        if cancel {
            _ = try await models.run(["action": "cancelChatGPTDevice"], context: click)
            #expect(daemon.calls.withLock { $0 }.last == Call(method: AcpmuxHarnessMethod.chatgptDeviceCancel.rawValue, params: ["attempt": "device-attempt"]))
        }
        finish.yield(Data((cancel ? #"{"status":"cancelled"}"# : #"{"status":"done","connection":{"id":"chatgpt-1"}}"#).utf8))
        await task?.value
        let expected: JSONValue = cancel ? ["phase": "idle"] : ["phase": "connected", "id": "chatgpt-1"]
        #expect(models.state["chatgptDevice"] == expected)
        #expect(models.connections.contains { $0["kind"] == "chatgpt-plan" } == !cancel)
        #expect(keys.stored.withLock { $0 }.isEmpty)
    }

    @Test func aDeviceConnectClickCanOpenTheBrowserOnceTheCodeArrives() async throws {
        let opened = Opened()
        let (entered, onWait) = AsyncStream<Void>.makeStream()
        let (outcomes, finish) = AsyncStream<Data>.makeStream()
        defer { finish.finish() }
        let models = make(daemon: Daemon(), opened: opened, waitForDevice: {
            onWait.yield(())
            var next = outcomes.makeAsyncIterator()
            return await next.next() ?? Data()
        })
        _ = try await models.run(["action": "connectChatGPTDevice", "openBrowser": true], context: click)
        let task = models.chatgptDeviceTask
        var wait = entered.makeAsyncIterator()
        _ = await wait.next()
        #expect(models.state["chatgptDevice"]?["phase"] == "waiting")
        #expect(opened.urls.map(\.absoluteString) == ["https://auth.openai.com/codex/device"])
        finish.yield(Data(#"{"status":"cancelled"}"#.utf8))
        await task?.value
    }

    @Test func deviceRetryCanStartBeforeTheCancelledWaitReplies() async throws {
        let daemon = Daemon()
        let (entered, onWait) = AsyncStream<Int>.makeStream()
        let replies = OSAllocatedUnfairLock<[Int: CheckedContinuation<Data, Never>]>(initialState: [:])
        let waiting = OSAllocatedUnfairLock(initialState: 0)
        defer {
            let remaining = replies.withLock { buffer in
                let pending = Array(buffer.values)
                buffer.removeAll()
                return pending
            }
            for reply in remaining { reply.resume(returning: Data()) }
        }
        let models = make(daemon: daemon, waitForDevice: {
            let number = waiting.withLock { count in count += 1; return count }
            return await withCheckedContinuation { reply in
                replies.withLock { $0[number] = reply }
                onWait.yield(number)
            }
        })
        _ = try await models.run(["action": "connectChatGPTDevice"], context: click)
        let cancelled = models.chatgptDeviceTask
        var call = entered.makeAsyncIterator()
        #expect(await call.next() == 1)
        _ = try await models.run(["action": "cancelChatGPTDevice"], context: click)
        _ = try await models.run(["action": "connectChatGPTDevice"], context: click)
        let phase = models.state["chatgptDevice"]?["phase"]?.stringValue
        try #require(phase == "starting" || phase == "waiting")
        #expect(await call.next() == 2)
        let retry = models.chatgptDeviceTask
        replies.withLock { $0.removeValue(forKey: 1) }?.resume(returning: Data(#"{"status":"failed","error":"access_denied"}"#.utf8))
        await cancelled?.value
        #expect(models.state["chatgptDevice"]?["phase"] == "waiting")
        replies.withLock { $0.removeValue(forKey: 2) }?.resume(returning: Data(#"{"status":"failed","error":"expired_token"}"#.utf8))
        await retry?.value
        #expect(models.state["chatgptDevice"] == ["phase": "failed", "error": "expired_token"])
    }

    @Test(arguments: ["expired_token", "access_denied", "network", "already_signed_in"])
    func deviceSignInPublishesTypedFailures(code: String) async throws {
        let models = make(daemon: Daemon(), waitForDevice: {
            Data(#"{"status":"failed","error":"\#(code)"}"#.utf8)
        })
        _ = try await models.run(["action": "connectChatGPTDevice"], context: click)
        await models.chatgptDeviceTask?.value
        #expect(models.state["chatgptDevice"] == ["phase": "failed", "error": .string(code)])
    }

    @Test func chatGPTSignInGoesFromPendingToDone() async throws {
        let daemon = Daemon()
        daemon.waits.withLock { $0 = ["pending", "pending", "done"] }
        let opened = Opened()
        let models = make(daemon: daemon, opened: opened)
        _ = await models.loadedState()
        let answer = try await models.run(["action": "connectChatGPT"], context: click)
        #expect(answer == ["attempt": "att-1"])
        #expect(opened.urls.map(\.host) == ["auth.openai.com"])
        #expect(models.state["chatgpt"] == ["attempt": "att-1", "error": .null])
        await models.chatgptTask?.value
        #expect(daemon.calls.withLock { $0 }.filter { $0.method == "_acpmux/connections/chatgpt.wait" }.count == 3)
        #expect(models.state["chatgpt"] == ["attempt": .null, "error": .null])
        // Done reads the connections again: the new plan shows.
        #expect(models.state["personal"]?["connections"]?.arrayValue?.contains { $0["kind"] == "chatgpt-plan" } == true)
    }

    /// Leo, 2026-11-25: "what about other ones? chatgpt?": OpenAI's sign-in opens in cmux's own browser,
    /// as Claude's does, never the person's.
    @Test func chatGPTSignInOpensInCmuxsOwnBrowser() async throws {
        let daemon = Daemon()
        daemon.waits.withLock { $0 = ["done"] }
        let opened = Opened()
        let inApp = Opened()
        let harnesses = SettingsHarnesses(environment: { nil }, openTerminal: { _ in false },
                                          openSignInPage: { url, _ in inApp.urls.append(url); return {} })
        let models = make(daemon: daemon, opened: opened, harnesses: harnesses)
        _ = try await models.run(["action": "connectChatGPT"], context: click)
        #expect(inApp.urls.map(\.host) == ["auth.openai.com"])
        #expect(opened.urls.isEmpty)
        await models.chatgptTask?.value
    }

    @Test func chatGPTSignInShowsItsFailure() async throws {
        let daemon = Daemon()
        daemon.waits.withLock { $0 = ["pending", "failed"] }
        let models = make(daemon: daemon)
        var failures: [String] = []
        models.onSignInFailed = { family, code in failures.append("\(family):\(code)") }
        _ = try await models.run(["action": "connectChatGPT"], context: click)
        await models.chatgptTask?.value
        #expect(models.state["chatgpt"] == ["attempt": .null, "error": "no_plan_scope"])
        // cmux#63349: a Cloud chat waiting on this sign-in hears it failed, so its card stops waiting.
        #expect(failures == ["codex:no_plan_scope"])
    }

    @Test func onlyOpenAIsSignInPageIsOpened() async throws {
        let daemon = Daemon()
        daemon.beginURL.withLock { $0 = "https://evil.example/authorize" }
        let opened = Opened()
        let models = make(daemon: daemon, opened: opened)
        await #expect(throws: PageError.self) { _ = try await models.run(["action": "connectChatGPT"], context: click) }
        #expect(opened.urls.isEmpty)
        #expect(models.state["chatgpt"]?["attempt"] == .null)
    }

    @Test func aTeamKeyKindFollowsItsShape() {
        #expect(SettingsModels.kind(of: "sk-ant-oat01-abc") == "oauth")
        #expect(SettingsModels.kind(of: #"{"tokens":{}}"#) == "oauth")
        #expect(SettingsModels.kind(of: "sk-proj-abc") == "api_key")
    }

    @Test func theKeychainLineQuotesItsWords() {
        #expect(KeychainModelKeyStore.quoted(#"a"b\c"#) == #""a\"b\\c""#)
    }

    @Test func addClaudeTokenPassesOnlyTheKeychainReference() async throws {
        let daemon = Daemon()
        let keys = Keys()
        let models = make(daemon: daemon, keys: keys)
        let token = "sk-ant-oat01-THE-RAW-TOKEN-0123456789"
        _ = try await models.run(["action": "addClaudeToken", "token": .string(token + "\n"), "label": "Max"], context: click)
        #expect(keys.stored.withLock { $0 } == ["keychain:cmux-model-key/claude-token-test": token])
        let add = try #require(daemon.calls.withLock { $0 }.first { $0.method == "_acpmux/connections/claude_token.add" })
        #expect(add.params == ["secret": "keychain:cmux-model-key/claude-token-test", "label": "Max"])
        #expect(!daemon.calls.withLock { $0 }.contains { $0.params.values.contains { $0.contains("THE-RAW-TOKEN") } })
        #expect(!models.state.compactText.contains("THE-RAW-TOKEN"))
        // acpmux's answer shows at once: a claude-token connection of Anthropic that serves Cloud.
        let row = try #require(models.state["personal"]?["connections"]?.arrayValue?.first)
        #expect(row["kind"] == "claude-token")
        #expect(row["provider"] == "anthropic")
        #expect(row["servesCloud"] == .bool(true))
    }

    @Test(arguments: [true, false])
    func replacingClaudeTokenOrdersTheNewIdentityBeforeRemovingTheOldOne(orderSucceeds: Bool) async throws {
        let daemon = Daemon()
        let keys = Keys()
        let old = #"{"id":"claude-token","kind":"claude-token","credential_instance":"old"}"#
        let other = #"{"id":"claude-token-2","kind":"claude-token","credential_instance":"other"}"#
        let new = #"{"id":"claude-token-3","kind":"claude-token","credential_instance":"new"}"#
        let kept = orderSucceeds ? new : old
        let removedID = orderSucceeds ? "claude-token" : "claude-token-3"
        let removedInstance = orderSucceeds ? "old" : "new"
        let removedReference = "keychain:cmux-model-key/claude-token-\(orderSucceeds ? "old" : "test")"
        daemon.modelReplies.withLock {
            $0 = [
                AcpmuxHarnessMethod.connections.rawValue: .success(Data(#"{"connections":[\#(old),\#(other)]}"#.utf8)),
                AcpmuxHarnessMethod.claudeTokenAdd.rawValue: .success(Data("""
                {"connections":[\(old),\(other),\(new)],
                 "added_connection":{"id":"claude-token-3","credential_instance":"new"}}
                """.utf8)),
                AcpmuxHarnessMethod.connectionsOrderSet.rawValue: orderSucceeds
                    ? .success(Data(#"{"connections":[\#(new),\#(old),\#(other)]}"#.utf8))
                    : .failure(AcpmuxRPCError(code: -32602, name: "connections.unknown_id", message: "refused")),
                AcpmuxHarnessMethod.connectionsRemove.rawValue: .success(Data("""
                {"connections":[\(kept),\(other)],"replaced_secret":"\(removedReference)"}
                """.utf8)),
            ]
        }
        let models = make(daemon: daemon, keys: keys)
        _ = await models.loadedState()
        let gesture: JSONValue = [
            "action": "addClaudeToken", "token": "sk-ant-oat01-replacement",
            "replacement": ["id": "claude-token", "instance": "old"],
        ]
        if orderSucceeds {
            _ = try await models.run(gesture, context: click)
        } else {
            await #expect(throws: PageError.self) { _ = try await models.run(gesture, context: click) }
        }

        #expect(daemon.calls.withLock { Array($0.dropFirst()) } == [
            Call(method: AcpmuxHarnessMethod.claudeTokenAdd.rawValue, params: ["secret": "keychain:cmux-model-key/claude-token-test"]),
            Call(method: AcpmuxHarnessMethod.connectionsOrderSet.rawValue, params: ["ids": "claude-token-3,claude-token,claude-token-2"]),
            Call(method: AcpmuxHarnessMethod.connectionsRemove.rawValue, params: ["id": removedID, "instance": removedInstance]),
        ])
        #expect(keys.deleted.withLock { $0 } == [removedReference])
    }

    /// Reconnect on a saved Claude token runs the same one click (`claude setup-token`) and the new
    /// token takes the old one's place: reconnecting never leaves two rows for one Claude plan.
    @Test func reconnectingAClaudeTokenInOneClickReplacesItInPlace() async throws {
        let daemon = Daemon()
        let old = #"{"id":"claude-token","kind":"claude-token","credential_instance":"old"}"#
        let other = #"{"id":"claude-token-2","kind":"claude-token","credential_instance":"other"}"#
        let new = #"{"id":"claude-token-3","kind":"claude-token","credential_instance":"new"}"#
        daemon.modelReplies.withLock {
            $0 = [AcpmuxHarnessMethod.connections.rawValue: .success(Data(#"{"connections":[\#(old),\#(other)]}"#.utf8))]
        }
        let models = make(daemon: daemon)
        _ = await models.loadedState()
        daemon.modelReplies.withLock {
            $0 = [
                AcpmuxHarnessMethod.connections.rawValue: .success(Data(#"{"connections":[\#(old),\#(other),\#(new)]}"#.utf8)),
                AcpmuxHarnessMethod.claudeTokenBegin.rawValue: .success(Data(#"{"attempt":"ct-1","url":"https://claude.ai/oauth/authorize"}"#.utf8)),
                AcpmuxHarnessMethod.claudeTokenWait.rawValue: .success(Data(#"{"status":"done","connection":\#(new),"error":null}"#.utf8)),
                AcpmuxHarnessMethod.connectionsOrderSet.rawValue: .success(Data(#"{"connections":[\#(new),\#(old),\#(other)]}"#.utf8)),
                AcpmuxHarnessMethod.connectionsRemove.rawValue: .success(Data(#"{"connections":[\#(new),\#(other)]}"#.utf8)),
            ]
        }
        // Only a token this page lists can be replaced.
        await #expect(throws: PageError.self) {
            _ = try await models.run(["action": "connectClaudeToken", "replacement": ["id": "claude-token", "instance": "stale"]], context: click)
        }
        _ = try await models.run(["action": "connectClaudeToken", "replacement": ["id": "claude-token", "instance": "old"]], context: click)
        await models.claudeTokenTask?.value

        #expect(models.state["claudeToken"] == ["attempt": .null, "phase": .null, "error": .null, "saved": true])
        let mutations = daemon.calls.withLock { calls in
            calls.filter { [AcpmuxHarnessMethod.connectionsOrderSet.rawValue, AcpmuxHarnessMethod.connectionsRemove.rawValue].contains($0.method) }
        }
        #expect(mutations == [
            Call(method: AcpmuxHarnessMethod.connectionsOrderSet.rawValue, params: ["ids": "claude-token-3,claude-token,claude-token-2"]),
            Call(method: AcpmuxHarnessMethod.connectionsRemove.rawValue, params: ["id": "claude-token", "instance": "old"]),
        ])
        #expect(models.connections.compactMap { $0["id"]?.stringValue } == ["claude-token-3", "claude-token-2"])

        // A plain Connect adds a token and replaces nothing.
        daemon.calls.withLock { $0.removeAll() }
        _ = try await models.run(["action": "connectClaudeToken"], context: click)
        await models.claudeTokenTask?.value
        #expect(!daemon.calls.withLock { $0 }.contains { $0.method == AcpmuxHarnessMethod.connectionsRemove.rawValue })
    }

    @Test func aClaudeTokenNeedsItsShape() async throws {
        let daemon = Daemon()
        let keys = Keys()
        let models = make(daemon: daemon, keys: keys)
        for token in ["sk-ant-api03-not-a-setup-token", "sk-ant-oat01-", "sk-ant-oatxx-abc", "sk-ant-oat01-a│b", "sk-ant-oat01-a\"", "  \n ", ""] {
            await #expect(throws: PageError.self) {
                _ = try await models.run(["action": "addClaudeToken", "token": .string(token)], context: click)
            }
        }
        #expect(keys.stored.withLock { $0 }.isEmpty)
        #expect(daemon.calls.withLock { $0 }.isEmpty)
        // A refused add takes the Keychain item back out.
        daemon.refuseKeyAdd.withLock { $0 = true }
        await #expect(throws: PageError.self) {
            _ = try await models.run(["action": "addClaudeToken", "token": "sk-ant-oat01-abc"], context: click)
        }
        #expect(keys.deleted.withLock { $0 } == ["keychain:cmux-model-key/claude-token-test"])
    }

    @Test func aWrappedOrPaddedClaudeTokenIsSavedWithoutItsWhitespace() async throws {
        // Leo, 2026-11-25: "your terminal sometimes gets cut off with spaces and the text entry doesnt
        // strip spaces". A token wrapped across lines, padded with spaces or a zero-width space is the
        // one token the terminal printed.
        let token = "sk-ant-oat01-ABCdef_0123-456789xyz"
        let pasted = "  sk-ant-oat01-ABCdef_0123\n   -456789\u{200B}xyz \r\n\t"
        #expect(SettingsModels.withoutWhitespace(pasted) == token)
        #expect(SettingsModels.isClaudeToken(SettingsModels.withoutWhitespace(pasted)))
        let daemon = Daemon()
        let keys = Keys()
        let models = make(daemon: daemon, keys: keys)
        _ = await models.loadedState()
        _ = try await models.run(["action": "addClaudeToken", "token": .string(pasted)], context: click)
        #expect(keys.stored.withLock { $0 } == ["keychain:cmux-model-key/claude-token-test": token])
    }

    @Test func claudeSetupTokenOnAnOlderDaemonOpensATerminalTabRunningIt() async throws {
        let daemon = Daemon()
        let typed = Typed()
        let harnesses = SettingsHarnesses(environment: { nil }, openTerminal: { line in typed.lines.append(line); return true })
        let models = make(daemon: daemon, harnesses: harnesses)
        _ = try await models.run(["action": "claudeSetupToken"], context: click)
        #expect(typed.lines == ["claude setup-token"])
        // Only from the person's own gesture.
        let script = PageCallContext(page: "cmux.settings", origin: "page", confirmed: false, opid: "op", userGesture: false, gestureEvent: nil)
        await #expect(throws: PageError.self) { _ = try await models.run(["action": "claudeSetupToken"], context: script) }
        #expect(typed.lines.count == 1)
    }

    /// Leo, 2026-11-25: "surely we can minimize the cruft all around here" (no copy and paste at all):
    /// one click runs `claude setup-token` inside acpmux, opens Claude's page and waits for the connection.
    @Test func claudeConnectsInOneClickWithNoTerminalAndNoPaste() async throws {
        let daemon = Daemon()
        daemon.claudeOneClick.withLock { $0 = true }
        daemon.claudeWaits.withLock { $0 = ["pending", "done"] }
        let opened = Opened()
        let typed = Typed()
        let harnesses = SettingsHarnesses(environment: { nil }, openTerminal: { line in typed.lines.append(line); return true })
        let models = make(daemon: daemon, opened: opened, harnesses: harnesses)
        _ = await models.loadedState()
        let answer = try await models.run(["action": "connectClaudeToken", "label": "Claude"], context: click)
        #expect(answer == ["attempt": "ct-1"])
        #expect(opened.urls.map(\.host) == ["claude.ai"])
        #expect(models.state["claudeToken"] == ["attempt": "ct-1", "phase": "signing_in", "error": .null, "saved": false])
        await models.claudeTokenTask?.value
        #expect(models.state["claudeToken"] == ["attempt": .null, "phase": .null, "error": .null, "saved": true])
        let calls = daemon.calls.withLock { $0 }
        #expect(calls.first { $0.method == "_acpmux/connections/claude_token.begin" }?.params == ["label": "Claude"])
        #expect(calls.filter { $0.method == "_acpmux/connections/claude_token.wait" }.count == 2)
        #expect(typed.lines.isEmpty)
        // The Cloud card's Set up Claude (`claudeSetupToken`) takes the same one click on this daemon.
        daemon.claudeWaits.withLock { $0 = ["done"] }
        _ = try await models.run(["action": "claudeSetupToken"], context: click)
        await models.claudeTokenTask?.value
        #expect(typed.lines.isEmpty)
    }

    @Test func claudeOneClickShowsItsFailureAndCancels() async throws {
        let daemon = Daemon()
        daemon.claudeOneClick.withLock { $0 = true }
        daemon.claudeWaits.withLock { $0 = ["failed"] }
        let models = make(daemon: daemon)
        _ = try await models.run(["action": "connectClaudeToken"], context: click)
        await models.claudeTokenTask?.value
        #expect(models.state["claudeToken"] == ["attempt": .null, "phase": .null, "error": "claude_token.exited", "saved": false])
        daemon.claudeWaits.withLock { $0 = ["pending"] }
        _ = try await models.run(["action": "connectClaudeToken"], context: click)
        _ = try await models.run(["action": "claudeTokenCode", "code": " abc\n def "], context: click)
        #expect(daemon.calls.withLock { $0 }.contains(Call(method: "_acpmux/connections/claude_token.code", params: ["attempt": "ct-1", "code": "abcdef"])))
        _ = try await models.run(["action": "cancelClaudeToken"], context: click)
        #expect(daemon.calls.withLock { $0 }.contains(Call(method: "_acpmux/connections/claude_token.cancel", params: ["attempt": "ct-1"])))
        #expect(models.state["claudeToken"]?["attempt"] == .null)
        #expect(models.state["claudeToken"]?["saved"] == false)
    }

    /// A run that printed its token with no link first (`url: null`) opens nothing and is saved, not `bad_reply`.
    @Test func aClaudeRunWithNoLinkOpensNothingAndSaves() async throws {
        let daemon = Daemon()
        daemon.claudeOneClick.withLock { $0 = true }
        daemon.claudeURL.withLock { $0 = nil }
        daemon.claudeWaits.withLock { $0 = ["done"] }
        let opened = Opened()
        let models = make(daemon: daemon, opened: opened)
        let answer = try await models.run(["action": "connectClaudeToken"], context: click)
        #expect(answer == ["attempt": "ct-1"])
        #expect(opened.urls.isEmpty)
        await models.claudeTokenTask?.value
        #expect(models.state["claudeToken"] == ["attempt": .null, "phase": .null, "error": .null, "saved": true])
    }

    @Test func onlyClaudesSignInPageIsOpened() async throws {
        let daemon = Daemon()
        daemon.claudeOneClick.withLock { $0 = true }
        daemon.claudeURL.withLock { $0 = "https://claude.ai.evil.example/oauth" }
        let opened = Opened()
        let models = make(daemon: daemon, opened: opened)
        await #expect(throws: PageError.self) { _ = try await models.run(["action": "connectClaudeToken"], context: click) }
        #expect(opened.urls.isEmpty)
        #expect(daemon.calls.withLock { $0 }.last?.method == "_acpmux/connections/claude_token.cancel")
        let script = PageCallContext(page: "cmux.settings", origin: "page", confirmed: false, opid: "op", userGesture: false, gestureEvent: nil)
        await #expect(throws: PageError.self) { _ = try await models.run(["action": "connectClaudeToken"], context: script) }
    }

    @Test func orgKeyNeedsAnExplicitKeyOrNull() async throws {
        let models = make(daemon: Daemon())
        await #expect(throws: PageError.self) { _ = try await models.run(["action": "orgKey", "agent": "claude"], context: click) }
    }

    @Test func chatGPTWaitRefusedEndsTheAttemptWithItsCode() async throws {
        let daemon = Daemon()
        daemon.waitFailure.withLock { $0 = "chatgpt.unknown_attempt" }
        let models = make(daemon: daemon)
        _ = try await models.run(["action": "connectChatGPT"], context: click)
        await models.chatgptTask?.value
        // acpmux's own refusal ends it at once, with its code, and the attempt is cancelled.
        let methods = daemon.calls.withLock { $0 }.map(\.method)
        #expect(methods.filter { $0 == "_acpmux/connections/chatgpt.wait" }.count == 1)
        #expect(daemon.calls.withLock { $0 }.last == Call(method: "_acpmux/connections/chatgpt.cancel", params: ["attempt": "att-1"]))
        #expect(models.state["chatgpt"] == ["attempt": .null, "error": "chatgpt.unknown_attempt"])
    }

    @Test func chatGPTWaitWithNoAnswerCancelsAfterItsFailures() async throws {
        let daemon = Daemon()
        daemon.waitFailure.withLock { $0 = "" }
        let models = make(daemon: daemon)
        _ = try await models.run(["action": "connectChatGPT"], context: click)
        await models.chatgptTask?.value
        let methods = daemon.calls.withLock { $0 }.map(\.method)
        #expect(methods.filter { $0 == "_acpmux/connections/chatgpt.wait" }.count == SettingsModels.chatgptFailures)
        #expect(methods.last == "_acpmux/connections/chatgpt.cancel")
        #expect(models.state["chatgpt"] == ["attempt": .null, "error": "unreachable"])
    }

    @Test func aConnectionsChangedNoteShowsItsStateWithoutARead() async throws {
        let daemon = Daemon()
        let models = make(daemon: daemon)
        _ = await models.loadedState()
        let reads = daemon.calls.withLock { $0 }.count
        let note = #"{"jsonrpc":"2.0","method":"_acpmux/connections.changed","params":"#
            + String(decoding: Self.claudeToken, as: UTF8.self) + "}"
        await models.changed(Data(note.utf8))
        #expect(daemon.calls.withLock { $0 }.count == reads)
        #expect(models.state["personal"]?["connections"]?.arrayValue?.map { $0["id"]?.stringValue } == ["claude-token-1"])
        // A note without a state reads it again.
        await models.changed(Data(#"{"jsonrpc":"2.0","method":"_acpmux/connections.changed"}"#.utf8))
        #expect(daemon.calls.withLock { $0 }.last?.method == "_acpmux/connections")
    }
}
