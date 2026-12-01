import CmuxNextAccounts
import CmuxNextAgentPane
import Foundation
import Testing

/// A Cloud chat's picked variables on its machine (CmuxNextAccounts CloudChatEnv): the ledger keeps names, files
/// and dependency values, never a folder value, and a machine's later secret delivery carries them again.
struct CloudChatEnvTests {
    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("chat-env-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func ledgerKeepsNoFolderValueAndReadsTheFolderAgain() throws {
        let root = try scratch(), cwd = try scratch()
        try "API_KEY=first-value\n".write(to: cwd.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        let url = CloudChatEnv.Ledger.url(root)
        CloudChatEnv.Ledger.record([
            .init(name: "API_KEY", source: .folder(file: ".env")),
            .init(name: "SERVICE_URL", source: .dependency(environment: "env_api", value: "http://api")),
        ], cwd: cwd.path, machine: "vm_1", at: url)
        let stored = try String(contentsOf: url, encoding: .utf8)
        #expect(!stored.contains("first-value"))
        #expect(stored.contains("SERVICE_URL"))

        // The folder's value now, not the one it had at the start.
        try "API_KEY=rotated-value\n".write(to: cwd.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        let values = CloudChatEnv.Ledger.values(machine: "vm_1", at: url)
        #expect(values.map(\.name) == ["SERVICE_URL", "API_KEY"])
        #expect(values.last?.value == "rotated-value")
        #expect(CloudChatEnv.Ledger.values(machine: "vm_other", at: url).isEmpty)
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
}
