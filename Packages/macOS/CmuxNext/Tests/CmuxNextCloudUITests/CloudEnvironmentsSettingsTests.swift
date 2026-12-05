import CmuxNextCloud
import CmuxNextCloudUI
import Foundation
import Testing

/// Settings > Accounts > Cloud Environments: the list, Save, Build and Delete through the app's seams.
/// Build and Delete ask the person natively first; a no sends nothing and is not an error.
@MainActor @Suite(.serialized) struct CloudEnvironmentsSettingsTests {
    @MainActor final class Backend {
        var raw: [Data] = []
        /// The string-only saves; one with variables reads from ``raw``.
        var saved: [[String: String?]] { raw.compactMap { try? JSONDecoder().decode([String: String?].self, from: $0) } }
        var approved: [(op: String, id: String)] = []
        var lists = 0
        var confirms = 0
        var answerYes = true
        var available = true
        var listFailure: CloudAppOpFailure?
        /// What `cloud.environment.set` answers; the secrets written after it, by environment.
        var saveAnswer = Data(#"{"environment": {"id": "env_aaaaaaaaaaaaaaaaaaaaaaaa"}}"#.utf8)
        var secretWrites: [(id: String, secrets: [CloudEnvironmentSecretWrite])] = []
        var secretFailure: (any Error)?
        /// The environments Add created in the composer's store, and that store's refusal.
        var created: [CloudEnvironmentNew] = []
        var createFailure: (any Error)?
        let listJSON = Data("""
        {"environments": [{"id": "env_00000000000000000001", "name": "web", "repo": "octo/paint", "setup_script": "bun install", "status": "failed",
          "env": [{"name": "NODE_ENV", "value": "development"}, {"name": "OPENAI_API_KEY", "secret": "openai"}],
          "last_build": {"state": "failed", "error": {"code": "cloud.environment.build_failed", "message": "setup exited 3"}, "log_tail": "lockfile mismatch"}}]}
        """.utf8)
    }

    private func model(_ b: Backend) -> CloudEnvironmentsSettings {
        CloudEnvironmentsSettings(
            available: { b.available },
            list: {
                b.lists += 1
                if let failure = b.listFailure { throw failure }
                return b.listJSON
            },
            save: { args in b.raw.append(args); return b.saveAnswer },
            approvedCall: { op, id, confirm in
                guard await confirm() else { return false }
                b.approved.append((op, id))
                return true
            },
            confirm: { _, _, _ in b.confirms += 1; return b.answerYes },
            editorStore: CloudEnvironmentEditorStore(
                create: { environment in
                    if let failure = b.createFailure { throw failure }
                    b.created.append(environment)
                    return "env_cccccccccccccccccccccccc"
                },
                writeSecrets: { id, secrets in
                    if let failure = b.secretFailure { throw failure }
                    b.secretWrites.append((id, secrets))
                }))
    }

    @Test func refreshListsEnvironmentsWithTheirLastBuild() async throws {
        let b = Backend()
        let m = model(b)
        _ = await m.run(.init(action: .refresh))
        #expect(m.state.available)
        let row = try #require(m.state.environments.first)
        #expect(row.id == "env_00000000000000000001" && row.status == "failed")
        #expect(row.error == "setup exited 3")
        #expect(row.logTail == "lockfile mismatch")
        #expect(row.env == [.init(name: "NODE_ENV", value: "development"), .init(name: "OPENAI_API_KEY", secret: "openai")])
        // The page reads the row as the model encodes it.
        let page = try JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as? [String: Any]
        #expect(page?["log_tail"] as? String == "lockfile mismatch" && page?["setup_script"] as? String == "bun install")
    }

    @Test func saveSendsOnlyTheGivenFieldsAndAnEmptyRepoClearsIt() async throws {
        let b = Backend()
        let m = model(b)
        #expect(await m.run(.init(action: .save, name: "api", repo: "octo/api", setupScript: "make deps")).error == nil)
        #expect(await m.run(.init(action: .save, id: "env_00000000000000000001", repo: "")).error == nil)
        let created: [String: String?] = ["name": "api", "repo": "octo/api", "setup_script": "make deps"]
        let cleared: [String: String?] = ["environment": "env_00000000000000000001", "repo": String?.none]
        #expect(b.saved.first == created)
        #expect(b.saved.last == cleared)
        #expect(b.lists == 2, "each save reads the list again")
    }

    @Test func saveSendsTheVariablesAsCloudDOTakesThem() async throws {
        let b = Backend()
        let m = model(b)
        let env: [CloudEnvironmentVariable] = [.init(name: "NODE_ENV", value: "development"), .init(name: "OPENAI_API_KEY", secret: "openai")]
        #expect(await m.run(.init(action: .save, id: "env_00000000000000000001", env: env)).error == nil)
        let last = try #require(b.raw.last)
        let sent = try #require(try JSONSerialization.jsonObject(with: last) as? [String: Any])
        #expect(sent["environment"] as? String == "env_00000000000000000001")
        #expect(sent["name"] == nil && sent["repo"] == nil && sent["setup_script"] == nil, "only the edited field")
        let rows = try #require(sent["env"] as? [[String: String]])
        #expect(rows == [["name": "NODE_ENV", "value": "development"], ["name": "OPENAI_API_KEY", "secret": "openai"]])
    }

    @Test func buildAndDeleteAskTheNativeConfirmationFirst() async throws {
        let b = Backend()
        let m = model(b)
        _ = await m.run(.init(action: .refresh))
        #expect(await m.run(.init(action: .build, id: "env_00000000000000000001")).error == nil)
        b.answerYes = false
        #expect(await m.run(.init(action: .delete, id: "env_00000000000000000001")).error == nil, "a declined confirmation is not an error")
        #expect(b.confirms == 2)
        #expect(b.approved.map(\.op) == ["cloud.environment.build"])
    }

    @Test func theClassicCloudPathHasNoEnvironments() async throws {
        let b = Backend()
        b.available = false
        let m = model(b)
        _ = await m.run(.init(action: .refresh))
        #expect(!m.state.available)
        #expect(b.lists == 0, "nothing reaches the app server on the classic path")
        #expect(await m.run(.init(action: .save, name: "x")).error != nil)
    }

    @Test func unsupportedListIsDistinctFromATemporaryFailure() async {
        let b = Backend()
        let m = model(b)
        b.listFailure = CloudAppOpFailure(code: "cmux.cloud.upstream_error", message: "cloud.environment.list is not available yet")
        #expect(await m.run(.init(action: .refresh)).error == nil)
        #expect(m.state.unsupported && !m.state.available)
        #expect(m.state.error == nil)

        b.listFailure = CloudAppOpFailure(code: "cmux.cloud.upstream_error", message: "request timed out")
        #expect(await m.run(.init(action: .refresh)).error != nil)
        #expect(!m.state.unsupported && m.state.available)
    }

    /// cmux#74463: Add creates in the composer's store (the app's `cloud.environment.set` made an environment of the older
    /// store, whose secrets have no hosts, so its secret write was refused); a secret goes to that store with its value
    /// and hosts after the save, never inside `cloud.environment.set`.
    @Test func addCreatesInTheEditorsStoreAndItsSecretsFollow() async throws {
        let b = Backend()
        let m = model(b)
        let secret = CloudEnvironmentSecretWrite(name: "OPENAI_API_KEY", value: "sk-test", hosts: ["api.openai.com"])
        let add = CloudEnvironmentsRun(action: .save, name: "api", repo: "octo/api@main", setupScript: "bun install",
                                       env: [.init(name: "PORT", value: "3000")], secrets: [secret])
        #expect(await m.run(add).error == nil)
        #expect(b.raw.isEmpty, "no cloud.environment.set for an Add")
        let created = try #require(b.created.first)
        #expect(created == CloudEnvironmentNew(add))
        #expect(created.name == "api" && created.setupScript == "bun install")
        #expect(created.repo == "octo/api" && created.ref == "main", "owner/name@branch splits")
        #expect(created.envVars == [.init(name: "PORT", value: "3000")])
        let body = try #require(String(data: JSONEncoder().encode(created), encoding: .utf8))
        #expect(!body.contains("sk-test") && !body.contains("OPENAI_API_KEY"), "no secret in the create: \(body)")
        #expect(b.secretWrites.map(\.id) == ["env_cccccccccccccccccccccccc"], "the created environment's id")
        #expect(b.secretWrites.first?.secrets == [secret])
        #expect(b.lists == 1)
    }

    /// An edit saves through `cloud.environment.set` (by name alone for a stored secret) and writes its secrets to its own id.
    @Test func anEditsSecretsAreWrittenToItsIdAfterTheSave() async throws {
        let b = Backend()
        let m = model(b)
        let kept = CloudEnvironmentVariable(name: "OPENAI_API_KEY", secret: "OPENAI_API_KEY", hosts: ["api.openai.com"])
        let rotated = CloudEnvironmentSecretWrite(name: "OPENAI_API_KEY", value: "sk-new", hosts: ["api.openai.com"])
        #expect(await m.run(.init(action: .save, id: "env_bbbbbbbbbbbbbbbbbbbbbbbb", env: [kept], secrets: [rotated])).error == nil)
        #expect(b.created.isEmpty)
        #expect(b.secretWrites.last?.id == "env_bbbbbbbbbbbbbbbbbbbbbbbb")
        let edit = try #require(try JSONSerialization.jsonObject(with: try #require(b.raw.last)) as? [String: Any])
        #expect(edit["env"] as? [[String: String]] == [["name": "OPENAI_API_KEY", "secret": "OPENAI_API_KEY"]])
        let sent = try #require(String(data: try #require(b.raw.last), encoding: .utf8))
        #expect(!sent.contains("sk-new") && !sent.contains("api.openai.com"), "no value or host in the op: \(sent)")
    }

    /// A refused create is the Add's failure in the store's words; nothing is written after it.
    @Test func aRefusedCreateFailsTheAddWithItsReason() async {
        let b = Backend()
        let m = model(b)
        b.createFailure = CloudAppOpFailure(code: "cloud_environment.invalid", message: "Name must be 1-80 characters.")
        let secret = CloudEnvironmentSecretWrite(name: "K_TOKEN", value: "x", hosts: ["api.example.com"])
        #expect(await m.run(.init(action: .save, name: "x", secrets: [secret])).error == "Name must be 1-80 characters.")
        #expect(b.secretWrites.isEmpty && b.raw.isEmpty)
    }

    /// A refused secret write is the Save's failure, in the store's own words, and the list is read again.
    @Test func aRefusedSecretWriteFailsTheSaveWithItsReason() async {
        let b = Backend()
        let m = model(b)
        b.secretFailure = CloudAppOpFailure(code: "cloud_environment.invalid_secret_route", message: "api..com is not a host")
        let secret = CloudEnvironmentSecretWrite(name: "STRIPE_KEY", value: "x", hosts: ["api..com"])
        let result = await m.run(.init(action: .save, id: "env_bbbbbbbbbbbbbbbbbbbbbbbb", secrets: [secret]))
        #expect(result.error == "api..com is not a host")
        #expect(b.lists == 1)
    }

    /// A server refusal reaches the page as its sentence (the card shows it after its own words).
    @Test func aRefusedSaveAnswersTheServersSentence() async {
        let b = Backend()
        let m = CloudEnvironmentsSettings(
            available: { true }, list: { b.listJSON },
            save: { _ in throw CloudAppOpFailure(code: "cloud.environment.invalid", message: "FOO_TOKEN looks like a key") },
            approvedCall: { _, _, _ in true }, confirm: { _, _, _ in true })
        #expect(await m.run(.init(action: .save, name: "x", env: [.init(name: "FOO_TOKEN", value: "v")])).error == "FOO_TOKEN looks like a key")
    }

    @Test func aListedSecretKeepsItsHosts() async throws {
        let b = Backend()
        let m = model(b)
        let page = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            CloudEnvironmentVariable(name: "K", secret: "K", hosts: ["api.example.com"]))) as? [String: Any]
        #expect(page?["hosts"] as? [String] == ["api.example.com"])
        let decoded = try JSONDecoder().decode(CloudEnvironmentVariable.self, from: Data(#"{"name": "K", "secret": "K", "hosts": ["a.example"]}"#.utf8))
        #expect(decoded.hosts == ["a.example"])
        _ = m
    }

    /// cmux#51731: Settings > Cloud > Default Image rebuilds by itself once its snapshot goes stale (a rebaked base image,
    /// as when the agents a Cloud machine carries change), with no confirmation and once per stale read; another
    /// environment, or a Default Image that is not stale, builds nothing.
    @Test func aStaleDefaultImageRebuildsByItselfOnce() async throws {
        var status = "stale", builds: [String] = [], confirms = 0
        var image: String? = "env_00000000000000000001"
        let m = CloudEnvironmentsSettings(
            available: { true },
            list: { Data(#"{"environments": [{"id": "env_00000000000000000001", "name": "web", "repo": null, "setup_script": "", "status": "\#(status)"}]}"#.utf8) },
            save: { _ in Data("{}".utf8) },
            approvedCall: { op, id, confirm in
                guard await confirm() else { return false }
                builds.append("\(op) \(id)")
                return true
            },
            confirm: { _, _, _ in confirms += 1; return true },
            defaultImage: { image })
        _ = await m.run(.init(action: .refresh))
        #expect(builds == ["cloud.environment.build env_00000000000000000001"] && confirms == 0)
        _ = await m.run(.init(action: .refresh))
        #expect(builds.count == 1, "a snapshot still stale is not built again")
        status = "ready"
        _ = await m.run(.init(action: .refresh))
        status = "stale"
        _ = await m.run(.init(action: .refresh))
        #expect(builds.count == 2, "stale again after a ready read: built again")
        image = "auto"
        status = "ready"; _ = await m.run(.init(action: .refresh)); status = "stale"
        _ = await m.run(.init(action: .refresh))
        #expect(builds.count == 2, "Auto rebuilds nothing")
    }
}
