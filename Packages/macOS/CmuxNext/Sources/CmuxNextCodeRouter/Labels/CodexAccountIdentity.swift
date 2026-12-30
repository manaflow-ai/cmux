import Foundation
import os
import CmuxNextCompat

/// The identity behind a Codex (ChatGPT) account handle: the ChatGPT
/// workspace id and the user id. Local detection reads them from the
/// `~/.codex/auth.json` tokens; the CodeRouter row carries the same values
/// as `providerAccountId` (workspace) and `providerUserId` (user). Both
/// sides build the same identity string, so one sign-in has one handle
/// everywhere, and no label (email-shaped or not) ever changes it.
///
/// Order, when an id is missing (each step but the first logs, without
/// values, that the handle is unstable):
/// 1. workspace + user: `codex:workspace:<ws>:user:<user>` (stable).
/// 2. workspace only: `codex:workspace:<ws>` (a legacy server row; two
///    users in one workspace share it).
/// 3. user only: `codex:user:<user>`.
/// 4. neither: the caller's fallback (the server row id, or
///    `codex:email:<email>` from the token's own email claim locally).
///    Never a label.
///
/// Legacy server rows: a row the server has not yet moved to the owner key
/// (`upgradeLegacyCodexIdentity` in web/services/coderouter/accounts.ts)
/// has no `providerUserId`, so it gets the workspace-only handle while
/// local detection of the same sign-in gets workspace + user. Local and
/// server handles match only after that server migration has run.
///
/// The ids never show in `description`, `dump` or the debugger.
struct CodexAccountIdentity: Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private let workspaceID: String?
    private let userID: String?

    init(workspaceID: String?, userID: String?) {
        self.workspaceID = Self.clean(workspaceID)
        self.userID = Self.clean(userID)
    }

    /// The claims the server's owner check reads (web/services/coderouter/codexIdentity.ts):
    /// `chatgpt_account_id` and `chatgpt_user_id`, top level or under
    /// `https://api.openai.com/auth`, in the id and access tokens; the
    /// legacy `user_id` under the auth claim of the id token; and
    /// `tokens.account_id` for the workspace. Two different values for one
    /// id count as missing (the server refuses such a credential).
    init(idToken: JWTClaims?, accessToken: JWTClaims?, accountIDField: String?) {
        enum Candidate {
            case empty
            case single(String)
            case conflict

            mutating func record(_ value: String?) {
                guard let value, !value.isEmpty else { return }
                switch self {
                case .empty: self = .single(value)
                case .single(let existing): if existing != value { self = .conflict }
                case .conflict: break
                }
            }
        }
        var workspaceCandidate = Candidate.empty
        var userCandidate = Candidate.empty
        if let idToken {
            workspaceCandidate.record(idToken.values["chatgpt_account_id"] as? String)
            workspaceCandidate.record(idToken.openAIAuthString("chatgpt_account_id"))
            userCandidate.record(idToken.values["chatgpt_user_id"] as? String)
            userCandidate.record(idToken.openAIAuthString("chatgpt_user_id"))
        }
        if let accessToken {
            workspaceCandidate.record(accessToken.values["chatgpt_account_id"] as? String)
            workspaceCandidate.record(accessToken.openAIAuthString("chatgpt_account_id"))
            userCandidate.record(accessToken.values["chatgpt_user_id"] as? String)
            userCandidate.record(accessToken.openAIAuthString("chatgpt_user_id"))
        }
        if case .empty = userCandidate, let legacy = idToken?.openAIAuthString("user_id") {
            userCandidate.record(legacy)
        }
        let workspace: String? = switch workspaceCandidate {
        case .single(let value): value
        case .empty: accountIDField
        case .conflict: nil
        }
        let user: String? = switch userCandidate {
        case .single(let value): value
        case .empty, .conflict: nil
        }
        self.init(workspaceID: workspace, userID: user)
    }

    /// Why a handle is not the stable workspace + user form. Never a value.
    enum Instability: String {
        case missingUser = "no user id"
        case missingWorkspace = "no workspace id"
        case missingBoth = "no workspace or user id"
    }

    var instability: Instability? {
        switch (workspaceID, userID) {
        case (.some, .some): nil
        case (.some, nil): .missingUser
        case (nil, .some): .missingWorkspace
        case (nil, nil): .missingBoth
        }
    }

    /// The identity string, or nil when both ids are missing.
    var identity: String? {
        switch (workspaceID.map(Self.escape), userID.map(Self.escape)) {
        case let (workspace?, user?): "codex:workspace:\(workspace):user:\(user)"
        case let (workspace?, nil): "codex:workspace:\(workspace)"
        case let (nil, user?): "codex:user:\(user)"
        case (nil, nil): nil
        }
    }

    var description: String { "CodexAccountIdentity(<redacted>)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "coderouter.labels")
    /// Reason + source pairs already logged in this process.
    private static let logged = Mutex<Set<String>>([])

    /// Logs (no values), once per reason and source per process, that a
    /// Codex handle is not stable. Returns whether it logged.
    @discardableResult
    static func logUnstable(_ reason: Instability, source: String) -> Bool {
        let key = "\(reason.rawValue)|\(source)"
        guard logged.withLock({ $0.insert(key).inserted }) else { return false }
        logger.notice("codex account handle is unstable (\(reason.rawValue, privacy: .public), \(source, privacy: .public))")
        return true
    }

    private static func clean(_ value: String?) -> String? {
        CodeRouterUTF8Scanner().trimmedNonEmpty(value)
    }

    /// `%` and `:` are escaped, so an id can never shift the string's fields.
    private static func escape(_ value: String) -> String {
        CodeRouterUTF8Scanner().escapeCodexIdentityField(value)
    }
}

extension JWTClaims {
    /// `name` at the top level and under `https://api.openai.com/auth`.
    func strings(named name: String) -> [String] {
        [values[name] as? String, openAIAuthString(name)].compactMap { $0?.nilIfEmpty }
    }

    /// One string under `https://api.openai.com/auth`.
    func openAIAuthString(_ name: String) -> String? {
        ((values["https://api.openai.com/auth"] as? [String: Any])?[name] as? String)?.nilIfEmpty
    }
}
