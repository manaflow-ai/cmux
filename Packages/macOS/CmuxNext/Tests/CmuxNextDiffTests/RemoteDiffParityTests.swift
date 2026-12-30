import CmuxNextAgentGit
import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing
@testable import CmuxNextDiff

@MainActor
@Suite(.serialized)
struct RemoteDiffParityTests {
    static let repository = "/home/cmux/project"
    static let machine = "dev-vm"

    final class RemoteMachineGit: DiffGitRunning {
        var branchesReply: JSONValue = [:]
        var branchesFailure: AgentPaneGitFailure?
        var writeReply: JSONValue = ["commit": "abc1234"]
        var writeFailure: AgentPaneGitFailure?
        var diffReply: JSONValue = ["files": []]
        var diffCalls: [(String, AgentPaneGitScope, AgentPaneGitDiffOptions)] = []
        var branchRequests: [(String, Int?)] = []
        var writes: [(AgentPaneGitWrite, String)] = []
        var stages: [AgentPaneGitStage] = []

        var isRemote: Bool { true }

        func status(_ repository: String) async throws(AgentPaneGitFailure) -> JSONValue {
            ["root": .string(repository), "branch": "feat/remote"]
        }

        func branches(_ repository: String, limit: Int?) async throws(AgentPaneGitFailure) -> JSONValue {
            branchRequests.append((repository, limit))
            if let branchesFailure { throw branchesFailure }
            return branchesReply
        }

        func diff(_ repository: String, scope: AgentPaneGitScope, includePatch: Bool) async throws(AgentPaneGitFailure) -> JSONValue {
            diffCalls.append((repository, scope, AgentPaneGitDiffOptions()))
            return diffReply
        }

        func diff(_ repository: String, scope: AgentPaneGitScope, includePatch: Bool,
                  options: AgentPaneGitDiffOptions) async throws(AgentPaneGitFailure) -> JSONValue {
            diffCalls.append((repository, scope, options))
            return diffReply
        }

        func write(_ request: AgentPaneGitWrite, in repository: String) async throws(AgentPaneGitFailure) -> JSONValue {
            writes.append((request, repository))
            if let writeFailure { throw writeFailure }
            return writeReply
        }

        func stage(_ request: AgentPaneGitStage, in repository: String) async -> String? {
            stages.append(request)
            return nil
        }
    }

    private static func makeGrant() throws -> (DiffSessionGrant, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "remote-diff-parity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (try DiffSessionGrant.create(root: root, repository: repository), root)
    }

    private static func call(_ provider: DiffPageProvider, _ op: String, _ params: JSONValue = [:],
                             gesture: TimeInterval? = nil) async throws -> JSONValue {
        let context = gesture.map { PageCallContext(page: "cmux.diff", userGesture: true, gestureEvent: $0) }
            ?? PageCallContext(page: "cmux.diff")
        return try await provider.call(op, params: params, context: context)
    }

    @Test func branchListFormatsSuggestedLocalRemoteAndManualSelection() {
        let payload: JSONValue = [
            "root": "/home/cmux/project",
            "detached": false,
            "current": "feat/remote",
            "truncated": true,
            "suggested_bases": [
                ["name": "origin/main", "ref": "refs/remotes/origin/main", "reason": "default"],
                ["name": "main", "ref": "refs/heads/main", "reason": "upstream"],
            ],
            "branches": [
                ["name": "feat/remote", "ref": "refs/heads/feat/remote", "kind": "local", "commit": "111", "current": true, "upstream": "origin/feat/remote"],
                ["name": "main", "ref": "refs/heads/main", "kind": "local", "commit": "222", "current": false, "upstream": "origin/main"],
                ["name": "origin/main", "ref": "refs/remotes/origin/main", "kind": "remote", "commit": "222", "current": false],
            ],
        ]
        let result = DiffRemoteBranchesEngine().branchList(from: payload, selectedBase: "  release/v2 ")
        #expect(result["type"]?.stringValue == "branches")
        #expect(result["value"]?["truncated"]?.boolValue == true)
        let groups = result["value"]?["groups"]?.arrayValue ?? []
        #expect(groups.map { $0["id"]?.stringValue } == ["suggested", "branches", "remotes"])

        let suggested = groups[0]["rows"]?.arrayValue ?? []
        #expect(suggested.map { $0["ref"]?.stringValue } == ["release/v2", "origin/main", "main"])
        #expect(suggested[0]["reason"]?.stringValue == "manual")
        #expect(suggested[0]["confidence"]?.stringValue == "high")
        #expect(suggested[0]["current"]?.boolValue == true)
        #expect(suggested[1]["reason"]?.stringValue == "default")
        #expect(suggested[1]["confidence"]?.stringValue == "low")

        let local = groups[1]["rows"]?.arrayValue ?? []
        #expect(local.map { $0["ref"]?.stringValue } == ["feat/remote", "main"])
        #expect(local[0]["reason"]?.stringValue == "head")
        #expect(local[0]["secondary"] == nil)
        #expect(local[1]["secondary"]?.stringValue == "origin/main")

        let remote = groups[2]["rows"]?.arrayValue ?? []
        #expect(remote.map { $0["ref"]?.stringValue } == ["origin/main"])
    }

    @Test func remoteBranchListReadsSessionHostAndFallsBackOnUnsupported() async throws {
        let (grant, root) = try Self.makeGrant()
        defer { grant.remove(); try? FileManager.default.removeItem(at: root) }
        let git = RemoteMachineGit()
        git.branchesReply = [
            "suggested_bases": [["name": "origin/main", "ref": "refs/remotes/origin/main", "reason": "default"]],
            "branches": [["name": "main", "ref": "refs/heads/main", "kind": "local", "commit": "abc", "current": false]],
            "truncated": false,
        ]
        let provider = DiffPageProvider(ready: Task { DiffTabReady(grant: grant, config: [:]) }, sidecar: nil, languages: nil,
                                        git: git, machine: Self.machine)
        let listed = try await Self.call(provider, "cmux.diff.branchList", ["selectedBase": "origin/main"])
        #expect(git.branchRequests.count == 1)
        #expect(git.branchRequests.first?.0 == Self.repository)
        #expect(git.branchRequests.first?.1 == DiffRemoteBranchesEngine.defaultLimit)
        let groups = listed["value"]?["groups"]?.arrayValue ?? []
        #expect(groups.map { $0["id"]?.stringValue } == ["suggested", "branches"])
        #expect(groups[0]["rows"]?.arrayValue?.first?["current"]?.boolValue == true)
        #expect(listed["value"]?["truncated"] == nil)

        // An older host without `git.branches` degrades cleanly to empty groups.
        git.branchesFailure = .unsupported
        let fallback = try await Self.call(provider, "cmux.diff.branchList")
        #expect(fallback["value"]?["groups"]?.arrayValue?.isEmpty == true)

        // An offline machine surfaces machine_offline with its name.
        git.branchesFailure = .notConnected
        do {
            _ = try await Self.call(provider, "cmux.diff.branchList")
            Issue.record("offline branchList should fail")
        } catch let error as PageError {
            #expect(error.code == "cmux.diff.machine_offline")
            #expect(error.message.contains(Self.machine))
            #expect(error.retryable)
        }
        await provider.close()
    }

    @Test func remoteDiffSupportsCommitAndPushWithGestureWhileKeepingStageAndRevertBlocked() async throws {
        let (grant, root) = try Self.makeGrant()
        defer { grant.remove(); try? FileManager.default.removeItem(at: root) }
        let git = RemoteMachineGit()
        let provider = DiffPageProvider(ready: Task { DiffTabReady(grant: grant, config: [:]) }, sidecar: nil, languages: nil,
                                        git: git, machine: Self.machine)
        let config = try await Self.call(provider, "cmux.diff.config")
        let ops = Set(config["ops"]?.arrayValue?.compactMap { $0.stringValue } ?? [])
        #expect(ops.contains("cmux.diff.git.commit"))
        #expect(ops.contains("cmux.diff.git.push"))
        #expect(!ops.contains("cmux.diff.git.stage"))
        #expect(!ops.contains("cmux.diff.git.unstage"))
        #expect(!ops.contains("cmux.diff.git.discard"))

        // Gesture is still required for remote commit/push.
        do {
            _ = try await Self.call(provider, "cmux.diff.git.commit", [
                "message": "remote commit",
                "idempotency_key": .string(UUID().uuidString),
            ])
            Issue.record("commit without gesture should fail")
        } catch let error as PageError {
            #expect(error.code == "transport.gesture_required")
        }

        // Valid remote commit overrides page-supplied cwd/path with the tab grant repository.
        let commitKey = UUID().uuidString
        let committed = try await Self.call(provider, "cmux.diff.git.commit", [
            "message": "ship remote parity",
            "all": true,
            "cwd": "/etc",
            "idempotency_key": .string(commitKey),
        ], gesture: 1)
        #expect(committed["commit"]?.stringValue == "abc1234")
        #expect(git.writes.count == 1)
        #expect(git.writes[0].1 == Self.repository)
        #expect(git.writes[0].0.operation == "git.commit")
        #expect(git.writes[0].0.key == commitKey)

        // Valid remote push routes through the remote link.
        let pushKey = UUID().uuidString
        _ = try await Self.call(provider, "cmux.diff.git.push", [
            "set_upstream": true,
            "idempotency_key": .string(pushKey),
        ], gesture: 2)
        #expect(git.writes.count == 2)
        #expect(git.writes[1].0.operation == "git.push")
        #expect(git.writes[1].1 == Self.repository)

        // Offline remote push surfaces machine_offline with machine name.
        git.writeFailure = .notConnected
        do {
            _ = try await Self.call(provider, "cmux.diff.git.push", ["idempotency_key": .string(UUID().uuidString)], gesture: 3)
            Issue.record("offline push should fail")
        } catch let error as PageError {
            #expect(error.code == "cmux.diff.machine_offline")
            #expect(error.message.contains(Self.machine))
        }

        // Stage and revert remain refused on remote (no local git fallback).
        for blocked in ["cmux.diff.git.stage", "cmux.diff.git.unstage", "cmux.diff.git.discard"] {
            do {
                _ = try await Self.call(provider, blocked, ["paths": ["a.txt"], "scope": "unstaged"], gesture: 4)
                Issue.record("\(blocked) should stay refused on remote")
            } catch let error as PageError {
                #expect(error.code == "remoteUnsupported")
            }
        }
        #expect(git.stages.isEmpty)
        await provider.close()
    }

    @Test func remoteBranchChangeForwardsSelectedBaseToDiffAndFileContents() async throws {
        #expect(AgentPaneGitRequest.branches(cwd: Self.repository, limit: 100).requiredCapability == "git-branches-v1")
        let (grant, root) = try Self.makeGrant()
        defer { grant.remove(); try? FileManager.default.removeItem(at: root) }
        let git = RemoteMachineGit()
        git.diffReply = ["files": [[
            "path": "src/a.ts",
            "status": "modified",
            "patch": "@@ -1,1 +1,1 @@\n-old\n+new\n",
        ]]]
        let provider = DiffPageProvider(ready: Task { DiffTabReady(grant: grant, config: [:]) }, sidecar: nil, languages: nil,
                                        git: git, machine: Self.machine)
        let changed = try await Self.call(provider, "cmux.diff.branchChange", ["baseRef": "release/v2"])
        let sessionID = try #require(changed["value"]?["sessionId"]?.stringValue)
        #expect(git.diffCalls.count == 1)
        #expect(git.diffCalls[0].1 == .branch)
        #expect(git.diffCalls[0].2.base == "release/v2")

        _ = try await Self.call(provider, "cmux.diff.fileContents", ["sessionId": .string(sessionID), "path": "src/a.ts"])
        #expect(git.diffCalls.count == 2)
        #expect(git.diffCalls[1].1 == .branch)
        #expect(git.diffCalls[1].2.base == "release/v2")
        #expect(git.diffCalls[1].2.paths == ["src/a.ts"])
        await provider.close()
    }
}
