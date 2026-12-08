import Foundation
public import CmuxNextDaemon
public import CmuxNextPages
public import CmuxNextSettings

/// Settings > Agents > Worktree Setup (design/worktree-setup.md) and Settings > Environments:
/// `list`, `read {path}`, `save {path, worktree}` (forwarded to the session host's `project.list`,
/// `git.worktree.setup` and `project.update`), plus `icon {path?, repo?}` (resolving the same
/// project favicon, GitHub owner avatar, or framework glyph as the composer folder picker).
@MainActor
public final class WorktreeSetupPageRoute: PageProvider {
    public nonisolated static let prefix = "cmux.settings.worktree."
    /// The most projects the card lists.
    static let maximumProjects = 200

    private let connection: @MainActor () -> DaemonConnection?

    public init(connection: @escaping @MainActor () -> DaemonConnection?) {
        self.connection = connection
    }

    public func call(_ op: String, params: CmuxNextSettings.JSONValue, context: PageCallContext) async throws -> CmuxNextSettings.JSONValue {
        guard context.page == PageDescriptor.settings.id else { throw PageError.unknownOp(op) }
        let path = params["path"]?.stringValue.flatMap { $0.hasPrefix("/") ? $0 : nil }
        if op == Self.prefix + "icon" {
            let repo = params["repo"]?.stringValue
            var src: String?
            var glyph: String?
            if let path {
                let answer = await AgentPaneProjectIcons.shared.answer(for: path)
                src = answer.src
                glyph = answer.glyph
            }
            if src == nil, let owner = Self.githubOwner(from: repo) {
                src = await AgentPaneOwnerAvatars.shared.avatar(for: owner)
            }
            var reply: [String: CmuxNextSettings.JSONValue] = [:]
            if let src { reply["src"] = .string(src) }
            if let glyph { reply["glyph"] = .string(glyph) }
            return .object(reply)
        }
        let operation: String
        var fields: [String: CmuxNextSettings.JSONValue] = [:]
        var key: String?
        switch op {
        case Self.prefix + "list":
            operation = "project.list"
            fields["limit"] = .number(Double(Self.maximumProjects))
        case Self.prefix + "read":
            guard let path else { throw PageError.invalidParams("path is required") }
            operation = "git.worktree.setup"
            fields["path"] = .string(path)
        case Self.prefix + "save":
            guard context.userGesture else {
                throw PageError(code: "cmux.settings.user_only", message: "only you can save a worktree setup")
            }
            guard let path, let worktree = params["worktree"],
                  let given = params["idempotency_key"]?.stringValue ?? context.opid else {
                throw PageError.invalidParams("path, worktree and idempotency_key are required")
            }
            operation = "project.update"
            fields = ["path": .string(path), "worktree": worktree]
            key = given
        default:
            throw PageError.unknownOp(op)
        }
        guard let connection = connection() else { throw PageError.closed }
        do {
            let sent = try await WorktreeSetupClient(connection: connection).send(
                operation: operation, params: try DaemonPageValue.daemonParams(fields), idempotencyKey: key)
            let value = try DaemonPageValue.pageValue(sent)
            if op == Self.prefix + "list", case .object(var object) = value,
               case .array(let items) = object["projects"] {
                let paths = items.compactMap { $0["path"]?.stringValue }
                let repos = await AgentPaneProjectRepoReader.reposInBackground(for: paths, limit: Self.maximumProjects)
                if !repos.isEmpty {
                    object["repos"] = .object(repos.mapValues(\.jsonValue))
                }
                return .object(object)
            }
            return value
        } catch let error as DaemonError {
            throw DaemonPageValue.pageError(error)
        }
    }

    private nonisolated static func githubOwner(from repo: String?) -> String? {
        guard let trimmed = repo?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return String(parts[0])
    }
}
