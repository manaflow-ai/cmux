import Foundation
import Testing
@testable import CmuxNextAgentPane

/// What a Cloud chat's agent may make this Mac do (cmux#66086): the allowlist acts only on the
/// chat's own workspace and tab; anything that runs, types or opens on the Mac, moves focus,
/// names another object or touches settings, secrets or automations is refused with its reason.
@Suite struct CloudCallerPolicyTests {
    let policy = CloudCallerPolicy()

    /// The call's params as the daemon carries them (JSON).
    static func params(_ json: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
    }

    @Test(arguments: [
        ("workspace.rename", #"{"workspace":"current","machine":"current","session":"current","name":"Build"}"#,
         CloudCallerPolicy.Action.renameWorkspace("Build")),
        ("tab.rename", #"{"tab":"caller","name":"Docs"}"#, .renameTab("Docs")),
        ("notification.create", #"{"title":"Done","body":"tests pass","level":"info"}"#, .notify(title: "Done", body: "tests pass")),
        ("notification.create", #"{"title":"Done"}"#, .notify(title: "Done", body: "")),
        ("workspace_status.set", #"{"workspace":"current","key":"ci","text":"green"}"#, .setStatus(key: "ci", text: "green", icon: nil, color: nil)),
        ("workspace_status.clear", #"{"workspace":"current"}"#, .clearStatus(key: nil)),
        ("workspace_progress.set", #"{"value":0.5,"label":"build"}"#, .setProgress(value: 0.5, label: "build")),
        ("workspace_progress.set", #"{"value":null}"#, .setProgress(value: nil, label: nil)),
        ("workspace_progress.clear", "{}", .clearProgress),
        ("workspace_log.append", #"{"text":"built","level":"success"}"#, .log(text: "built", level: "success")),
        ("workspace.get", #"{"workspace":"current"}"#, .readPlace),
        ("tab.get", #"{"tab":"current"}"#, .readPlace),
    ] as [(String, String, CloudCallerPolicy.Action)])
    func ownPlaceCallsAreAllowed(operation: String, params: String, action: CloudCallerPolicy.Action) {
        #expect(policy.decide(operation: operation, params: Self.params(params)) == .allow(action))
    }

    /// Every family that runs, types, opens, focuses or reads on this Mac, or touches its settings,
    /// secrets, files, accounts or automations, is refused, with the reason in its message.
    @Test(arguments: [
        ("terminal.input.write", "type or click"), ("terminal.input.keys", "type or click"), ("browser.input.text", "type or click"),
        ("pane.run", "run a command"), ("workspace.run", "run a command"), ("tab.create_terminal", "run a command"),
        ("cloud.runs.start", "run a command"),
        ("workspace.open_url", "open a page"), ("browser.navigate", "open a page"), ("tab.create_browser", "open a page"),
        ("workspace.focus", "move what the person looks at"), ("tab.focus", "move what the person looks at"),
        ("pane.focus", "move what the person looks at"),
        ("settings.set", "settings"), ("keybindings.set", "settings"), ("session.shutdown", "settings"),
        ("credential.mint", "secrets"), ("browser_import.read", "secrets"), ("history.entries.list", "secrets"),
        ("git.commit", "files"), ("project.add", "files"),
        ("chief.automation.update", "automations"), ("chief.profile.create", "automations"),
        ("agent.message.send", "other chats"), ("conversation.send", "other chats"),
        ("cloud.machine.io", "Cloud account"), ("machine.list", "Cloud account"),
        ("workspace.list", "other workspaces"), ("terminal.screen.read", "other workspaces"), ("terminal.history.read", "other workspaces"),
        ("workspace.close", "not on the Cloud allowlist"), ("workspace.create", "not on the Cloud allowlist"),
        ("tab.close", "not on the Cloud allowlist"), ("sidebar.move", "not on the Cloud allowlist"),
    ])
    func everythingElseIsRefusedWithItsReason(operation: String, reason: String) {
        guard case .deny(let code, let message) = policy.decide(operation: operation, params: ["workspace": "current"]) else {
            Issue.record("\(operation) was allowed")
            return
        }
        #expect(code == "cloud_policy.denied")
        #expect(message.contains(operation))
        #expect(message.contains(reason), "\(message)")
    }

    /// An allowed operation on anything but the chat's own place, or with a field it does not take.
    @Test(arguments: [
        ("workspace.rename", #"{"workspace":"ws_other","name":"x"}"#, "cloud_policy.other_object"),
        ("workspace.rename", #"{"workspace":"focused","name":"x"}"#, "cloud_policy.other_object"),
        ("tab.rename", #"{"tab":"tab_123","name":"x"}"#, "cloud_policy.other_object"),
        ("tab.rename", #"{"pane":"pane_9","name":"x"}"#, "cloud_policy.other_object"),
        ("notification.create", #"{"title":"t","terminal_id":"term_9"}"#, "cloud_policy.other_object"),
        ("workspace.rename", #"{"session":"other","name":"x"}"#, "cloud_policy.other_object"),
        ("workspace.rename", #"{"machine":"mac-mini","name":"x"}"#, "cloud_policy.other_object"),
        ("workspace.rename", #"{"name":"x","command":"open -a Terminal"}"#, "cloud_policy.bad_params"),
        ("notification.create", #"{"title":"t","reply":true}"#, "cloud_policy.bad_params"),
        ("workspace.rename", #"{"name":7}"#, "cloud_policy.bad_params"),
        ("workspace.rename", #"{"name":"\#(String(repeating: "x", count: 257))"}"#, "cloud_policy.bad_params"),
        ("workspace.rename", #"{"name":"a\u001b]0;evil\u0007"}"#, "cloud_policy.bad_params"),
        ("notification.create", #"{"title":""}"#, "cloud_policy.bad_params"),
        ("workspace_progress.set", #"{"value":2}"#, "cloud_policy.bad_params"),
        ("workspace_log.append", #"{"text":"x","level":"shell"}"#, "cloud_policy.bad_params"),
    ] as [(String, String, String)])
    func allowedOperationsStayOnTheChatsOwnPlace(operation: String, params: String, code: String) {
        guard case .deny(let refused, _) = policy.decide(operation: operation, params: Self.params(params)) else {
            Issue.record("\(operation) \(params) was allowed")
            return
        }
        #expect(refused == code)
    }

    /// Nothing on the allowlist can execute, type, open or focus: the relay rules' never-allowed
    /// words (remote-relay-authorization.md) appear in none of its operations.
    @Test func noAllowedOperationRunsTypesOpensOrFocuses() {
        let banned: Set<String> = ["send", "input", "keys", "run", "exec", "spawn", "open", "url", "navigate", "focus", "create_terminal",
                                   "create_browser", "launch", "eval", "script", "close", "settings", "credential"]
        for operation in policy.allowed.keys {
            let words = Set(operation.split { $0 == "." || $0 == "_" }.map(String.init))
            #expect(words.isDisjoint(with: banned), "\(operation)")
        }
        #expect(policy.allowed.keys.sorted() == [
            "notification.create", "tab.get", "tab.rename", "workspace.get", "workspace.rename", "workspace_log.append",
            "workspace_progress.clear", "workspace_progress.set", "workspace_status.clear", "workspace_status.set",
        ])
    }
}
