import Foundation
import Testing
@testable import CmuxNextAgentPane

struct AgentPaneCloudFolderEnvTests {
    private func folder(_ files: [String: String]) throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("folder-env-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for (name, text) in files { try text.write(to: url.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        return url.path
    }

    @Test func parsesDotenvForms() {
        let text = """
        # comment
        export API_KEY=abc123
        PLAIN = spaced value # trailing comment
        SINGLE='lit ${X} #kept'
        DOUBLE="a\\nb \\"q\\""
        MULTI="line1
        line2"
        1BAD=x
        not a line
        """
        let pairs = Dictionary(uniqueKeysWithValues: AgentPaneCloudFolderEnv.parse(text).map { ($0.name, $0.value) })
        #expect(pairs["API_KEY"] == "abc123")
        #expect(pairs["PLAIN"] == "spaced value")
        #expect(pairs["SINGLE"] == "lit ${X} #kept")
        #expect(pairs["DOUBLE"] == "a\nb \"q\"")
        #expect(pairs["MULTI"] == "line1\nline2")
        #expect(pairs["1BAD"] == nil)
        #expect(pairs.count == 5)
    }

    @Test func looksSecretByName() {
        #expect(AgentPaneCloudFolderEnv.looksSecret("STRIPE_SECRET_KEY"))
        #expect(AgentPaneCloudFolderEnv.looksSecret("GITHUB_TOKEN"))
        #expect(AgentPaneCloudFolderEnv.looksSecret("DATABASE_URL"))
        #expect(!AgentPaneCloudFolderEnv.looksSecret("PORT"))
        #expect(!AgentPaneCloudFolderEnv.looksSecret("PUBLIC_SITE_URL"))
    }

    @Test func entriesAreNamesOnlyAndLocalWins() async throws {
        let cwd = try folder([".env": "PORT=3000\nAPI_KEY=one\n", ".env.local": "API_KEY=two\nDEBUG=1\n"])
        let found = try #require(AgentPaneCloudFolderEnv.entries(in: cwd))
        #expect(found.files == [".env", ".env.local"])
        #expect(found.entries.map(\.name) == ["PORT", "API_KEY", "DEBUG"])
        #expect(found.entries.first { $0.name == "API_KEY" }?.file == ".env.local")
        #expect(found.entries.first { $0.name == "API_KEY" }?.secret == true)
        // The page's answer never holds a value.
        let reply = try await #require(AgentPaneCloudFolderEnvRequest(method: "cloud.folderEnv.read", params: ["cwd": cwd])).reply()
        let text = String(describing: reply)
        #expect(!text.contains("two") && !text.contains("3000"))
        #expect(AgentPaneCloudFolderEnv.values(in: cwd, names: ["API_KEY", "MISSING"]).map(\.value) == ["two"])
    }

    @Test func requestRefusesRelativeAndMissingFolders() async throws {
        #expect(AgentPaneCloudFolderEnvRequest(method: "cloud.folderEnv.read", params: ["cwd": "relative"]) == nil)
        let missing = try #require(AgentPaneCloudFolderEnvRequest(method: "cloud.folderEnv.read", params: ["cwd": "/nonexistent-\(UUID().uuidString)"]))
        #expect(await missing.reply()["ok"] as? Bool == false)
        #expect(AgentPaneRequest(body: ["method": "cloud.folderEnv.read", "params": ["cwd": "/tmp"]]).description == "cloudFolderEnv")
    }

    @Test func startEntriesRefuseFolderValuesAndBadRefs() {
        let vars = AgentPaneCloudEnvVar.decode([
            ["name": "API_KEY", "scope": "folder", "secretRef": "folder:.env.local#API_KEY"],
            ["name": "LEAK", "scope": "folder", "secretRef": "folder:.env#LEAK", "value": "plain"],
            ["name": "OTHER", "scope": "folder", "secretRef": "folder:../secrets#OTHER"],
            ["name": "MISMATCH", "scope": "folder", "secretRef": "folder:.env#NOPE"],
            ["name": "SERVICE_URL", "scope": "dependency", "value": "http://api", "secretRef": "env:env_1"],
            ["name": "BAD", "scope": "dependency", "value": "a\nb"],
        ])
        #expect(vars == [
            AgentPaneCloudEnvVar(name: "API_KEY", source: .folder(file: ".env.local")),
            AgentPaneCloudEnvVar(name: "SERVICE_URL", source: .dependency(environment: "env_1", value: "http://api")),
        ])
    }

    @Test func folderValueWinsOverDependency() throws {
        let cwd = try folder([".env": "SHARED=folder\nONLY=f\n"])
        let values = AgentPaneCloudEnvVar.values([
            .init(name: "SHARED", source: .dependency(environment: nil, value: "dep")),
            .init(name: "DEP", source: .dependency(environment: nil, value: "d")),
            .init(name: "SHARED", source: .folder(file: ".env")),
            .init(name: "GONE", source: .folder(file: ".env")),
        ], cwd: cwd)
        #expect(values.map(\.name) == ["SHARED", "DEP"])
        #expect(values.first?.value == "folder")
    }
}
