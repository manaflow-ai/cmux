public import CmuxNextAgentGit
public import CmuxNextPageContract
import Foundation

/// Converts a remote session host's `git.branches` payload into the diff viewer's
/// `BranchListResult` shape (matching `Native/DiffSidecar/src/git_refs.rs::branch_list`).
public nonisolated struct DiffRemoteBranchesEngine: Sendable {
    /// Branches one remote picker load asks for, matching `Native/DiffSidecar/src/git_refs.rs`.
    public static let defaultLimit = 1000

    public init() {}

    /// Builds `{"type": "branches", "value": {"groups": [...], "truncated"?: true}}`
    /// from `git.branches` output and the picker's current `selectedBase`.
    public func branchList(from payload: JSONValue, selectedBase: String?) -> JSONValue {
        let trimmed = selectedBase?.trimmingCharacters(in: .whitespacesAndNewlines)
        let selected = (trimmed?.isEmpty == false) ? trimmed : nil
        let bases = payload["suggested_bases"]?.arrayValue ?? []
        let branches = payload["branches"]?.arrayValue ?? []

        var suggestedRows: [JSONValue] = []
        if let selected, !bases.contains(where: { $0["name"]?.stringValue == selected }) {
            suggestedRows.append([
                "ref": .string(selected),
                "label": .string(selected),
                "reason": "manual",
                "confidence": "high",
                "current": true,
            ])
        }
        for base in bases {
            guard let name = base["name"]?.stringValue, !name.isEmpty else { continue }
            var row: [String: JSONValue] = [
                "ref": .string(name),
                "label": .string(name),
                "confidence": "low",
            ]
            if let reason = base["reason"]?.stringValue, !reason.isEmpty {
                row["reason"] = .string(reason)
            }
            if selected == name {
                row["current"] = true
            }
            suggestedRows.append(.object(row))
        }

        let localRows = Self.branchRows(branches, kind: "local", selected: selected)
        let remoteRows = Self.branchRows(branches, kind: "remote", selected: selected)

        var groups: [JSONValue] = []
        if !suggestedRows.isEmpty {
            groups.append(["id": "suggested", "label": "Suggested", "rows": .array(suggestedRows)])
        }
        if !localRows.isEmpty {
            groups.append(["id": "branches", "label": "Local", "rows": .array(localRows)])
        }
        if !remoteRows.isEmpty {
            groups.append(["id": "remotes", "label": "Remote", "rows": .array(remoteRows)])
        }

        var value: [String: JSONValue] = ["groups": .array(groups)]
        if payload["truncated"]?.boolValue == true {
            value["truncated"] = true
        }
        return ["type": "branches", "value": .object(value)]
    }

    private static func branchRows(_ branches: [JSONValue], kind: String, selected: String?) -> [JSONValue] {
        branches.compactMap { branch -> JSONValue? in
            guard branch["kind"]?.stringValue == kind,
                  let name = branch["name"]?.stringValue, !name.isEmpty else { return nil }
            let isHead = branch["current"]?.boolValue == true
            var row: [String: JSONValue] = [
                "ref": .string(name),
                "label": .string(name),
            ]
            if isHead {
                row["reason"] = "head"
            } else if let upstream = branch["upstream"]?.stringValue, !upstream.isEmpty {
                row["secondary"] = .string(upstream)
            }
            if selected == name {
                row["current"] = true
            }
            return .object(row)
        }
    }

    /// Reads `git.branches` from `git` and formats it for the diff viewer. Older hosts or mocks
    /// that throw `.unsupported` degrade cleanly to an empty picker; offline failures map through `mapError`.
    @MainActor
    static func load(git: (any DiffGitRunning)?, repository: String, selectedBase: String?,
                     mapError: (AgentPaneGitFailure) -> PageError) async throws -> JSONValue {
        guard let git else { return ["type": "branches", "value": ["groups": []]] }
        let reply: JSONValue
        do {
            reply = try await git.branches(repository, limit: Self.defaultLimit)
        } catch let error where error == .unsupported {
            return ["type": "branches", "value": ["groups": []]]
        } catch {
            throw mapError(error)
        }
        return DiffRemoteBranchesEngine().branchList(from: reply, selectedBase: selectedBase)
    }
}
