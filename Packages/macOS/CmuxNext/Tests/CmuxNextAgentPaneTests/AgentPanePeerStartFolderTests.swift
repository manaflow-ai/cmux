import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A new chat on another machine (an ssh peer, `_meta.acpmux.peer`) starts in a folder of that
/// machine: the composer's project picker and the New Tab's location row name one (webviews App.tsx
/// `chooseProject`, newtab `pickMachine`). The relay's folder rule read every `session/new`'s `cwd`
/// from this Mac's disk, so a folder only that machine has was refused (`transport.path_invalid`)
/// before acpmux saw the start, a click or not; and a folder of the same name on this Mac was made
/// canonical here and, on a click, added as a root of this Mac's pane. Now only the folder's shape
/// is checked here, it goes as the page named it, and the peer's acpmux checks it.
@Suite(.serialized)
@MainActor
struct AgentPanePeerStartFolderTests {
    /// A folder no Mac has (a Linux machine's project).
    static let peerOnly = "/home/devbox/projects/api-\(UUID().uuidString)"

    static func start(id: Int = 7, cwd: Any? = nil, peer: String? = "devbox", extra: [String: Any] = [:]) throws -> String {
        var acpmux: [String: Any] = ["harness": "claude"]
        if let peer { acpmux["peer"] = peer }
        var params: [String: Any] = ["mcpServers": [], "_meta": ["acpmux": acpmux]]
        if let cwd { params["cwd"] = cwd }
        params.merge(extra) { $1 }
        let frame: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": "session/new", "params": params]
        return String(decoding: try JSONSerialization.data(withJSONObject: frame, options: [.withoutEscapingSlashes]), as: UTF8.self)
    }

    static func params(_ text: String) -> [String: Any]? {
        ((try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any])?["params"] as? [String: Any]
    }

    static func trust(id: Int = 9, cwd: Any, peer: String? = "devbox", level: String? = nil) throws -> String {
        var params: [String: Any] = ["cwd": cwd]
        if let peer { params["peer"] = peer }
        if let level { params["level"] = level }
        let method = level == nil ? "acp.trust.get" : "acp.trust.set"
        let frame: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        return String(decoding: try JSONSerialization.data(withJSONObject: frame, options: [.withoutEscapingSlashes]), as: UTF8.self)
    }

    /// A folder on this Mac, removed by the caller.
    static func macFolder(_ name: String) throws -> String {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("\(name)-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        return try #require(AgentPanePathPolicy.canonical(folder))
    }

    @Test func aFolderOnlyThePeerHasGoesAsNamed() throws {
        let root = try Self.macFolder("peer-start-root")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let scope = AgentPanePathPolicy.Scope(roots: [root], fillCwd: root, workspaceID: "0f8a2c1e-5b3d-4e6f-9a7b-1c2d3e4f5a6b")
        // `/tmp` is a link on this Mac, and the peer's own `/tmp` is not this Mac's: no rewrite.
        for cwd in [Self.peerOnly, "/tmp", "/srv/a b/ü", "/" + String(repeating: "x", count: AgentPanePathPolicy.peerFolderMaxBytes - 1)] {
            guard case .success(let checked) = AgentPanePathPolicy.checkNow(try Self.start(cwd: cwd), scope: scope) else {
                Issue.record("the start on another machine was refused: \(cwd.prefix(60))")
                continue
            }
            let params = try #require(Self.params(checked.text))
            #expect(params["cwd"] as? String == cwd)
            #expect(checked.gestureRootsUsed.isEmpty)
            let acpmux = (params["_meta"] as? [String: Any])?["acpmux"] as? [String: Any]
            #expect(acpmux?["peer"] as? String == "devbox")
            #expect(acpmux?["workspaceId"] == nil, "a peer's workspaces are not this Mac's")
        }
        // The same folder for a chat on this Mac is still refused (not on this disk).
        for peer in [nil, ""] as [String?] {
            guard case .failure(let refusal) = AgentPanePathPolicy.checkNow(try Self.start(cwd: Self.peerOnly, peer: peer), scope: scope) else {
                Issue.record("a local start in a folder this Mac lacks passed")
                continue
            }
            #expect(refusal.error == .pathInvalid)
        }
    }

    @Test func aFolderOfTheSameNameOnThisMacIsNotOffered() throws {
        let root = try Self.macFolder("peer-start-root")
        let outside = try Self.macFolder("peer-start-outside")
        defer {
            try? FileManager.default.removeItem(atPath: root)
            try? FileManager.default.removeItem(atPath: outside)
        }
        let scope = AgentPanePathPolicy.Scope(roots: [root], gestureRoots: [outside])
        // A start on the peer: no refusal that would have a click add this Mac's folder as a root,
        // and no gesture root of this Mac's spent.
        guard case .success(let checked) = AgentPanePathPolicy.checkNow(try Self.start(cwd: outside), scope: scope) else {
            Issue.record("the start on another machine was refused")
            return
        }
        #expect(checked.gestureRootsUsed.isEmpty)
        #expect(Self.params(checked.text)?["cwd"] as? String == outside)
        // On this Mac it stays a folder the person picks (a gesture root).
        guard case .success(let local) = AgentPanePathPolicy.checkNow(try Self.start(cwd: outside, peer: nil), scope: scope) else {
            Issue.record("refused")
            return
        }
        #expect(local.gestureRootsUsed == [outside])
    }

    @Test func aPeerFolderMustBeOneAbsolutePath() throws {
        let scope = AgentPanePathPolicy.Scope(roots: [])
        let refused: [Any] = ["", "relative/dir", "~/src", "./x", "/a\u{0}b",
                              "/" + String(repeating: "x", count: AgentPanePathPolicy.peerFolderMaxBytes),
                              NSNull(), 1, true, ["/a"], ["path": "/a"]]
        for cwd in refused {
            guard case .failure(let refusal) = AgentPanePathPolicy.checkNow(try Self.start(cwd: cwd), scope: scope) else {
                Issue.record("passed: \(String(describing: cwd).prefix(60))")
                continue
            }
            #expect(refusal.error == .pathInvalid)
            #expect(refusal.requestID == "7")
        }
        // Only the start's own folder is the peer's: a folder anywhere else in it is still this Mac's.
        let server: [String: Any] = ["name": "x", "command": "/bin/echo", "args": [], "env": [], "cwd": Self.peerOnly]
        guard case .failure(let nested) = AgentPanePathPolicy.checkNow(try Self.start(cwd: Self.peerOnly, extra: ["mcpServers": [server]]),
                                                                    scope: scope) else {
            Issue.record("a nested folder skipped this Mac's check")
            return
        }
        #expect(nested.error == .pathInvalid)
    }

    @Test func peerTrustChecksOnlyShapeAndLocalTrustStillCanonicalizes() throws {
        let scope = AgentPanePathPolicy.Scope(roots: [])
        let peer = try Self.trust(cwd: Self.peerOnly)
        guard case .success(let checked) = AgentPanePathPolicy.checkNow(peer, scope: scope) else {
            Issue.record("a valid peer trust folder was refused")
            return
        }
        #expect(Self.params(checked.text)?["cwd"] as? String == Self.peerOnly)
        #expect(Self.params(checked.text)?["peer"] as? String == "devbox")

        for cwd in ["", "relative/project", "~/project", "/a\u{0}b",
                    "/" + String(repeating: "x", count: AgentPanePathPolicy.peerFolderMaxBytes)] {
            guard case .failure(let refusal) = AgentPanePathPolicy.checkNow(try Self.trust(cwd: cwd), scope: scope) else {
                Issue.record("malformed peer trust cwd passed: \(cwd.prefix(30))")
                continue
            }
            #expect(refusal.error == .pathInvalid)
        }

        let localFolder = try Self.macFolder("trust-local")
        defer { try? FileManager.default.removeItem(atPath: localFolder) }
        guard case .success(let local) = AgentPanePathPolicy.checkNow(try Self.trust(cwd: localFolder, peer: nil),
                                                                    scope: AgentPanePathPolicy.Scope(roots: [localFolder])) else {
            Issue.record("a local trust folder was refused")
            return
        }
        #expect(Self.params(local.text)?["cwd"] as? String == localFolder)
    }

}
