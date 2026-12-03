import Foundation
import Testing
@testable import CmuxMobileLive

/// The whole `list-workspaces` tree read as pages (2026-12-02): a Mac with 295 workspaces answered
/// one 1.3 MB line the phone's 15 s deadline cut over a relay, so the Workspaces list stayed on
/// the first window, which held only the 9 pinned rows.
@Suite struct WholeListPagesTests {
    /// A daemon of `count` workspaces that pages `perPage` rows at a time, as `list-workspaces-page-v1`.
    final class FakeDaemon: @unchecked Sendable {
        var count: Int
        let perPage: Int
        var revision = 7
        var requests: [[String: Any]] = []
        /// Runs before each page past the first is answered.
        var beforePage: ((FakeDaemon, Int) -> Void)?

        init(count: Int, perPage: Int) {
            self.count = count
            self.perPage = perPage
        }

        func row(_ i: Int) -> [String: Any] {
            ["id": i, "key": "k\(i)", "name": "ws \(i)", "pinned": i < 3, "screens": [] as [Any]]
        }

        func answer(_ json: Data) -> Data {
            let params = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
            requests.append(params)
            var data: [String: Any] = ["registry_id": "reg", "generation": "gen", "workspace_revision": revision,
                                       "groups": [] as [Any]]
            guard let limit = params["limit"] as? Int else {
                data["workspaces"] = (0..<count).map(row)
                data["tree_revision"] = "whole"
                return Self.line(data)
            }
            let after = params["after"] as? Int ?? 0
            if after > 0 { beforePage?(self, after) }
            let end = min(count, after + min(limit, perPage))
            data["workspaces"] = (after..<end).map(row)
            data["total"] = count
            if end < count { data["next"] = end }
            return Self.line(data)
        }

        static func line(_ data: [String: Any]) -> Data {
            try! JSONSerialization.data(withJSONObject: ["ok": true, "data": data])
        }
    }

    static func json(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    static func rows(_ reply: Data) -> [[String: Any]] {
        let object = try! JSONSerialization.jsonObject(with: reply) as! [String: Any]
        return (object["data"] as! [String: Any])["workspaces"] as! [[String: Any]]
    }

    static func data(_ reply: Data) -> [String: Any] {
        (try! JSONSerialization.jsonObject(with: reply) as! [String: Any])["data"] as! [String: Any]
    }

    @Test func readsEveryPageIntoOneTree() async throws {
        let daemon = FakeDaemon(count: 295, perPage: 9)
        let reply = try await WorkspaceSync.wholeList(params: Self.json(["known": [String: Any]()]), pages: true) { daemon.answer($0) }
        let rows = Self.rows(reply)
        #expect(rows.count == 295)
        #expect(rows.map { $0["key"] as? String } == (0..<295).map { "k\($0)" })
        // Every page is small: the first carries `known`, the rest page from `next`.
        #expect(daemon.requests.count == 33)
        #expect(daemon.requests.first?["known"] != nil)
        #expect(daemon.requests.dropFirst().allSatisfy { $0["known"] == nil && $0["after"] != nil })
        // A joined tree is whole, with no page fields and no revision to send back as `known`.
        let data = Self.data(reply)
        #expect(data["next"] == nil && data["total"] == nil && data["tree_revision"] == nil)
        #expect(data["registry_id"] as? String == "reg")
        #expect(ListFirstWindow.isPartial(reply) == false)
        // The projection reads it as a whole tree.
        let tree = try DaemonTree(reply: reply, macID: "mac")
        #expect(tree.workspaces.count == 295)
    }

    @Test func aSmallTreeIsOnePage() async throws {
        let daemon = FakeDaemon(count: 5, perPage: 9)
        let reply = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true) { daemon.answer($0) }
        #expect(Self.rows(reply).count == 5)
        #expect(daemon.requests.count == 1)
    }

    @Test func withoutPagesItIsTheOneRequest() async throws {
        let daemon = FakeDaemon(count: 295, perPage: 9)
        let reply = try await WorkspaceSync.wholeList(params: Self.json(["known": [String: Any]()]), pages: false) { daemon.answer($0) }
        #expect(Self.rows(reply).count == 295)
        #expect(daemon.requests.count == 1)
        #expect(daemon.requests[0]["limit"] == nil)
        #expect(Self.data(reply)["tree_revision"] as? String == "whole")
    }

    @Test func unchangedAndErrorsComeBackAsSent() async throws {
        let unchanged = FakeDaemon.line(["unchanged": true, "workspaces": [] as [Any], "tree_revision": "t"])
        let reply = try await WorkspaceSync.wholeList(params: Self.json(["known": ["tree_revision": "t"]]), pages: true) { _ in unchanged }
        #expect(WorkspaceSync.isUnchanged(reply))
        let error = try! JSONSerialization.data(withJSONObject: ["ok": false, "error": "nope"])
        #expect(try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true) { _ in error } == error)
    }

    @Test func readsAgainWhenWorkspacesChangeMidway() async throws {
        let daemon = FakeDaemon(count: 30, perPage: 10)
        var changed = false
        daemon.beforePage = { daemon, after in
            guard !changed, after == 20 else { return }
            changed = true
            daemon.count = 31
            daemon.revision += 1
        }
        let reply = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true) { daemon.answer($0) }
        #expect(Self.rows(reply).count == 31)
        #expect(daemon.requests.filter { $0["after"] == nil }.count == 2)
    }

    @Test func aPageThatDoesNotAdvanceFails() async throws {
        let stuck = FakeDaemon.line(["workspaces": [["key": "a"]], "next": 0, "total": 2])
        await #expect(throws: DaemonReplyError.self) {
            _ = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true) { _ in stuck }
        }
    }
}
