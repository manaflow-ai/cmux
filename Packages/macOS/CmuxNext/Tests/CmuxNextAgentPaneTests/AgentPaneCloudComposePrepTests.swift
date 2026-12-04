import Foundation
import Testing
@testable import CmuxNextAgentPane

/// `cloud.prepareCompose`: the compose's Send as it would go now, handed to the App (``AgentPaneModel/onCloudComposePrep``)
/// only for the reservation the pane holds, before its Send, and only for a folder the Send itself could copy.
@Suite
@MainActor
struct AgentPaneCloudComposePrepTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private func folder() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("compose-prep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    /// A pane holding `key`'s reservation (taken with a gesture), whose roots are `roots`.
    private func model(key: String = "k1", roots: [String] = []) async -> (AgentPaneModel, () -> [AgentPaneCloudComposePrep]) {
        let model = AgentPaneModel(host: NoHost())
        var preps: [AgentPaneCloudComposePrep] = []
        model.onCloudReservation = { _ in ["ok": true, "machine": "vm-warm"] }
        model.onCloudComposePrep = { preps.append($0) }
        model.transport.roots = { roots }
        model.transport.gestures.record()
        _ = await model.respond(to: AgentPaneRequest(body: ["method": "cloud.reserve", "params": ["composeKey": key]]))
        return (model, { preps })
    }

    private func prep(_ model: AgentPaneModel, key: String = "k1", _ fields: [String: Any]) async -> [String: Any] {
        var params = fields
        params["composeKey"] = key
        return await model.respond(to: AgentPaneRequest(body: ["method": "cloud.prepareCompose", "params": params]))
    }

    @Test func theTabsOwnFolderIsHandedToTheAppWithTheAgentsNames() async throws {
        let cwd = try folder()
        let (model, preps) = await model(roots: [cwd])
        let reply = await prep(model, ["cwd": cwd, "harness": "claude", "model": "opus", "mode": "default"])
        #expect(reply["ok"] as? Bool == true)
        let handed = try #require(preps().first)
        #expect(handed.composeKey == "k1")
        #expect((handed.harness, handed.model, handed.mode) == ("claude", "opus", "default"))
        #expect(handed.folder.hasSuffix((cwd as NSString).lastPathComponent))
    }

    @Test func aFolderThatIsNeitherPickedNorTheTabsIsNotPrepared() async throws {
        let (model, preps) = await model(roots: [])
        #expect(await prep(model, ["cwd": try folder()])["ok"] as? Bool != true)
        #expect(preps().isEmpty)
    }

    @Test func anotherComposeKeyOrATakenReservationIsNotPrepared() async throws {
        let cwd = try folder()
        let (model, preps) = await model(roots: [cwd])
        #expect(await prep(model, key: "other", ["cwd": cwd])["ok"] as? Bool != true)
        model.markCloudReservationSent("k1")
        #expect(await prep(model, ["cwd": cwd])["ok"] as? Bool != true)
        #expect(preps().isEmpty)
    }

    @Test func thePrepIntentTakesOnlyItsShape() {
        let ok: [String: Any] = ["composeKey": "k", "cwd": "/Users/me/app", "harness": "claude"]
        #expect(AgentPaneCloudReservationRequest(method: "cloud.prepareCompose", params: ok)?.prep?.cwd == "/Users/me/app")
        // Never forwarded to Rust's reservation call: its params keep only the key.
        #expect(AgentPaneCloudReservationRequest(method: "cloud.prepareCompose", params: ok)?.params["cwd"] == nil)
        for bad: [String: Any] in [
            ["composeKey": "k"],
            ["composeKey": "k", "cwd": "rel/app"],
            ["composeKey": "k", "cwd": "github:o/n"],
            ["composeKey": "k", "cwd": "/a", "harness": ""],
            ["composeKey": "k", "cwd": "/a", "model": 4],
            ["composeKey": "k", "cwd": "/a", "machine": "m"],
            ["composeKey": "k", "cwd": "/a", "model": String(repeating: "x", count: 129)],
        ] {
            #expect(AgentPaneCloudReservationRequest(method: "cloud.prepareCompose", params: bad) == nil)
        }
        // A reserve never carries a prep.
        #expect(AgentPaneCloudReservationRequest(method: "cloud.reserve", params: ["composeKey": "k"])?.prep == nil)
    }
}
