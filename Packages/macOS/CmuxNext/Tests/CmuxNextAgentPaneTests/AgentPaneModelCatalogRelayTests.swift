import Foundation
import Testing
@testable import CmuxNextAgentPane

/// The model picker's catalog at the relay boundary (the page's frames into ``AgentPaneTransport``, out to
/// acpmux). direct.ts `modelCatalog` sends `catalog.refresh {}` then `catalog.get {}` (ef3e54313f7), but the
/// allow-list never listed them, so every read came back `transport.method_refused` and the picker never
/// learned a model the feed lists. Both go out with no params and no gesture; a param is still refused.
@Suite(.serialized)
@MainActor
struct AgentPaneModelCatalogRelayTests {
    static func frame(id: Int, method: String, params: String = "{}") -> String {
        #"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":\#(params)}"#
    }

    @Test(arguments: ["catalog.get", "catalog.refresh"])
    func theCatalogReadsReachAcpmux(_ method: String) async throws {
        let server = AcpmuxStandInServer()
        try await server.start()
        defer { server.stop() }
        let inbox = AgentPaneRelayedAllowTests.PageInbox()
        let transport = AgentPaneTransport()
        transport.deliver = { event, done in inbox.deliver(event.frames); done() }
        let id = try await transport.open(AcpmuxConnection(url: server.url, dashboardToken: "t", localAppToken: nil))
        #expect(await transport.send(connection: id, frames: [#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{}}"#]) == nil)
        let sent = { server.peers.first?.frames.filter { $0.contains(#""method":"\#(method)""#) } ?? [] }

        #expect(await transport.send(connection: id, frames: [Self.frame(id: 2, method: method, params: #"{"url":"https://x"}"#)]) == nil,
                "a param this app does not know is dropped, not refused (P0)")
        _ = await inbox.frame(containing: #""id":2"#)
        #expect(sent().count == 1 && sent().allSatisfy { !$0.contains("https://x") },
                "a refused frame or a dropped param reached acpmux: \(sent())")

        #expect(await transport.send(connection: id, frames: [Self.frame(id: 3, method: method)]) == nil)
        _ = await inbox.frame(containing: #""id":3"#)
        #expect(sent().count == 2, "\(sent())")
    }

    /// New Tab changes the family default without a chat id. Exercise the actual linked Rust
    /// check_frame entry point, not just the Swift allowlist generated from the source tree.
    @Test(.timeLimit(.minutes(1)), arguments: [#""setup-token""#, "null"])
    func familyDefaultSwitchReachesAcpmux(_ route: String) async throws {
        let server = AcpmuxStandInServer()
        try await server.start()
        defer { server.stop() }
        let inbox = AgentPaneRelayedAllowTests.PageInbox()
        let transport = AgentPaneTransport()
        transport.deliver = { event, done in inbox.deliver(event.frames); done() }
        let id = try await transport.open(AcpmuxConnection(url: server.url, dashboardToken: "t", localAppToken: nil))
        #expect(await transport.send(connection: id, frames: [#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{}}"#]) == nil)
        let method = "_acpmux/route/default.set"
        let params = #"{"scope":"family:claude","routeId":\#(route)}"#
        let failure = await transport.send(connection: id, frames: [Self.frame(id: 2, method: method, params: params)])
        #expect(failure == nil, "The linked pane policy refused a supported New Tab account switch")
        guard failure == nil else { return }
        let reply = await inbox.frame(containing: #""id":2"#)
        let replyObject = try #require(try JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
        #expect(replyObject["error"] == nil)
        let sent = (server.peers.first?.frames ?? []).compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }.filter { $0["method"] as? String == method }
        #expect(sent.count == 1)
        let forwarded = try #require(sent.first?["params"] as? [String: Any])
        #expect(forwarded["scope"] as? String == "family:claude")
        if route == "null" {
            #expect(forwarded["routeId"] is NSNull)
        } else {
            #expect(forwarded["routeId"] as? String == "setup-token")
        }
    }

    @Test(arguments: ["catalog.get", "catalog.refresh"])
    func theCatalogReadsAreListedAndNeedNoGesture(_ method: String) {
        #expect(AcpmuxPaneMethods.requests.contains(method))
        #expect(!AcpmuxPaneMethods.needsGesture(Self.frame(id: 1, method: method), options: AcpmuxPermissionOptions()))
    }
}
