import CmuxNextAccounts
import CmuxNextAgentPane
@testable import CmuxNextCloud
import Foundation
import Testing

/// A Cloud chat's picked variables on its machine (CmuxNextAccounts CloudChatEnv): a folder secret never reaches the
/// machine as a value (it goes through the vault, pinned to its hosts, or is refused); the ledger keeps names, files,
/// dependency values and placeholders, never a folder value; a machine's later secret delivery carries them again.
struct CloudChatEnvTests {
    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("chat-env-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func ledgerKeepsNoFolderValueAndReadsTheFolderAgain() throws {
        let root = try scratch(), cwd = try scratch()
        try "LOG_LEVEL=debug\n".write(to: cwd.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        let url = CloudChatEnv.Ledger.url(root)
        CloudChatEnv.Ledger.record([
            .init(name: "LOG_LEVEL", source: .folder(file: ".env")),
            .init(name: "SERVICE_URL", source: .dependency(environment: "env_api", value: "http://api")),
        ], cwd: cwd.path, machine: "vm_1", at: url)
        let stored = try String(contentsOf: url, encoding: .utf8)
        #expect(!stored.contains("debug"))
        #expect(stored.contains("SERVICE_URL"))

        // The folder's value now, not the one it had at the start.
        try "LOG_LEVEL=trace\n".write(to: cwd.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        let values = CloudChatEnv.Ledger.values(machine: "vm_1", at: url)
        #expect(values.map(\.name) == ["SERVICE_URL", "LOG_LEVEL"])
        #expect(values.last?.value == "trace")
        #expect(CloudChatEnv.Ledger.values(machine: "vm_other", at: url).isEmpty)
    }

    /// RED before: a ledger naming a folder secret (as one written before secrets went through the vault does) made
    /// a later `deliver-secrets` write the secret's value into the machine's plaintext secrets file.
    @Test func aFolderSecretIsNeverReadBackAsAPlainValue() throws {
        let root = try scratch(), cwd = try scratch()
        try "STRIPE_SECRET_KEY=sk-test-never-on-machine\nLOG_LEVEL=debug\n".write(to: cwd.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        let url = CloudChatEnv.Ledger.url(root)
        CloudChatEnv.Ledger.record([
            .init(name: "STRIPE_SECRET_KEY", source: .folder(file: ".env")),
            .init(name: "LOG_LEVEL", source: .folder(file: ".env")),
        ], cwd: cwd.path, machine: "vm_1", at: url)
        let values = CloudChatEnv.Ledger.values(machine: "vm_1", at: url)
        #expect(values.map(\.name) == ["LOG_LEVEL"])
        #expect(!values.contains { $0.value.contains("sk-test") })

        // Through the vault, its placeholder is what the machine gets, and the folder name is not kept.
        CloudChatEnv.Ledger.record([.init(name: "STRIPE_SECRET_KEY", source: .folder(file: ".env"))], cwd: cwd.path,
                                   secrets: ["STRIPE_SECRET_KEY"], routed: ["STRIPE_SECRET_KEY": "cmux-secret://STRIPE_SECRET_KEY"],
                                   machine: "vm_1", at: url)
        #expect(CloudChatEnv.Ledger.values(machine: "vm_1", at: url).map(\.value) == ["cmux-secret://STRIPE_SECRET_KEY"])
        #expect(!(try String(contentsOf: url, encoding: .utf8)).contains("sk-test"))
    }

    @Test func planSendsSecretsThroughTheVaultAndRefusesOnesWithNoHost() throws {
        let cwd = try scratch()
        try "STRIPE_SECRET_KEY=sk-test-1\nDATABASE_PASSWORD=pw-test-2\nLOG_LEVEL=debug\n".write(to: cwd.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        let plan = CloudChatEnv.plan([
            .init(name: "STRIPE_SECRET_KEY", source: .folder(file: ".env")),
            .init(name: "DATABASE_PASSWORD", source: .folder(file: ".env")),
            .init(name: "LOG_LEVEL", source: .folder(file: ".env")),
            // A dependency environment's plain variable stays plain, whatever its name.
            .init(name: "API_TOKEN", source: .dependency(environment: "env_dep", value: "plain-dep")),
        ], cwd: cwd.path)
        #expect(plan.secrets == [.init(name: "STRIPE_SECRET_KEY", value: "sk-test-1", hosts: ["api.stripe.com"])])
        #expect(plan.unsendable == ["DATABASE_PASSWORD"])
        #expect(Set(plan.plain.map(\.name)) == ["LOG_LEVEL", "API_TOKEN"])
        #expect(!plan.plain.contains { $0.value.hasPrefix("sk-test") || $0.value.hasPrefix("pw-test") })
    }

    @MainActor @Test func aSecretWithNoHostFailsTheStartBeforeAnythingIsSent() async throws {
        let root = try scratch(), cwd = try scratch()
        try "DATABASE_PASSWORD=pw-test-2\n".write(to: cwd.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        var granted = false
        do {
            _ = try await CloudChatEnv.deliver([.init(name: "DATABASE_PASSWORD", source: .folder(file: ".env"))], cwd: cwd.path,
                                               machineID: "vm_1", api: daemon(root), root: root) { _ in
                granted = true
                return .granted(env: [:], routes: [:])
            }
            Issue.record("the start went on")
        } catch let failure as CloudMoveFailure {
            #expect(failure.message.contains("DATABASE_PASSWORD"))
            #expect(!failure.message.contains("pw-test"))
            #expect(failure.sendAgain)
        }
        #expect(!granted)
        #expect(CloudChatEnv.Ledger.values(machine: "vm_1", at: CloudChatEnv.Ledger.url(root)).isEmpty)
    }

    /// RED before: a delivery that failed answered no names and the start went on without the variables.
    @MainActor @Test func aVaultThatCantKeepSecretsOffTheMachineFailsTheStart() async throws {
        let root = try scratch(), cwd = try scratch()
        try "STRIPE_SECRET_KEY=sk-test-1\n".write(to: cwd.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        var sent: [CloudChatSecrets.Secret] = []
        do {
            _ = try await CloudChatEnv.deliver([.init(name: "STRIPE_SECRET_KEY", source: .folder(file: ".env"))], cwd: cwd.path,
                                               machineID: "vm_1", api: daemon(root), root: root) { secrets in
                sent = secrets
                return .refused(code: CloudChatSecrets.unavailableCode, message: "")
            }
            Issue.record("the start went on")
        } catch let failure as CloudMoveFailure {
            #expect(failure.message.contains("STRIPE_SECRET_KEY"))
            #expect(!failure.message.contains("sk-test"))
            #expect(failure.sendAgain)
        }
        #expect(sent.map(\.hosts) == [["api.stripe.com"]])
        // Nothing was recorded for a later plaintext delivery to carry.
        #expect(CloudChatEnv.Ledger.values(machine: "vm_1", at: CloudChatEnv.Ledger.url(root)).isEmpty)
    }

    /// RED before: the platform call names the machine's whole set, and a second chat's start sent only its own secrets,
    /// revoking the first chat's under it mid-run.
    @MainActor @Test func aSecondChatSendsTheMachinesEarlierSecretsWithItsOwn() async throws {
        let root = try scratch(), first = try scratch(), second = try scratch()
        try "STRIPE_SECRET_KEY=sk-test-first\n".write(to: first.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try "GITHUB_TOKEN=gh-test-second\n".write(to: second.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        let url = CloudChatEnv.Ledger.url(root)
        CloudChatEnv.Ledger.record([.init(name: "STRIPE_SECRET_KEY", source: .folder(file: ".env"))], cwd: first.path,
                                   secrets: ["STRIPE_SECRET_KEY"], routed: ["STRIPE_SECRET_KEY": "cmux-secret://STRIPE_SECRET_KEY"],
                                   routedFrom: ["STRIPE_SECRET_KEY": .init(cwd: first.path, file: ".env")], machine: "vm_1", at: url)
        var sent: [CloudChatSecrets.Secret] = []
        _ = try? await CloudChatEnv.deliver([.init(name: "GITHUB_TOKEN", source: .folder(file: ".env"))], cwd: second.path,
                                            machineID: "vm_1", api: daemon(root), root: root) { secrets in
            sent = secrets
            return .granted(env: Dictionary(uniqueKeysWithValues: secrets.map { ($0.name, "cmux-secret://\($0.name)") }), routes: [:])
        }
        #expect(Set(sent.map(\.name)) == ["GITHUB_TOKEN", "STRIPE_SECRET_KEY"])
        #expect(sent.first { $0.name == "STRIPE_SECRET_KEY" }?.value == "sk-test-first")
        #expect(Set(CloudChatEnv.Ledger.values(machine: "vm_1", at: url).map(\.name)) == ["GITHUB_TOKEN", "STRIPE_SECRET_KEY"])
        #expect(!(try String(contentsOf: url, encoding: .utf8)).contains("test-"))

        // A start with no secrets of its own never touches the vault, so it can't revoke the machine's.
        var called = false
        _ = try? await CloudChatEnv.deliver([.init(name: "LOG_LEVEL", source: .dependency(environment: nil, value: "debug"))], cwd: nil,
                                            machineID: "vm_1", api: daemon(root), root: root) { _ in
            called = true
            return .granted(env: [:], routes: [:])
        }
        #expect(!called)
        #expect(Set(CloudChatEnv.Ledger.values(machine: "vm_1", at: url).map(\.name)) == ["GITHUB_TOKEN", "LOG_LEVEL", "STRIPE_SECRET_KEY"])
    }

    @Test func chatValuesReplaceDeclaredOnesByName() async throws {
        let merged = CloudChatEnv.Ledger.merged(declared: [("TOKEN", "declared"), ("KEEP", "k")], chat: [("TOKEN", "chat")])
        #expect(merged.map(\.name) == ["KEEP", "TOKEN"])
        #expect(merged.last?.value == "chat")

        let root = try scratch()
        CloudChatEnv.Ledger.record([.init(name: "DEP", source: .dependency(environment: nil, value: "d"))], cwd: nil, machine: "vm_2", at: CloudChatEnv.Ledger.url(root))
        let withChat = await CloudChatEnv.withChatValues([("KEEP", "k")], machine: "vm_2", root: root)
        #expect(withChat.map(\.name) == ["KEEP", "DEP"])
    }

    /// A daemon these tests never reach: each refuses before any delivery.
    private func daemon(_ root: URL) -> CloudDaemon {
        CloudDaemon(baseURL: URL(fileURLWithPath: root.path), tokens: { ("", "") }, teamID: { nil }, appVersion: "test", sendsStackSession: false)
    }
}
