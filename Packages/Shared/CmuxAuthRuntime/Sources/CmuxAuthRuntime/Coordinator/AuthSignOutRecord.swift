public import Foundation

/// One local sign-out (``AuthCoordinator/clearAuthState(reason:detail:preservePendingCode:sessionTransitionAlreadyAnnounced:file:line:)``):
/// why, when, which code path, and what the app still held. Leo: "why would an update sign me out?" A field sign-out
/// on 2026-12-06 left only an os_log line, purged days later, so its cause could not be found; this record stays.
public struct AuthSignOutRecord: Codable, Equatable, Sendable {
    public var reason: String
    /// Facts behind the reason (the launch restore's: what it found empty), nil for none.
    public var detail: String?
    public var at: Date
    /// `File.swift:line` of the clearAuthState call.
    public var caller: String
    /// Whether a cached user and the has-tokens flag were present just before the clear.
    public var hadCachedUser: Bool
    public var hadTokensFlag: Bool
    /// The writer's facts (build version, token store names), set by ``AuthSignOutLog``.
    public var context: [String: String]?

    public init(reason: String, detail: String? = nil, at: Date, caller: String, hadCachedUser: Bool,
                hadTokensFlag: Bool, context: [String: String]? = nil) {
        self.reason = reason
        self.detail = detail
        self.at = at
        self.caller = caller
        self.hadCachedUser = hadCachedUser
        self.hadTokensFlag = hadTokensFlag
        self.context = context
    }
}

/// Appends each ``AuthSignOutRecord`` as one JSON line to `sign-outs.jsonl` in the app's own folder (0600), keeping
/// the last ``limit`` lines. Best effort: a write that fails is dropped, never retried, and never blocks a sign-out.
public struct AuthSignOutLog: Sendable {
    public static let fileName = "sign-outs.jsonl"
    public let file: URL
    public let context: [String: String]
    public let limit: Int

    public init(directory: URL, context: [String: String] = [:], limit: Int = 200) {
        self.file = directory.appendingPathComponent(Self.fileName, isDirectory: false)
        self.context = context
        self.limit = max(1, limit)
    }

    public func append(_ record: AuthSignOutRecord) {
        var record = record
        if !context.isEmpty { record.context = context }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let line = try? encoder.encode(record), let text = String(data: line, encoding: .utf8) else { return }
        let manager = FileManager.default
        try? manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                     attributes: [.posixPermissions: 0o700])
        let existing = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        var lines = existing.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        lines.append(text)
        if lines.count > limit { lines.removeFirst(lines.count - limit) }
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        guard (try? data.write(to: file, options: .atomic)) != nil else { return }
        try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// The records on disk, oldest first; lines that do not decode are skipped.
    public func records() -> [AuthSignOutRecord] {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return text.split(separator: "\n").compactMap { try? decoder.decode(AuthSignOutRecord.self, from: Data($0.utf8)) }
    }
}
