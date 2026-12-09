@testable import CmuxNextAccounts
@testable import CmuxNextAgentPane
import CmuxNextPages
import CmuxNextSettings
import Foundation
import os
import Testing

@MainActor struct SettingsModelsChatGPTBrowserTests {
    private struct Call: Sendable, Equatable {
        let method: String
        let params: [String: String]
    }

    private final class Keys: ModelKeyStoring {
        func store(_ key: String, provider: String) async throws -> String { "keychain:cmux-model-key/\(provider)-test" }
        func delete(_ reference: String) async {}
    }

    private final class Daemon: Sendable {
        let calls = OSAllocatedUnfairLock<[Call]>(initialState: [])
        let replies = OSAllocatedUnfairLock<[String: Result<Data, AcpmuxRPCError>]>(initialState: [:])
        let signedInPlan = OSAllocatedUnfairLock(initialState: false)
        let savedPlanEnabled = OSAllocatedUnfairLock<Bool?>(initialState: false)
    }

    private var click: PageCallContext {
        PageCallContext(page: "cmux.settings", origin: "page", confirmed: false, opid: "op", userGesture: true, gestureEvent: 1)
    }

    private func make(daemon: Daemon) -> SettingsModels {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-chatgpt-browser-\(UUID().uuidString)")
        let environment = AcpmuxEnvironment(executable: directory.appending(path: "acpmux"), home: directory,
                                            socketPath: directory.appending(path: "a.sock").path, daemonArguments: [], childEnvironment: [:])
        return SettingsModels(
            environment: { environment },
            call: { _, method, params in
                let flat = params.compactMapValues { value -> String? in
                    if let text = value as? String { return text }
                    if let flag = value as? Bool { return flag ? "true" : "false" }
                    return nil
                }
                daemon.calls.withLock { $0.append(Call(method: method.rawValue, params: flat)) }
                if let reply = daemon.replies.withLock({ $0[method.rawValue] }) { return try reply.get() }
                switch method {
                case .connections:
                    let signedIn = daemon.signedInPlan.withLock { $0 }
                    let enabled = daemon.savedPlanEnabled.withLock { $0 } ?? true
                    return Data("""
                    {"connections":[
                      {"id":"chatgpt-1","kind":"chatgpt-plan","provider":"openai","families":["codex"],"label":"ChatGPT","email":"a@b.c",
                       "plan":"pro","signed_in":\(signedIn),"enabled":\(enabled),"default_for":[],"serves_cloud":true,
                       "credential_instance":"fixture-plan"}
                    ],"spread":true,"order_explicit":false}
                    """.utf8)
                case .accountSet where flat["id"] == "chatgpt-1" && flat["enabled"] == "true":
                    daemon.savedPlanEnabled.withLock { $0 = true }
                    return Data("{}".utf8)
                case .chatgptBegin:
                    return Data(#"{"attempt":"att-1","url":"https://auth.openai.com/oauth/authorize?client_id=app_EMoamEEZ73f0CkXaXp7hrann"}"#.utf8)
                case .chatgptWait:
                    daemon.signedInPlan.withLock { $0 = true }
                    return Data(#"{"status":"done","connection":null,"error":null}"#.utf8)
                default:
                    return Data("{}".utf8)
                }
            },
            keys: Keys(),
            openURL: { _ in })
    }

    @Test(arguments: [false, true])
    func aDisabledPlanTurnsOnDuringCloudBrowserSignIn(cloud: Bool) async throws {
        let daemon = Daemon()
        let models = make(daemon: daemon)
        _ = await models.loadedState()
        _ = try await models.run(["action": "connectChatGPT", "id": "chatgpt-1", "servesCloud": .bool(cloud)], context: click)
        await models.chatgptTask?.value

        let methods = daemon.calls.withLock { $0.map(\.method) }
        if cloud {
            let enabled = try #require(methods.firstIndex(of: AcpmuxHarnessMethod.accountSet.rawValue))
            let began = try #require(methods.firstIndex(of: AcpmuxHarnessMethod.chatgptBegin.rawValue))
            #expect(enabled < began)
            #expect(daemon.calls.withLock { $0[enabled].params } == ["id": "chatgpt-1", "enabled": "true", "instance": "fixture-plan"])
        } else {
            #expect(!methods.contains(AcpmuxHarnessMethod.accountSet.rawValue))
        }
        let plan = models.state["personal"]?["connections"]?.arrayValue?.first { $0["id"] == "chatgpt-1" }
        #expect(plan?["enabled"] == .bool(cloud))
        #expect(models.state["chatgpt"] == ["attempt": .null, "error": .null])
    }

    @Test func chatGPTBrowserSignInRecordsBeginRefusalAndWrongAccount() async throws {
        let daemon = Daemon()
        daemon.replies.withLock {
            $0[AcpmuxHarnessMethod.chatgptBegin.rawValue] = .failure(
                AcpmuxRPCError(code: -32000, name: "chatgpt.port_busy", message: "ports busy")
            )
        }
        let models = make(daemon: daemon)
        _ = await models.loadedState()
        await #expect(throws: PageError.self) {
            _ = try await models.run(["action": "connectChatGPT"], context: click)
        }
        #expect(models.state["chatgpt"] == ["attempt": .null, "error": "chatgpt.port_busy"])

        daemon.replies.withLock {
            $0.removeValue(forKey: AcpmuxHarnessMethod.chatgptBegin.rawValue)
            $0[AcpmuxHarnessMethod.chatgptWait.rawValue] = .success(
                Data(#"{"status":"failed","error":"different_account","actual":"other@example.com","expected":"first@example.com"}"#.utf8)
            )
        }
        _ = try await models.run(["action": "connectChatGPT", "id": "chatgpt-1"], context: click)
        await models.chatgptTask?.value
        #expect(models.state["chatgpt"] == [
            "attempt": .null,
            "error": "different_account",
            "target": "chatgpt-1",
            "actual": "other@example.com",
            "expected": "first@example.com",
        ])
    }
}
